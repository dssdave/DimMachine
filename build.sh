#!/bin/bash
# Builds DimMachine.app into ~/Applications and launches it.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DimMachine.app"
pkill -x DimMachine 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS"
swiftc -O -o "$APP/Contents/MacOS/DimMachine" main.swift
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>co.getcashflow.dimmachine</string>
<key>CFBundleName</key><string>DimMachine</string>
<key>CFBundleExecutable</key><string>DimMachine</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>NSLocationUsageDescription</key><string>DimMachine uses your approximate location only to calculate sunrise and sunset. It is never sent anywhere.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>DimMachine uses your approximate location only to calculate sunrise and sunset. It is never sent anywhere.</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
open "$APP"
echo "DimMachine is running (menu bar)."
