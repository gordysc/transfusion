#!/bin/sh
# Build the app window, or its checks with `build.sh test`.
set -eu
OPT_FLAGS="-O -whole-module-optimization"
if [ "${TF_DEBUG:-0}" = "1" ]; then
    OPT_FLAGS="-Onone"
fi
if [ "${1:-}" = "test" ]; then
    # The checks start the program themselves, so leave out App.swift, which starts the app.
    OUT=transfusion-ui-test
    set -- tests/workspace.swift
    for file in macos/workspace/*.swift; do
        [ "$file" = macos/workspace/App.swift ] || set -- "$@" "$file"
    done
else
    OUT=transfusion-ui
    set -- macos/workspace/*.swift
fi
swiftc -swift-version 5 $OPT_FLAGS -parse-as-library -target "$(uname -m)-apple-macosx14.0" "$@" -o "$OUT"
