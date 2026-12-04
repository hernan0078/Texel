#!/bin/sh
# Builds Texel for the simulator, installs it and launches with any extra arguments.
# Usage: Tools/run.sh <simulator-udid> [launch arguments]
set -e
cd "$(dirname "$0")/.."
SIM="$1"; shift
xcodebuild -project Texel.xcodeproj -scheme Texel -destination "id=$SIM" -derivedDataPath build -quiet build 2>&1 | grep -E "error|fatal" && exit 1
xcrun simctl terminate "$SIM" app.texel.emulator 2>/dev/null || true
xcrun simctl install "$SIM" build/Build/Products/Debug-iphonesimulator/Texel.app
xcrun simctl launch "$SIM" app.texel.emulator "$@"
