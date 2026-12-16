# Shared by the release build scripts. Run from the workspace root, which holds
# src/ (the tag being built) and ci/ (these scripts and the current assets).
set -euo pipefail

: "${TAG:?TAG is not set}"
WS="$PWD"
SRC="$WS/src"
CI="$WS/ci"
DIST="$WS/dist"
VERSION="${TAG#v}"
mkdir -p "$DIST"

# Older tags have no square icon, so fall back to the current one.
icon_path() {
    if [ -f "$SRC/assets/zenkai.png" ]; then echo "$SRC/assets/zenkai.png"; else echo "$CI/assets/zenkai.png"; fi
}

# Copies the bundled plugins and translations into "$1/external".
copy_external() {
    mkdir -p "$1/external"
    for d in plugins translations; do
        if [ -d "$SRC/external/$d" ]; then cp -r "$SRC/external/$d" "$1/external/"; fi
    done
}

copy_docs() {
    cp "$SRC/README.md" "$SRC/LICENCE.md" "$1/"
}
