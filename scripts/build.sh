#!/bin/bash
# Builds WaktuKu.app. Usage: scripts/build.sh [--install | --dmg]
#
# --install puts it in ~/Applications and opens it.
# --dmg makes dist/WaktuKu-<version>.dmg for other people, for Apple and Intel chips.
#
# Everything is built outside the repo, because Dropbox would sync the build
# files and the metadata it adds to them breaks code signing.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
build="${WAKTUKU_BUILD_DIR:-$HOME/Library/Caches/WaktuKu-build}"
app="$build/WaktuKu.app"
options=(--package-path "$repo" --scratch-path "$build/release" -c release --product WaktuKu)
if [[ "${1:-}" == "--dmg" ]]; then
    app="$build/dmg/WaktuKu.app"
    options=(--package-path "$repo" --scratch-path "$build/universal" -c release --product WaktuKu --arch arm64 --arch x86_64)
fi

swift build "${options[@]}"
binary="$(swift build "${options[@]}" --show-bin-path)/WaktuKu"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/WaktuKu"
cp "$repo/Support/Info.plist" "$app/Contents/Info.plist"
cp "$repo/Support/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"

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

if [[ "${1:-}" == "--dmg" ]]; then
    ln -sfn /Applications "$build/dmg/Applications"
    cp "$repo/Support/How to install.txt" "$build/dmg/"
    version="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$app/Contents/Info.plist")"
    mkdir -p "$repo/dist"
    dmg="$repo/dist/WaktuKu-$version.dmg"
    hdiutil create -quiet -ov -format UDZO -volname WaktuKu -srcfolder "$build/dmg" "$dmg"
    hdiutil verify -quiet "$dmg"
    echo "Built $dmg"
fi
