#!/bin/zsh
# Tests, builds, and writes CodeFlasher.app into this folder.
# Filen does not keep the executable bit, so run ./open.sh to launch it,
# or copy the app to /Applications.
set -euo pipefail
cd "$(dirname "$0")"
WORK="${CODEFLASHER_WORK:-${TMPDIR:-/tmp}/CodeFlasher-work}"
BUILD="$WORK/build"
STAGE="$WORK/stage"
mkdir -p "$WORK"
swift test --build-path "$BUILD"
swift build -c release --build-path "$BUILD"
rm -rf "$STAGE"
mkdir -p "$STAGE/CodeFlasher.app/Contents/MacOS"
cp "$BUILD/release/CodeFlasher" "$STAGE/CodeFlasher.app/Contents/MacOS/CodeFlasher"
cp Support/Info.plist "$STAGE/CodeFlasher.app/Contents/Info.plist"
chmod 755 "$STAGE/CodeFlasher.app/Contents/MacOS/CodeFlasher"
codesign --force --sign - "$STAGE/CodeFlasher.app"
rm -rf CodeFlasher.app
ditto "$STAGE/CodeFlasher.app" CodeFlasher.app
echo "Built $PWD/CodeFlasher.app"
