#!/bin/sh
set -eu

contents=Transfusion.app/Contents
mkdir -p "$contents/MacOS" "$contents/Resources"
cp macos/Info.plist "$contents/"
install -m 755 transfusion "$contents/MacOS/transfusion"
install -m 755 macos/askpass "$contents/Resources/askpass"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
icons="$tmp/Transfusion.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    name="$icons/icon_${size}x${size}"
    sips -z "$size" "$size" assets/icon.png --out "$name.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" assets/icon.png --out "$name@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/Transfusion.icns"
codesign --force --sign - Transfusion.app
codesign --verify --strict Transfusion.app
