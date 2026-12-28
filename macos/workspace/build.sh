#!/bin/sh
set -eu
app=Workspace.app/Contents
mkdir -p "$app/MacOS"
sed -e 's/com.gordysc.transfusion/com.gordysc.transfusion.workspace/' -e 's/<string>transfusion</<string>workspace</' -e 's/<string>Transfusion</<string>Transfusion Workspace</' macos/Info.plist > "$app/Info.plist"
swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" macos/workspace/*.swift -o "$app/MacOS/workspace"
codesign --force --sign - Workspace.app
