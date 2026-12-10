#!/bin/bash
# Builds DimMachine.app into ~/Applications (ad-hoc signed) and launches it.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DimMachine.app"
pkill -x DimMachine 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -o "$APP/Contents/MacOS/DimMachine" main.swift
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign "${SIGN_ID:--}" --entitlements DimMachine.entitlements "$APP"
open "$APP"
echo "DimMachine is running (menu bar)."
