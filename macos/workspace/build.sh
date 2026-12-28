#!/bin/sh
set -eu
OPT_FLAGS="-O -whole-module-optimization"
if [ "${TF_DEBUG:-0}" = "1" ]; then
    OPT_FLAGS="-Onone"
fi
swiftc -swift-version 5 $OPT_FLAGS -parse-as-library -target "$(uname -m)-apple-macosx14.0" macos/workspace/*.swift -o transfusion-ui
