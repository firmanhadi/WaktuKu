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

# With the same certificate every time, macOS keeps the Accessibility permission after a rebuild. A self-signed
# certificate is not listed as valid, so don't ask for valid ones only (-v). The hash is unique; names may not be.
identity="${WAKTUKU_SIGN_ID:-$(security find-identity -p codesigning | awk '/"WaktuKu"/ && !id { id = $2 } END { print id }')}"
codesign --force --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
echo "Built $app"
if [[ -z "$identity" ]]; then
    echo "No certificate named WaktuKu found: allow Accessibility access again after installing. See Permissions in README.md."
else
    echo "Signed with certificate ${WAKTUKU_SIGN_ID:-WaktuKu}"
fi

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
