#!/bin/zsh
# Filen will not keep this app marked executable, so macOS refuses to
# launch the bundle in place. Stage a local copy and open that.
set -euo pipefail
cd "$(dirname "$0")"
SRC="$PWD/CodeFlasher.app"
DEST="/tmp/CodeFlasher.app"
if [[ ! -d "$SRC" ]]; then
  echo "CodeFlasher.app is not in this folder." >&2
  exit 1
fi
rm -rf "$DEST"
ditto "$SRC" "$DEST"
chmod 755 "$DEST/Contents/MacOS/CodeFlasher"
xattr -cr "$DEST"
codesign --force --sign - "$DEST" >/dev/null
open "$DEST"
