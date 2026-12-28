#!/bin/sh
# Build from the repository root without replacing a developer's native app.
set -eu
version=$(plutil -extract CFBundleShortVersionString raw macos/Info.plist)
if ! grep -Fqx "    version: \"$version\"" package.blood || [ "${RELEASE_TAG:-v$version}" != "v$version" ]; then
    echo "Expected package.blood, Info.plist and the release tag to agree on v$version" >&2
    exit 1
fi

mkdir -p dist
tmp=$(mktemp -d "$PWD/dist/build.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
export MACOSX_DEPLOYMENT_TARGET=14.4
for arch in arm64 x86_64; do
    case "$arch" in
        arm64) target=macos-arm64 ;;
        x86_64) target=macos-x64 ;;
    esac
    blood build --release --target "$target" -o "$tmp/transfusion-$arch"
    sh macos/workspace/build.sh "$arch" "$tmp/transfusion-ui-$arch"
done
for exe in transfusion transfusion-ui; do
    lipo -create "$tmp/$exe-arm64" "$tmp/$exe-x86_64" -output "$tmp/$exe"
    lipo "$tmp/$exe" -verify_arch arm64
    lipo "$tmp/$exe" -verify_arch x86_64
done

app="$tmp/image/Transfusion.app"
sh macos/bundle.sh "$tmp" "$app"
"$app/Contents/MacOS/transfusion" --help >/dev/null
ln -s /Applications "$tmp/image/Applications"
name=Transfusion-universal.dmg
hdiutil create -volname Transfusion -srcfolder "$tmp/image" -format UDZO "$tmp/$name"
hdiutil verify "$tmp/$name"
(cd "$tmp" && shasum -a 256 "$name" > SHA256SUMS)
mv "$tmp/$name" "$tmp/SHA256SUMS" dist/
