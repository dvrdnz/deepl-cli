# Termux packaging (unofficial)

Unofficial Debian packaging of [DeepL/deepl-cli](https://github.com/DeepL/deepl-cli)
for [Termux](https://termux.dev). It is not affiliated with or endorsed by DeepL SE.
The CLI is unmodified upstream code under the MIT license (see `LICENSE`); this
fork only adds the packaging and CI files in `packaging/`, `tools/` and `.github/`.

## Install

In Termux. Check the [Releases page](https://github.com/dvrdnz/deepl-cli/releases)
for a newer version and adjust the tag and file names accordingly:

```bash
base=https://github.com/dvrdnz/deepl-cli/releases/download/v2.0.0-termux2
curl -fLO "$base/deepl-cli_2.0.0-2_all.deb"
curl -fLO "$base/deepl-cli_2.0.0-2_all.deb.sha256"
sha256sum -c deepl-cli_2.0.0-2_all.deb.sha256
apt install ./deepl-cli_2.0.0-2_all.deb
```

To update, download the newer release the same way and run `apt install ./<file>.deb` again.

The package depends on `nodejs-lts` at the minimum Node.js version from
`engines.node` in `package.json`.

Do not combine this package with `npm install -g @deepl/cli`: both install into
`lib/node_modules/@deepl/cli` under the Termux prefix.

## Versioning

- Debian version: `<upstream version>-<revision>`, e.g. `2.0.0-1`. A semver
  prerelease hyphen becomes `~` (`2.1.0-beta.1` → `2.1.0~beta.1-1`).
- Release tag: `v<upstream version>-termux<N>`, e.g. `v2.0.0-termux1`.
- `<N>` is the packaging revision. Increase it for packaging-only fixes and reset
  it to 1 for a new upstream version. Published assets are never overwritten.

## Maintainer notes

Build locally in Termux:

```bash
TERMUX_REVISION=1 bash packaging/build-deb.sh
```

Release (CI builds and uploads the assets):

```bash
git tag v2.0.0-termux1
git push origin v2.0.0-termux1
```

Follow upstream (`main` mirrors `DeepL/deepl-cli`, packaging lives on `termux-packaging`):

```bash
git remote add upstream https://github.com/DeepL/deepl-cli.git   # once, in a fresh clone
git fetch upstream
git checkout main && git merge --ff-only upstream/main && git push origin main
git checkout termux-packaging && git rebase main && git push --force-with-lease origin termux-packaging
```
