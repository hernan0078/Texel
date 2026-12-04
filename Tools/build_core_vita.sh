#!/usr/bin/env bash
# Build the signed ARM interpreter and Vita framebuffer core for the phone and simulator.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
src="$root/Vendor/vita-unicorn"
work="$root/Vendor/build-vita-tci"
name=texel_vita_libretro
tci_flags="-DTEXEL_TCI_POLL_TIMEOUT -DTEXEL_TCI_HELPER_PC -DTEXEL_TCI_PAIRS -DTEXEL_TCI_DATA_RAM"
. "$root/Tools/vita-cpu/prepare-unicorn.sh"
prepare_vita_unicorn "$src" "$root/Tools/patches/vita"
mkdir -p "$work/player"
printf_src="$root/Vendor/vita-freestanding-printf"
printf_rev=d8b9a6119ff5538107d66c12597294a0fa063cf3
if [[ ! -d "$printf_src/.git" ]]; then
    git init -q "$printf_src"
    git -C "$printf_src" remote add origin https://github.com/mpaland/printf.git
    git -C "$printf_src" fetch --quiet --depth=1 --filter=blob:none origin "$printf_rev"
    git -C "$printf_src" sparse-checkout set --no-cone '/printf.c' '/printf.h' '/LICENSE'
    git -C "$printf_src" checkout -q --detach "$printf_rev"
fi
[[ $(git -C "$printf_src" rev-parse HEAD) == "$printf_rev" ]] || { echo "Unexpected printf revision" >&2; exit 1; }
python3 "$root/Tools/vita-core/build-guest-libc.py" "$work/player/guest" "$printf_src"
for sdk in iphoneos iphonesimulator; do
    triple=arm64-apple-ios18.0
    engine="$work/VitaReference"
    if [[ "$sdk" == iphonesimulator ]]; then triple="$triple-simulator"; engine="$work/VitaPlayerSim"; fi
    fw="$work/player/$sdk/$name.framework"
    mkdir -p "$engine" "$fw"
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    (
        "$root/Tools/vita-core/build-shaders.sh" "$sdk" &&
        cmake -S "$src" -B "$engine" -G "Unix Makefiles" -DCMAKE_SYSTEM_NAME=iOS \
            -DCMAKE_OSX_SYSROOT="$sysroot" -DCMAKE_C_COMPILER_TARGET="$triple" -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
            -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$tci_flags" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
            -DBUILD_SHARED_LIBS=OFF -DUNICORN_ARCH=arm -DUNICORN_TCG_INTERPRETER=ON -DUNICORN_BUILD_TESTS=OFF -DUNICORN_INSTALL=OFF &&
        cmake --build "$engine" --parallel "${JOBS:-6}" --target unicorn_archive &&
        xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sysroot" -std=c11 -O3 -fobjc-arc -I"$src/include" \
            -c "$root/Tools/vita-core/motion_ios.m" -o "$engine/motion_ios.o" &&
        xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sysroot" -std=c11 -O3 -dynamiclib \
            -I"$root/Cores/include" -I"$src/include" -I"$work/player/guest" "$root/Tools/vita-core/"*.c "$engine/motion_ios.o" "$work/graphics/build-$sdk/libvita_gxp.a" "$engine/libunicorn.a" \
            -lc++ -lz -framework Foundation -framework Metal -framework CoreMotion -framework UIKit \
            -Wl,-dead_strip '-Wl,-exported_symbol,_retro_*' '-Wl,-exported_symbol,_texel_vita_*' \
            -install_name "@rpath/$name.framework/$name" -o "$fw/$name"
    ) >"$engine/player-build.log" 2>&1 || { tail -12 "$engine/player-build.log" >&2; exit 1; }
    cat >"$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string><key>CFBundleIdentifier</key><string>app.texel.core.vita</string>
<key>CFBundleName</key><string>$name</string><key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>18.0</string></dict></plist>
PLIST
    cp "$src/COPYING" "$src/COPYING.LGPL2" "$src/COPYING_GLIB" "$fw/"
    cp "$printf_src/LICENSE" "$fw/LICENSE-printf"
    cp "$root/Vendor/vita-vion/COPYING.txt" "$fw/LICENSE-Vion"
    cp "$work/graphics/SPIRV-Cross/LICENSE" "$fw/LICENSE-SPIRV-Cross"
    cp "$work/graphics/glslang/LICENSE.txt" "$fw/LICENSE-glslang"
    git -C "$work/headers/fmt" show HEAD:LICENSE >"$fw/LICENSE-fmt"
    git -C "$work/headers/spdlog" show HEAD:LICENSE >"$fw/LICENSE-spdlog"
    git -C "$work/headers/boost" show HEAD:LICENSE_1_0.txt >"$fw/LICENSE-Boost"
    printf '%s\n' "https://github.com/justjake/unicorn/tree/$(git -C "$src" rev-parse HEAD)" \
        "https://github.com/mpaland/printf/tree/$printf_rev" \
        "https://github.com/vion-app-org/Vion/tree/$(git -C "$root/Vendor/vita-vion" rev-parse HEAD)" \
        "https://github.com/KhronosGroup/glslang/tree/$(git -C "$work/graphics/glslang" rev-parse HEAD)" \
        "https://github.com/KhronosGroup/SPIRV-Cross/tree/$(git -C "$work/graphics/SPIRV-Cross" rev-parse HEAD)" >"$fw/SOURCE"
done
out=$(mktemp -d "$work/player/export.XXXXXX")
trap 'rm -rf "$out" 2>/dev/null' EXIT
xcodebuild -create-xcframework -framework "$work/player/iphoneos/$name.framework" \
    -framework "$work/player/iphonesimulator/$name.framework" -output "$out/$name.xcframework" >"$work/player/package.log" 2>&1 ||
    { tail -6 "$work/player/package.log" >&2; exit 1; }
mkdir -p "$root/Cores/$name.xcframework"
"$root/Tools/privacy/package-core-manifest.sh" "$out/$name.xcframework"
rsync -a --delete "$out/$name.xcframework/" "$root/Cores/$name.xcframework/"
