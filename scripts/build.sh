#!/bin/bash
# Builds WaktuKu.app. Usage: scripts/build.sh [--install]
#
# Everything is built outside the repo, because Dropbox would sync the build
# files and the metadata it adds to them breaks code signing.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
build="${WAKTUKU_BUILD_DIR:-$HOME/Library/Caches/WaktuKu-build}"
app="$build/WaktuKu.app"

swift build --package-path "$repo" --scratch-path "$build/release" -c release --product WaktuKu

rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$build/release/release/WaktuKu" "$app/Contents/MacOS/WaktuKu"
cp "$repo/Support/Info.plist" "$app/Contents/Info.plist"

# "-" is an ad-hoc signature: macOS forgets the Accessibility permission after each rebuild.
codesign --force --sign "${WAKTUKU_SIGN_ID:--}" "$app"
codesign --verify --strict "$app"
echo "Built $app"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/WaktuKu.app"
    ditto "$app" "$HOME/Applications/WaktuKu.app"
    echo "Installed $HOME/Applications/WaktuKu.app"
fi
