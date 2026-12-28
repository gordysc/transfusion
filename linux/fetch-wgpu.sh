#!/bin/sh
set -eu
arch=$(uname -m)
case "$arch" in
    x86_64) digest=95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a ;;
    aarch64) digest=015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a ;;
    *) echo "Unsupported wgpu-native architecture: $arch" >&2; exit 1 ;;
esac

dest=$1
mkdir -p "$(dirname "$dest")"
tmp=$(mktemp -d "$dest.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
curl -fLsS --retry 2 -o "$tmp/archive.zip" \
    "https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-linux-$arch-release.zip"
echo "$digest  $tmp/archive.zip" | sha256sum -c -
unzip -q "$tmp/archive.zip" 'include/webgpu/*' lib/libwgpu_native.so -d "$tmp/sdk"
mv -T "$tmp/sdk" "$dest"
