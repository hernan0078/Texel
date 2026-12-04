#!/usr/bin/env bash
# Compile Vion's CPU adapter for both Apple targets. The Vita3K scheduler,
# renderer and package installer are separate libraries.
set -euo pipefail
. "$(dirname "$0")/prepare-vion.sh"
for sdk in iphoneos iphonesimulator; do
    target=arm64-apple-ios18.0
    if [[ "$sdk" == iphonesimulator ]]; then target="$target-simulator"; fi
    out="$WORK/adapter/$sdk"
    mkdir -p "$out"
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    for src in cpu disasm unicorn_cpu; do
        xcrun --sdk "$sdk" clang++ -std=c++20 -target "$target" -isysroot "$sysroot" -O2 -DNDEBUG \
            -DSPDLOG_FMT_EXTERNAL "${includes[@]}" -c "$VION/vita3k/cpu/src/$src.cpp" -o "$out/$src.o"
    done
    xcrun --sdk "$sdk" libtool -static -o "$out/libVitaCPU.a" "$out/cpu.o" "$out/disasm.o" "$out/unicorn_cpu.o"
done
