#!/bin/sh
# Builds the Dolphin libretro core (GameCube and Wii, GPL-2.0-or-later) for iOS and packages it as
# Cores/dolphin_libretro.xcframework, together with the "Sys" data the core reads at run time
# (Cores/dolphin_assets/Sys: game settings, fonts, DSP ROM replacements, Wii system data).
# The iOS build never maps executable memory on its own: with a frontend that answers neither
# RETRO_ENVIRONMENT_EXEC_MEM_ALLOC nor GET_JIT_CAPABLE (Texel), the core falls back to the Cached
# Interpreter and the software vertex loader.
# Usage: Tools/build_core_dolphin.sh        (needs cmake and Xcode; JOBS=6 by default)
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
COMMIT=0863ee3700978e826b0d95b72d4742e537a7325b
SRC="$ROOT/Vendor/dolphin"
WORK="$ROOT/Vendor/build-dolphin"
OUT="$ROOT/Cores"
MIN_IOS=15.0
JOBS="${JOBS:-6}"

if [ ! -d "$SRC" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone https://github.com/libretro/dolphin.git "$SRC"
  git -C "$SRC" checkout "$COMMIT"
  # Only the externals an iOS libretro build compiles (no Qt, SDL, FFmpeg, cubeb, libusb, hidapi, ...; the libretro glue needs mGBA for the Game Boy Player).
  git -C "$SRC" submodule update --init --depth 1 --recursive \
    Externals/SFML/SFML Externals/Vulkan-Headers Externals/VulkanMemoryAllocator Externals/bzip2/bzip2 \
    Externals/cpp-optparse/cpp-optparse Externals/curl/curl Externals/enet/enet Externals/fmt/fmt \
    Externals/glslang/glslang Externals/imgui/imgui Externals/implot/implot Externals/libspng/libspng \
    Externals/lz4/lz4 Externals/mGBA/mgba Externals/minizip-ng/minizip-ng Externals/pugixml/pugixml \
    Externals/spirv_cross/SPIRV-Cross Externals/tinygltf/tinygltf Externals/xxhash/xxHash \
    Externals/zlib-ng/zlib-ng Externals/zstd/zstd
  for PATCH in "$ROOT"/Tools/patches/dolphin-*.patch; do
    git -C "$SRC" apply "$PATCH"
  done
fi

build_slice() { # <name> <sdk>
  NAME="$1"; SDK="$2"
  cmake -S "$SRC" -B "$WORK/$NAME" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    `# pipe2 exists in the iOS 27 SDK only; with a lower deployment target curl must not use it.` \
    -DIOS=ON -DLIBRETRO=ON -DENABLE_VULKAN=ON -DUSE_MGBA=ON \
    -DHAVE_PIPE2=0 > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target dolphin_libretro -j "$JOBS" > "$WORK/$NAME.build.log" 2>&1
  FW="$WORK/$NAME/dolphin_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$WORK/$NAME/dolphin_libretro.dylib" "$FW/dolphin_libretro"
  strip -x "$FW/dolphin_libretro"
  install_name_tool -id "@rpath/dolphin_libretro.framework/dolphin_libretro" "$FW/dolphin_libretro"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>dolphin_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.dolphin</string>
<key>CFBundleName</key><string>dolphin_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST
  cp "$SRC/LICENSES/GPL-2.0-or-later.txt" "$FW/LICENSE"
  cp "$SRC/Externals/licenses.md" "$FW/THIRD-PARTY-LICENSES.md"
  echo "Dolphin (libretro) $COMMIT, https://github.com/libretro/dolphin, built by Tools/build_core_dolphin.sh with Tools/patches/dolphin-*.patch" > "$FW/SOURCE"
}

mkdir -p "$WORK" "$OUT"
# The simulator slice goes first so a build problem shows up before the long device build.
build_slice sim iphonesimulator
build_slice ios iphoneos
rm -rf "$OUT/dolphin_libretro.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/ios/dolphin_libretro.framework" \
  -framework "$WORK/sim/dolphin_libretro.framework" \
  -output "$OUT/dolphin_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/dolphin_libretro.xcframework"

# Support files. The core looks for <system directory>/dolphin-emu/Sys; Texel copies this folder to
# <system directory>/dolphin-emu on first use. Left out: desktop themes, the resource pack and input
# profiles (unused by a libretro core).
D="$OUT/dolphin_assets"
rm -rf "$D" && mkdir -p "$D/Sys"
for ITEM in GameSettings GC Wii Shaders Maps Load codehandler.bin totaldb.dsy wiitdb-en.txt; do
  [ -e "$SRC/Data/Sys/$ITEM" ] && cp -R "$SRC/Data/Sys/$ITEM" "$D/Sys/"
done
echo "Built $OUT/dolphin_libretro.xcframework"
