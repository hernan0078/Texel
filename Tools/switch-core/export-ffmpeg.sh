#!/usr/bin/env bash
# Package the FFmpeg libraries (LGPL-3.0, from ffmpeg-kit) that MeloNX ships for iOS at the pinned revision. The
# Switch core loads them by framework path to decode game videos (MeloNX patch 0004); without them a title's
# opening film ends the session. Only the iPhone and simulator slices are kept.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
src="$root/Vendor/MeloNX"
work="$root/Vendor/build-switch/ffmpeg"
dir=src/MeloNX/MeloNX/Dependencies
libs=(avutil avcodec swresample)
rm -rf "$work"
mkdir -p "$work/export"
# The sparse checkout leaves out src/MeloNX, so read the files from the pinned commit itself.
paths=()
for lib in "${libs[@]}"; do paths+=("$dir/lib$lib.xcframework"); done
git -C "$src" archive HEAD "${paths[@]}" | tar -x -C "$work"
for lib in "${libs[@]}"; do
    name=lib$lib
    input="$work/$dir/$name.xcframework"
    output="$work/export/$name.xcframework"
    xcodebuild -create-xcframework -framework "$input/ios-arm64/$name.framework" \
        -framework "$input/ios-arm64_x86_64-simulator/$name.framework" -output "$output" >/dev/null
    sh "$root/Tools/privacy/package-core-manifest.sh" "$output"
    mkdir -p "$root/Cores/$name.xcframework"
    rsync -a --delete "$output/" "$root/Cores/$name.xcframework/"
done
