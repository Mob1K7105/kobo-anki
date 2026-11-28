#!/bin/sh
# Copies the Anki plugin, its helper program and the NickelMenu shortcut to a
# mounted Kobo. Usage: ./install.sh [/path/to/KOBOeReader]
set -e
ROOT=$(cd "$(dirname "$0")" && pwd)
KOBO=${1:-/run/media/$USER/KOBOeReader}
[ -d "$KOBO/.kobo" ] || { echo "No Kobo at $KOBO"; exit 1; }
[ -f "$ROOT/dist/ankikobo" ] || { echo "Build first: build/build-kobo.sh"; exit 1; }
[ -d "$KOBO/.adds/koreader/plugins" ] || { echo "KOReader is not installed on this Kobo"; exit 1; }
DEST="$KOBO/.adds/koreader/plugins/ankikobo.koplugin"
mkdir -p "$DEST/bin" "$KOBO/.adds/koreader/anki/launch"
cp "$ROOT"/plugin/ankikobo.koplugin/*.lua "$DEST/"
cp "$ROOT/dist/ankikobo" "$DEST/bin/ankikobo"
if [ -d "$KOBO/.adds/nm" ]; then
    cp "$ROOT/nickelmenu/anki" "$KOBO/.adds/nm/anki"
    echo "NickelMenu shortcut installed (.adds/nm/anki)"
else
    echo "NickelMenu not found; skipped the shortcut"
fi
sync
echo "Installed to $DEST"
