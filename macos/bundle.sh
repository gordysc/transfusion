#!/bin/sh
set -eu

bin=${1:-.}
app=${2:-Transfusion.app}
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
rm -rf "$contents/MacOS/Workspace.app"
install -m 755 "$bin/transfusion-ui" "$contents/MacOS/transfusion-ui"
cp macos/Info.plist "$contents/"
install -m 755 "$bin/transfusion" "$contents/MacOS/transfusion"
install -m 755 macos/askpass "$contents/Resources/askpass"

install -m 644 helpers/drives.py "$contents/Resources/drives.py"
install -m 644 helpers/classic.py "$contents/Resources/classic.py"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
icons="$tmp/Transfusion.iconset"
mkdir "$icons"
# Large sizes only: macOS 26+ frames 16 and 32 px images in grey but scales these cleanly.
sips -z 512 512 assets/icon.png --out "$icons/icon_512x512.png" >/dev/null
sips -z 1024 1024 assets/icon.png --out "$icons/icon_512x512@2x.png" >/dev/null
iconutil -c icns "$icons" -o "$contents/Resources/Transfusion.icns"
codesign --force --sign - "$contents/MacOS/transfusion"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
# macOS caches icons by the bundle's modification date, which changes inside it leave alone.
touch "$app"
