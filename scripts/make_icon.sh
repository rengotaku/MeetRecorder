#!/bin/zsh
# Regenerates Resources/AppIcon.icns from scripts/make_icon.swift.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d -t meetrecorder-icon-XXXXXX)"
trap 'rm -rf -- "$WORK_DIR"' EXIT

SOURCE_PNG="$WORK_DIR/icon_1024.png"
ICONSET="$WORK_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"

swift "$ROOT_DIR/scripts/make_icon.swift" "$SOURCE_PNG"

for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$SOURCE_PNG" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$SOURCE_PNG" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$ROOT_DIR/Resources/AppIcon.icns"
echo "Done: $ROOT_DIR/Resources/AppIcon.icns"
