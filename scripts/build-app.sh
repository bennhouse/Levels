#!/bin/zsh
# Builds Levels with SwiftPM, assembles build/Levels.app, signs it, installs it in /Applications
# (replacing the copy there) and launches it.
#   scripts/build-app.sh               build, sign, install, relaunch
#   NO_INSTALL=1 scripts/build-app.sh  only build/Levels.app
#   UNIVERSAL=1 ...                    Apple Silicon + Intel binary
#
# Signing uses the local identity in signing/ (scripts/setup-signing.sh creates it), so macOS
# keeps the System Audio Recording permission across rebuilds. ADHOC=1 signs ad hoc instead
# (macOS then asks for the permission again after each build).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -f Resources/AppIcon.icns ]]; then
    WORK=$(mktemp -d)
    swift scripts/make-icon.swift "$WORK"
    iconutil -c icns "$WORK/AppIcon.iconset" -o Resources/AppIcon.icns
    cp "$WORK/icon-preview.png" Resources/icon-preview.png
    rm -rf "$WORK"
fi

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    swift build -c release --triple arm64-apple-macosx15.0
    swift build -c release --triple x86_64-apple-macosx15.0
    mkdir -p build
    lipo -create -output build/Levels-bin \
        .build/arm64-apple-macosx/release/Levels \
        .build/x86_64-apple-macosx/release/Levels
    BIN="build/Levels-bin"
else
    swift build -c release
    BIN=".build/release/Levels"
fi

APP="build/Levels.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Levels"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

ID="local.levels.Levels"
KC="$PWD/signing/levels.keychain-db"
if [[ "${ADHOC:-0}" == "1" ]]; then
    codesign --force --sign - --identifier "$ID" "$APP"
elif [[ -f "$KC" ]]; then
    security unlock-keychain -p levels "$KC"
    # codesign only finds identities in keychains on the search list: add ours for the duration.
    OLD=("${(@f)$(security list-keychains -d user | sed 's/^ *"//; s/"$//')}")
    security list-keychains -d user -s "${OLD[@]}" "$KC"
    codesign --force --keychain "$KC" --sign "Levels Local Signing" --identifier "$ID" "$APP" || STATUS=$?
    security list-keychains -d user -s "${OLD[@]}"
    [[ -z "${STATUS:-}" ]] || exit $STATUS
else
    echo "error: signing/levels.keychain-db not found. Run scripts/setup-signing.sh, or ADHOC=1." >&2
    exit 1
fi
codesign --verify --strict "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated

if [[ "${NO_INSTALL:-0}" != "1" ]]; then
    osascript -e 'tell application id "local.levels.Levels" to quit' 2>/dev/null || true
    pkill -x Levels 2>/dev/null || true
    sleep 0.5
    rm -rf "/Applications/Levels.app"
    ditto "$APP" "/Applications/Levels.app"
    open "/Applications/Levels.app"
    echo "Installed and launched /Applications/Levels.app"
else
    echo "Built $PWD/$APP"
fi
