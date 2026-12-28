#!/bin/sh
# Builds build/Capillary.app. It signs with SIGN_ID, or else with the first "Apple Development"
# certificate of this Mac, so that macOS keeps the permissions between builds. Without a certificate,
# or with SIGN_ID=-, the signature is ad hoc, and macOS asks for permission again after each build.
set -eu
cd "$(dirname "$0")/.."
app=build/Capillary.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/tmp
clang -fobjc-arc packaging/icon.m -framework AppKit -o build/tmp/icon &
icon=$!
blood build app.main -o "$app/Contents/MacOS/capillary"
wait "$icon"
build/tmp/icon build/tmp/AppIcon.iconset
iconutil -c icns build/tmp/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cp packaging/Info.plist "$app/Contents/Info.plist"
id=${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2; exit}')}
codesign --force --sign "${id:--}" "$app"
echo "$app"
