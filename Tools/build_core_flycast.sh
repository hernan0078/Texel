#!/bin/bash
# Experimental Dreamcast libretro build, with interpreter-only SH-4, ARM7 and DSP.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
src="$root/Vendor/flycast"
work="$root/Vendor/build-flycast"
pin=105342d53fc181493cd372c8f1ebf5c49621ed1a
if [[ ! -d "$src/.git" ]]; then
    git init -q "$src"
    git -C "$src" remote add origin https://github.com/flyinghead/flycast.git
    git -C "$src" config remote.origin.promisor true
    git -C "$src" config remote.origin.partialclonefilter blob:none
    git -C "$src" sparse-checkout init --cone
    git -C "$src" sparse-checkout set core shell/cmake shell/libretro resources/i18n
    git -C "$src" fetch -q --depth=1 --filter=blob:none origin "$pin"
    git -C "$src" checkout -q --detach FETCH_HEAD
fi
[[ $(git -C "$src" rev-parse HEAD) == "$pin" ]] || { echo "Unexpected Flycast revision" >&2; exit 1; }
for patch in "$root"/Tools/patches/flycast-*.patch; do
    if ! git -C "$src" apply --reverse --check "$patch" 2>/dev/null; then
        git -C "$src" apply "$patch"
    fi
done
git -C "$src" submodule update --init --recursive --depth 1 --jobs 4 -- core/deps/libchdr core/deps/asio core/deps/libjuice core/deps/tinygettext
for sdk in iphonesimulator iphoneos; do
    cmake -S "$src" -B "$work/$sdk" \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_C_FLAGS=-DTARGET_NO_REC -DTEXEL_DREAMCAST_ONLY" "-DCMAKE_CXX_FLAGS=-DTARGET_NO_REC -DTEXEL_DREAMCAST_ONLY" \
        -DLIBRETRO=ON -DUSE_GLES=ON -DUSE_OPENGL=ON -DUSE_VULKAN=OFF -DUSE_BREAKPAD=OFF \
        -DUSE_HOST_LIBZIP=OFF -DUSE_LUA=OFF -DUSE_OPENMP=OFF -DENABLE_CTEST=OFF
    cmake --build "$work/$sdk" --target flycast_libretro --parallel "${JOBS:-4}"
    name=flycast_libretro
    fw="$work/$sdk/$name.framework"
    mkdir -p "$fw"
    cp "$work/$sdk/$name.dylib" "$fw/$name"
    strip -x "$fw/$name"
    install_name_tool -id "@rpath/$name.framework/$name" "$fw/$name"
    cat >"$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>app.texel.core.flycast</string>
<key>CFBundleName</key><string>$name</string><key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1</string>
<key>MinimumOSVersion</key><string>18.0</string></dict></plist>
PLIST
    cp "$src/LICENSE" "$fw/LICENSE"
    echo "https://github.com/flyinghead/flycast/tree/$pin" >"$fw/SOURCE"
    mkdir -p "$fw/Licenses"
    while IFS= read -r file; do
        cp "$file" "$fw/Licenses/$(echo "${file#"$src/core/deps/"}" | tr '/' '-')"
    done < <(find "$src/core/deps" -type f \( -name 'COPYING*' -o -name 'LICENSE*' \) -size -256k 2>/dev/null)

done
stage=$(mktemp -d)
trap 'rm -rf "$stage" 2>/dev/null' EXIT
xcodebuild -create-xcframework -framework "$work/iphoneos/$name.framework" \
    -framework "$work/iphonesimulator/$name.framework" -output "$stage/$name.xcframework"
mkdir -p "$root/Cores/$name.xcframework"
"$root/Tools/privacy/package-core-manifest.sh" "$stage/$name.xcframework"
rsync -a --delete "$stage/$name.xcframework/" "$root/Cores/$name.xcframework/"
