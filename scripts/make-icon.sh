#!/bin/sh
# Turns Resources/AppIcon.png (1024x1024, transparent corners) into Resources/AppIcon.icns.
set -eu
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
set_dir="$dir/AppIcon.iconset"
mkdir -p "$set_dir"
for points in 16 32 128 256 512; do
    sips -z "$points" "$points" Resources/AppIcon.png --out "$set_dir/icon_${points}x${points}.png" >/dev/null
    double=$((points * 2))
    sips -z "$double" "$double" Resources/AppIcon.png --out "$set_dir/icon_${points}x${points}@2x.png" >/dev/null
done
iconutil -c icns "$set_dir" -o Resources/AppIcon.icns
echo "Wrote Resources/AppIcon.icns"
