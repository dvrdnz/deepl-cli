#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TERMUX_PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
TMP_BASE="${TMPDIR:-$TERMUX_PREFIX/tmp}"
OUT="${OUT_DIR:-$TMP_BASE/deepl-cli-out}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "Programm fehlt: $1"; }

[[ "$TERMUX_PREFIX" == "/data/data/com.termux/files/usr" ]] ||
  fail "Dieses Skript muss in Termux ausgeführt werden."

for cmd in node npm tar dpkg-deb sha256sum find grep sed cp ln chmod mktemp; do
  need "$cmd"
done

for path in package.json package-lock.json packaging/termux/control.in tools/check-termux-deb-prefix.sh; do
  [[ -f "$ROOT/$path" ]] || fail "Datei fehlt: $path"
done

node - "$ROOT/package.json" "$ROOT/package-lock.json" <<'NODE'
const fs = require('node:fs');

const pkg = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const lock = JSON.parse(fs.readFileSync(process.argv[3], 'utf8'));

if (pkg.name !== '@deepl/cli') throw new Error('Unerwarteter Paketname');
if (pkg.bin?.deepl !== 'dist/cli/index.js') throw new Error('Unerwarteter CLI-Einstiegspunkt');

const min = pkg.engines?.node?.replace(/^>=/, '');
if (!min || !/^\d+\.\d+\.\d+$/.test(min)) {
  throw new Error('Ungültige Node.js-Mindestversion in package.json');
}

const locked = lock.packages?.[''];
if (locked?.name !== pkg.name ||
    locked?.version !== pkg.version ||
    locked?.engines?.node !== pkg.engines.node) {
  throw new Error('package.json und package-lock.json stimmen nicht überein');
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
  throw new Error(`Node.js ${min} oder neuer erforderlich; installiert ist ${process.versions.node}`);
}

const npm = require('child_process').execFileSync('npm', ['--version'], {encoding: 'utf8'}).trim();
if (Number(npm.split('.')[0]) < 9) throw new Error(`npm 9 oder neuer erforderlich; installiert ist ${npm}`);

console.log(`Metadaten OK: ${pkg.name} ${pkg.version}, Node.js >= ${min}`);
NODE

PACKAGE_VERSION="$(node -p "require('$ROOT/package.json').version")"
NODE_MIN_VERSION="$(node -p "require('$ROOT/package.json').engines.node.replace(/^>=/, '')")"

[[ "$PACKAGE_VERSION" =~ ^[0-9][A-Za-z0-9.+:~_-]*$ ]] ||
  fail "Ungültige Debian-Paketversion: $PACKAGE_VERSION"

mkdir -p "$TMP_BASE" "$OUT"
WORK="$(mktemp -d "$TMP_BASE/deepl-cli-build.XXXXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

BUILD_SRC="$WORK/source"
PKGROOT="$WORK/pkgroot"
mkdir -p "$BUILD_SRC"

printf '\n==== Quellcode vorbereiten ====\n'
tar -C "$ROOT" \
  --exclude='./.git' \
  --exclude='./node_modules' \
  --exclude='./dist' \
  --exclude='./coverage' \
  --exclude='./.claude' \
  -cf - . | tar -C "$BUILD_SRC" -xf -

printf '\n==== Abhängigkeiten installieren und bauen ====\n'
(
  cd "$BUILD_SRC"
  npm ci --no-audit --no-fund
  npm run build
)

[[ -f "$BUILD_SRC/dist/cli/index.js" ]] ||
  fail "Build fehlgeschlagen: dist/cli/index.js fehlt."

TERMUX_PACKAGE_PREFIX="$PKGROOT/data/data/com.termux/files/usr"
INSTALLROOT="$TERMUX_PACKAGE_PREFIX/lib/node_modules/@deepl/cli"

mkdir -p "$PKGROOT/DEBIAN" "$TERMUX_PACKAGE_PREFIX/bin" "$INSTALLROOT"

printf '\n==== Paketdateien installieren ====\n'
for file in package.json package-lock.json README.md LICENSE SECURITY.md; do
  [[ -f "$BUILD_SRC/$file" ]] || fail "Benötigte Datei fehlt: $file"
  cp -a "$BUILD_SRC/$file" "$INSTALLROOT/"
done

[[ -d "$BUILD_SRC/docs" ]] || fail "Dokumentationsverzeichnis docs fehlt."
cp -a "$BUILD_SRC/dist" "$BUILD_SRC/docs" "$INSTALLROOT/"

if [[ -f "$BUILD_SRC/.npmrc" ]]; then
  cp "$BUILD_SRC/.npmrc" "$INSTALLROOT/.npmrc"
fi

printf '\n==== Produktionsabhängigkeiten installieren ====\n'
(
  cd "$INSTALLROOT"
  npm ci --omit=dev --no-audit --no-fund
)

rm -f "$INSTALLROOT/.npmrc"

if find "$INSTALLROOT/node_modules" -type f \
  \( -name '*.node' -o -name '*.so' -o -name '*.so.*' \) -print -quit | grep -q .; then
  fail "Native Binärdatei gefunden; Architecture: all ist damit nicht zulässig."
fi

chmod 0755 "$INSTALLROOT/dist/cli/index.js"
ln -s '../lib/node_modules/@deepl/cli/dist/cli/index.js' \
  "$TERMUX_PACKAGE_PREFIX/bin/deepl"

printf '\n==== Debian-Steuerdatei erstellen ====\n'
sed \
  -e "s/@VERSION@/$PACKAGE_VERSION/g" \
  -e "s/@NODE_MIN_VERSION@/$NODE_MIN_VERSION/g" \
  "$ROOT/packaging/termux/control.in" > "$PKGROOT/DEBIAN/control"

if grep -Eq '@VERSION@|@NODE_MIN_VERSION@' "$PKGROOT/DEBIAN/control"; then
  fail "Nicht ersetzte Platzhalter in der Debian-Steuerdatei."
fi

find "$PKGROOT" -type d -exec chmod 0755 {} +
find "$PKGROOT" -type f -perm /111 -exec chmod 0755 {} +
find "$PKGROOT" -type f ! -perm /111 -exec chmod 0644 {} +

PACKAGE="$OUT/deepl-cli_${PACKAGE_VERSION}_all.deb"

printf '\n==== Debian-Paket bauen ====\n'
dpkg-deb --build --root-owner-group "$PKGROOT" "$PACKAGE"

printf '\n==== Paket überprüfen ====\n'
[[ "$(dpkg-deb -f "$PACKAGE" Package)" == "deepl-cli" ]] ||
  fail "Falscher Paketname im Debian-Paket."

[[ "$(dpkg-deb -f "$PACKAGE" Version)" == "$PACKAGE_VERSION" ]] ||
  fail "Falsche Paketversion im Debian-Paket."

[[ "$(dpkg-deb -f "$PACKAGE" Architecture)" == "all" ]] ||
  fail "Unerwartete Paketarchitektur."

bash "$ROOT/tools/check-termux-deb-prefix.sh" "$PACKAGE"
(
  cd "$OUT"
  sha256sum "$(basename "$PACKAGE")" > "$(basename "$PACKAGE").sha256"
)

printf '\nPAKET ERSTELLT:\n%s\n' "$PACKAGE"
printf 'SHA256:\n'
cat "$PACKAGE.sha256"
