#!/usr/bin/env bash
# Build the device-only Cortex-A9 comparison used for Vita development.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="$ROOT/Vendor/vita-unicorn"
WORK="$ROOT/Vendor/build-vita-tci"
PATCHES="$ROOT/Tools/patches/vita"
APP="$WORK/probe"
mkdir -p "$APP"

. "$HERE/prepare-unicorn.sh"
prepare_vita_unicorn "$SRC" "$PATCHES"
"$HERE/build-adapter.sh" > "$WORK/adapter-build.log" 2>&1 || { tail -12 "$WORK/adapter-build.log" >&2; exit 1; }

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
for name in VitaReference VitaCandidate; do
    flags=""
    if [[ "$name" == VitaCandidate ]]; then flags="-DTEXEL_TCI_HELPER_PC=1"; fi
    dir="$WORK/$name"
    mkdir -p "$dir"
    (
        cmake -S "$SRC" -B "$dir" -G "Unix Makefiles" -DCMAKE_SYSTEM_NAME=iOS \
            -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 -DCMAKE_OSX_ARCHITECTURES=arm64 \
            -DCMAKE_C_COMPILER_TARGET=arm64-apple-ios18.0 -DCMAKE_C_FLAGS="$flags" -DCMAKE_BUILD_TYPE=Release \
            -DBUILD_SHARED_LIBS=OFF -DUNICORN_ARCH=arm -DUNICORN_TCG_INTERPRETER=ON \
            -DUNICORN_BUILD_TESTS=OFF -DUNICORN_INSTALL=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 &&
        cmake --build "$dir" --parallel 6 --target unicorn_archive
    ) > "$dir/build.log" 2>&1 || { tail -15 "$dir/build.log" >&2; exit 1; }
    if [[ "$name" == VitaReference ]]; then
        xcrun --sdk iphoneos clang -target arm64-apple-ios18.0 -isysroot "$SDK" -O2 -std=c11 \
            -I"$SRC/include" -c "$HERE/guest_boot.c" -o "$dir/guest_boot.o"
        xcrun --sdk iphoneos clang -target arm64-apple-ios18.0 -isysroot "$SDK" -O2 -std=c11 \
            -I"$SRC/include" -c "$HERE/../vita-core/guest_image.c" -o "$dir/guest_image.o"
        xcrun --sdk iphoneos libtool -static -o "$WORK/libTexelVitaStartup.a" \
            "$dir/guest_boot.o" "$dir/guest_image.o" "$dir/libunicorn.a" >"$dir/startup-link.log" 2>&1 || { tail -8 "$dir/startup-link.log" >&2; exit 1; }
    fi
    fw="$APP/$name.framework"
    mkdir -p "$fw"
    xcrun --sdk iphoneos clang -target arm64-apple-ios18.0 -isysroot "$SDK" -O3 -dynamiclib \
        -I"$SRC/include" "$HERE/workload.c" "$dir/libunicorn.a" -Wl,-exported_symbol,_vita_workload \
        -install_name "@rpath/$name.framework/$name" -o "$fw/$name"
    /usr/libexec/PlistBuddy -c Clear -c 'Add :CFBundlePackageType string FMWK' \
        -c "Add :CFBundleIdentifier string app.texel.probe.$name" -c "Add :CFBundleExecutable string $name" \
        -c 'Add :CFBundleShortVersionString string 1.0' -c 'Add :CFBundleVersion string 1' \
        -c 'Add :MinimumOSVersion string 18.0' -c Save "$fw/Info.plist" >/dev/null
done
cp "$HERE/Probe.m" "$HERE/project.yml" "$APP/"
(cd "$APP" && xcodegen generate >/dev/null)
xcodebuild -quiet -project "$APP/VitaCPUProbe.xcodeproj" -scheme VitaCPUProbe -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$WORK/xcode" -allowProvisioningUpdates build \
    > "$WORK/probe-build.log" 2>&1 || { tail -15 "$WORK/probe-build.log" >&2; exit 1; }
echo "$WORK/xcode/Build/Products/Release-iphoneos/VitaCPUProbe.app"
