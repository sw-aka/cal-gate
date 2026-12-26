#!/bin/sh
# Regenerates Config/icon/AppIcon.icns and AppIcon-1024.png from make-icon.swift.
# Run after changing the design; scripts/build-app.sh copies the committed AppIcon.icns.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -o "$tmp/make-icon" "$dir/make-icon.swift"
"$tmp/make-icon" "$tmp/AppIcon.iconset"
iconutil -c icns -o "$dir/AppIcon.icns" "$tmp/AppIcon.iconset"
cp "$tmp/AppIcon.iconset/icon_512x512@2x.png" "$dir/AppIcon-1024.png"
printf 'Wrote %s\n' "$dir/AppIcon.icns"
