#!/bin/bash
# Builds a Developer ID signed, notarized DimMachine.zip in ./dist
# Needs env: SIGN_ID (Developer ID Application identity), ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER
# (an App Store Connect API key, used by notarytool).
set -euo pipefail
cd "$(dirname "$0")"
OUT="$PWD/dist"; rm -rf "$OUT"; mkdir -p "$OUT"
APP="$OUT/DimMachine.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -target arm64-apple-macos13.0 -o "$APP/Contents/MacOS/DimMachine" main.swift
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --options runtime --timestamp --entitlements DimMachine.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$OUT/submit.zip"
xcrun notarytool submit "$OUT/submit.zip" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER" --wait
xcrun stapler staple "$APP"
spctl --assess --type execute --verbose=2 "$APP"
rm "$OUT/submit.zip"
ditto -c -k --keepParent "$APP" "$OUT/DimMachine.zip"
echo "Done: $OUT/DimMachine.zip"
