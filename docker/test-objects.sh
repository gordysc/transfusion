#!/bin/sh
set -eu
command -v rclone >/dev/null || { echo "Install rclone first (brew install rclone)." >&2; exit 1; }
container=$(docker run --rm -d -p 127.0.0.1:10000:10000 \
    mcr.microsoft.com/azure-storage/azurite:3.35.0 \
    azurite-blob --blobHost 0.0.0.0 --skipApiVersionCheck)
trap 'docker stop "$container" >/dev/null' EXIT
curl -sS --retry 12 --retry-all-errors --retry-delay 1 -o /dev/null http://127.0.0.1:10000/
/usr/bin/python3 tests/objects.py
