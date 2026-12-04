#!/bin/sh
# Builds the Play! PlayStation 2 libretro core (BSD-2-Clause) for iOS and packages it as Cores/play_libretro.xcframework.
# Play! only executes guest code through its code generator, so this build swaps the JIT backends for
# Texel's bytecode interpreter backend (Tools/play-interp): no executable memory is allocated.
# The app embeds the framework without linking it and loads it at run time with dlopen.
# Usage: Tools/build_core_play.sh        (needs cmake, git and Xcode)
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
COMMIT=1f27232772e484bfb79364b751b84f41f4c87481
SRC="$ROOT/Vendor/Play"
OUT="$ROOT/Cores"
WORK="$ROOT/Vendor/build-play"
PATCHES="$ROOT/Tools/play-interp"
MIN_IOS=18.0
JOBS="${JOBS:-6}"

if [ ! -d "$SRC" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone https://github.com/jpd002/Play-.git "$SRC"
  git -C "$SRC" checkout "$COMMIT"
  git -C "$SRC" submodule update --init --recursive
fi
# Apply Texel's changes once: the interpreter backend in CodeGen and a vertical blank counter in the libretro core.
if [ ! -f "$SRC/deps/CodeGen/src/Jitter_CodeGen_Interp.cpp" ]; then
  git -C "$SRC" apply "$PATCHES/play.patch"
  git -C "$SRC/deps/CodeGen" apply "$PATCHES/codegen.patch"
fi
cp "$PATCHES/Jitter_CodeGen_Interp.cpp" "$SRC/deps/CodeGen/src/"
cp "$PATCHES/Jitter_CodeGen_Interp.h" "$SRC/deps/CodeGen/include/"

build_slice() { # <name> <sysroot>
  NAME="$1"; SYSROOT="$2"
  cmake -S "$SRC" -B "$WORK/$NAME" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SYSROOT" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DTARGET_IOS=ON -DBUILD_PLAY=OFF -DBUILD_TESTS=OFF -DBUILD_LIBRETRO_CORE=ON \
    -DENABLE_AMAZON_S3=OFF -DCODEGEN_INTERP=ON > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target play_libretro -j "$JOBS" > "$WORK/$NAME.build.log" 2>&1
  BIN="$WORK/$NAME/Source/ui_libretro/play_libretro_ios.dylib"
  FW="$WORK/$NAME/play_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$BIN" "$FW/play_libretro"
  install_name_tool -id "@rpath/play_libretro.framework/play_libretro" "$FW/play_libretro"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>play_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.play</string>
<key>CFBundleName</key><string>play_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>0.30</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST
  cp "$SRC/License.txt" "$FW/LICENSE"
}

mkdir -p "$WORK" "$OUT"
build_slice ios iphoneos
build_slice sim iphonesimulator
rm -rf "$OUT/play_libretro.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/ios/play_libretro.framework" \
  -framework "$WORK/sim/play_libretro.framework" \
  -output "$OUT/play_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/play_libretro.xcframework"
echo "Built $OUT/play_libretro.xcframework"
