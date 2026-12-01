#!/bin/bash
# Builds DimMachine.app into ~/Applications (ad-hoc signed) and launches it.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DimMachine.app"
pkill -x DimMachine 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS"
swiftc -O -o "$APP/Contents/MacOS/DimMachine" main.swift
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - --entitlements DimMachine.entitlements "$APP"
open "$APP"
echo "DimMachine is running (menu bar)."
