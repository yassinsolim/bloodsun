#!/bin/sh
# Builds "Blood Sun.app" in build/. Set BLOODSUN_SIGN to the name of a certificate, such as "Apple
# Development", so that macOS keeps the app's permissions when you build it again.
set -eu
cd "$(dirname "$0")"
app="build/Blood Sun.app"
version=$(sed -n 's/^ *version: "\(.*\)"/\1/p' package.blood)
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build -o "$app/Contents/MacOS/bloodsun"
cp native/mac/app/AppIcon.icns "$app/Contents/Resources/"
cp native/mac/app/Info.plist "$app/Contents/"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
codesign --force --sign "${BLOODSUN_SIGN:--}" "$app"
echo "Built $app"
