#!/bin/sh
# Download the pinned Blood toolchain, verify its SHA-256 and add it to PATH for later steps.
set -eu
version=0.0.25
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) platform=linux-x86_64 digest=0c5e90877eda2a174500dbe02f37b35b0c5e771a7e60919b3eb42cb517fd7e84 ;;
    Darwin-arm64) platform=macos-arm64 digest=d480f13c805a11a829297fd5dcc9cb0cef71fbcbbacae87725dd3edaabdbe566 ;;
    *) echo "No pinned Blood build for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac

dest="$RUNNER_TEMP/blood-$version"
archive="$RUNNER_TEMP/blood.tar.gz"
curl -fLsS --retry 3 -o "$archive" \
    "https://github.com/anomalyco/blood/releases/download/v$version/blood-$version-$platform.tar.gz"
echo "$digest  $archive" | shasum -a 256 -c -
mkdir -p "$dest"
tar -xzf "$archive" -C "$dest"
rm "$archive"
echo "$dest" >> "$GITHUB_PATH"
"$dest/blood" --version
