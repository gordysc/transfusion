#!/bin/sh
set -eu
(cd dist && shasum -a 256 -c SHA256SUMS)
mount=$(mktemp -d)
trap 'rmdir "$mount"' EXIT
hdiutil attach -readonly -nobrowse -mountpoint "$mount" dist/Transfusion-universal.dmg
trap 'hdiutil detach "$mount" && rmdir "$mount"' EXIT
test "$(readlink "$mount/Applications")" = /Applications
app="$mount/Transfusion.app"
codesign --verify --deep --strict --all-architectures "$app"
test -x "$app/Contents/Resources/askpass"
test -r "$app/Contents/Resources/drives.py"
TRANSFUSION_DOCKER_BINARY="$app/Contents/MacOS/transfusion" uv run --script tests/sftp.py
