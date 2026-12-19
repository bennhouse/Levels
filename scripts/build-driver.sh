#!/bin/zsh
# Builds build/LevelsDriver.driver, the Audio Server plug-in with the "Levels" device, after
# running its tests. scripts/install-driver.sh installs it (it needs your password).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
TEST=$(mktemp -d)
clang -Wall -Wextra -Wno-unused-parameter -framework CoreAudio -framework CoreFoundation Driver/Tests/DriverTest.c -o "$TEST/driver-test"
"$TEST/driver-test"
rm -rf "$TEST"
OUT=build/LevelsDriver.driver
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp Driver/Info.plist "$OUT/Contents/Info.plist"
clang -O2 -Wall -Wextra -Wno-unused-parameter -bundle -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 \
    -framework CoreAudio -framework CoreFoundation Driver/LevelsDriver.c -o "$OUT/Contents/MacOS/LevelsDriver"
codesign --force --sign - --identifier local.levels.driver "$OUT"
codesign --verify --strict "$OUT"
echo "Built $PWD/$OUT"
