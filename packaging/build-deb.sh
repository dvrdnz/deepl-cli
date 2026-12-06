#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TERMUX_PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
TMP_BASE="${TMPDIR:-$TERMUX_PREFIX/tmp}"
OUT="${OUT_DIR:-$TMP_BASE/deepl-cli-out}"
# Packaging revision: bump for packaging-only fixes, reset to 1 on a new upstream version.
TERMUX_REVISION="${TERMUX_REVISION:-1}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "Required command missing: $1"; }

[[ "$TERMUX_PREFIX" == "/data/data/com.termux/files/usr" ]] ||
  fail "This script must run in Termux."

for cmd in node npm tar dpkg-deb sha256sum find grep sed cp ln chmod mktemp touch; do
  need "$cmd"
done

for path in package.json package-lock.json packaging/termux/control.in tools/check-termux-deb-prefix.sh; do
  [[ -f "$ROOT/$path" ]] || fail "Required file missing: $path"
done

node - "$ROOT/package.json" "$ROOT/package-lock.json" <<'NODE'
const fs = require('node:fs');

const pkg = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const lock = JSON.parse(fs.readFileSync(process.argv[3], 'utf8'));

if (pkg.name !== '@deepl/cli') throw new Error('Unexpected package name');
if (pkg.bin?.deepl !== 'dist/cli/index.js') throw new Error('Unexpected CLI entry point');

const min = pkg.engines?.node?.replace(/^>=/, '');
if (!min || !/^\d+\.\d+\.\d+$/.test(min)) {
  throw new Error('Invalid Node.js minimum version in package.json');
}

const locked = lock.packages?.[''];
if (locked?.name !== pkg.name ||
    locked?.version !== pkg.version ||
    locked?.engines?.node !== pkg.engines.node) {
  throw new Error('package.json and package-lock.json do not match');
}

const compare = (a, b) => {
  const x = a.split('.').map(Number);
  const y = b.split('.').map(Number);
  for (let i = 0; i < 3; i++) {
    if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) - (y[i] || 0);
  }
  return 0;
};

if (compare(process.versions.node, min) < 0) {
  throw new Error(`Node.js ${min} or newer is required; installed version is ${process.versions.node}`);
}

const npm = require('child_process').execFileSync('npm', ['--version'], {encoding: 'utf8'}).trim();
if (Number(npm.split('.')[0]) < 9) throw new Error(`npm 9 or newer is required; installed version is ${npm}`);

console.log(`Metadata OK: ${pkg.name} ${pkg.version}, Node.js >= ${min}`);
NODE

PACKAGE_VERSION="$(node -p "require('$ROOT/package.json').version")"
NODE_MIN_VERSION="$(node -p "require('$ROOT/package.json').engines.node.replace(/^>=/, '')")"

[[ "$PACKAGE_VERSION" =~ ^[0-9][A-Za-z0-9.+:~_-]*$ ]] ||
  fail "Invalid Debian package version: $PACKAGE_VERSION"

[[ "$TERMUX_REVISION" =~ ^[1-9][0-9]*$ ]] ||
  fail "Invalid TERMUX_REVISION (positive integer expected): $TERMUX_REVISION"

# Debian version = <upstream>-<revision>. A semver prerelease hyphen becomes '~'
# so that e.g. 2.1.0~beta.1 sorts before 2.1.0 in apt.
DEB_VERSION="$(printf '%s' "$PACKAGE_VERSION" | tr '-' '~')-${TERMUX_REVISION}"

mkdir -p "$TMP_BASE" "$OUT"
WORK="$(mktemp -d "$TMP_BASE/deepl-cli-build.XXXXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

BUILD_SRC="$WORK/source"
PKGROOT="$WORK/pkgroot"
mkdir -p "$BUILD_SRC"

printf '\n==== Prepare source tree ====\n'
tar -C "$ROOT" \
  --exclude='./.git' \
  --exclude='./node_modules' \
  --exclude='./dist' \
  --exclude='./coverage' \
  --exclude='./.claude' \
  -cf - . | tar -C "$BUILD_SRC" -xf -

printf '\n==== Install dependencies and build ====\n'
(
  cd "$BUILD_SRC"
  npm ci --no-audit --no-fund
  npm run build
)

[[ -f "$BUILD_SRC/dist/cli/index.js" ]] ||
  fail "Build failed: dist/cli/index.js is missing."

TERMUX_PACKAGE_PREFIX="$PKGROOT/data/data/com.termux/files/usr"
INSTALLROOT="$TERMUX_PACKAGE_PREFIX/lib/node_modules/@deepl/cli"

mkdir -p "$PKGROOT/DEBIAN" "$TERMUX_PACKAGE_PREFIX/bin" "$INSTALLROOT"

printf '\n==== Install package files ====\n'
for file in package.json package-lock.json README.md LICENSE SECURITY.md; do
  [[ -f "$BUILD_SRC/$file" ]] || fail "Required file missing: $file"
  cp -a "$BUILD_SRC/$file" "$INSTALLROOT/"
done

[[ -d "$BUILD_SRC/docs" ]] || fail "Documentation directory missing: docs"
cp -a "$BUILD_SRC/dist" "$BUILD_SRC/docs" "$INSTALLROOT/"

if [[ -f "$BUILD_SRC/.npmrc" ]]; then
  cp "$BUILD_SRC/.npmrc" "$INSTALLROOT/.npmrc"
fi

printf '\n==== Install production dependencies ====\n'
(
  cd "$INSTALLROOT"
  npm ci --omit=dev --no-audit --no-fund --os=android --cpu=arm64
)

rm -f "$INSTALLROOT/.npmrc"

if find "$INSTALLROOT/node_modules" -type f \
  \( -name '*.node' -o -name '*.so' -o -name '*.so.*' \) -print -quit | grep -q .; then
  fail "Native binary found; Architecture: all is not permitted."
fi

chmod 0755 "$INSTALLROOT/dist/cli/index.js"
ln -s '../lib/node_modules/@deepl/cli/dist/cli/index.js' \
  "$TERMUX_PACKAGE_PREFIX/bin/deepl"

printf '\n==== Generate Debian control file ====\n'
sed \
  -e "s/@VERSION@/$DEB_VERSION/g" \
  -e "s/@NODE_MIN_VERSION@/$NODE_MIN_VERSION/g" \
  "$ROOT/packaging/termux/control.in" > "$PKGROOT/DEBIAN/control"

if grep -Eq '@VERSION@|@NODE_MIN_VERSION@' "$PKGROOT/DEBIAN/control"; then
  fail "Unreplaced placeholders in the Debian control file."
fi

find "$PKGROOT" -type d -exec chmod 0755 {} +
find "$PKGROOT" -type f -perm /111 -exec chmod 0755 {} +
find "$PKGROOT" -type f ! -perm /111 -exec chmod 0644 {} +

# Normalize every payload timestamp and the outer .deb archive timestamp, so
# rebuilding the same source revision yields a byte-identical package.
if [[ -z "${SOURCE_DATE_EPOCH:-}" ]]; then
  SOURCE_DATE_EPOCH="$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || printf '0')"
fi
[[ "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]] ||
  fail "SOURCE_DATE_EPOCH must be a non-negative integer."
export SOURCE_DATE_EPOCH
find "$PKGROOT" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

PACKAGE="$OUT/deepl-cli_${DEB_VERSION}_all.deb"

printf '\n==== Build Debian package ====\n'
dpkg-deb --build --root-owner-group --uniform-compression -Zxz -z6 "$PKGROOT" "$PACKAGE"

printf '\n==== Verify Debian package ====\n'
[[ "$(dpkg-deb -f "$PACKAGE" Package)" == "deepl-cli" ]] ||
  fail "Incorrect package name in Debian package."

[[ "$(dpkg-deb -f "$PACKAGE" Version)" == "$DEB_VERSION" ]] ||
  fail "Incorrect package version in Debian package."

[[ "$(dpkg-deb -f "$PACKAGE" Architecture)" == "all" ]] ||
  fail "Unexpected package architecture."

bash "$ROOT/tools/check-termux-deb-prefix.sh" "$PACKAGE"
(
  cd "$OUT"
  sha256sum "$(basename "$PACKAGE")" > "$(basename "$PACKAGE").sha256"
)

printf '\nPACKAGE CREATED:\n%s\n' "$PACKAGE"
printf 'SHA256:\n'
cat "$PACKAGE.sha256"
