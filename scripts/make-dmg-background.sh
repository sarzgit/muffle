#!/bin/sh
# Renders scripts/DMGBackground.swift into Resources/dmg-background.tiff (1x and 2x in one file).
set -eu
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
swift scripts/DMGBackground.swift "$dir"
tiffutil -cathidpicheck "$dir/background.png" "$dir/background@2x.png" -out Resources/dmg-background.tiff
echo "Wrote Resources/dmg-background.tiff"
