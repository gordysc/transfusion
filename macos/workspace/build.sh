#!/bin/sh
set -eu
swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" macos/workspace/*.swift -o transfusion-ui
