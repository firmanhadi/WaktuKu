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
    # Opening the app would otherwise only bring the running old version forward.
    if pkill -x -U "$UID" WaktuKu; then
        for _ in {1..50}; do
            pgrep -x -U "$UID" WaktuKu > /dev/null || break
            sleep 0.2
        done
    fi
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/WaktuKu.app"
    ditto "$app" "$HOME/Applications/WaktuKu.app"
    open "$HOME/Applications/WaktuKu.app"
    echo "Installed and opened $HOME/Applications/WaktuKu.app"
fi
