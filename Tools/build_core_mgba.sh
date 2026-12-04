#!/bin/sh
# Builds the mGBA libretro core (MPL-2.0) for iOS and packages it as Cores/mgba_libretro.xcframework.
# The app embeds the framework without linking it and loads it at run time with dlopen.
# Usage: Tools/build_core_mgba.sh        (needs cmake and Xcode)
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
TAG=0.10.5
SRC="$ROOT/Vendor/mgba"
OUT="${TEXEL_MGBA_OUTPUT_DIR:-$ROOT/Cores}"
WORK="${TEXEL_MGBA_BUILD_DIR:-$ROOT/Vendor/build-mgba}"
MIN_IOS=18.0

if [ ! -d "$SRC" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone --depth 1 --branch "$TAG" https://github.com/mgba-emu/mgba.git "$SRC"
fi

patch="$ROOT/Tools/patches/mgba-0001-restore-patched-rom-on-cheat-reset.patch"
if ! git -C "$SRC" apply --reverse --check "$patch" 2>/dev/null; then
  git -C "$SRC" apply "$patch"
fi

build_slice() { # <name> <sysroot>
  NAME="$1"; SYSROOT="$2"
  cmake -S "$SRC" -B "$WORK/$NAME" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SYSROOT" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_LIBRETRO=ON -DBUILD_QT=OFF -DBUILD_SDL=OFF -DBUILD_SHARED=OFF -DBUILD_STATIC=OFF \
    -DBUILD_GL=OFF -DBUILD_GLES2=OFF -DBUILD_GLES3=OFF -DBUILD_TEST=OFF -DBUILD_SUITE=OFF \
    -DBUILD_PERF=OFF -DBUILD_EXAMPLE=OFF -DBUILD_PYTHON=OFF -DBUILD_HEADLESS=OFF -DBUILD_UPDATER=OFF \
    -DUSE_FFMPEG=OFF -DUSE_ZLIB=OFF -DUSE_MINIZIP=OFF -DUSE_PNG=OFF -DUSE_LIBZIP=OFF -DUSE_SQLITE3=OFF \
    -DUSE_ELF=OFF -DUSE_LUA=OFF -DUSE_JSON_C=OFF -DUSE_LZMA=OFF -DUSE_DISCORD_RPC=OFF -DUSE_EPOXY=OFF \
    -DUSE_GDB_STUB=OFF -DUSE_EDITLINE=OFF -DUSE_DEBUGGERS=OFF -DENABLE_SCRIPTING=OFF \
    -DSKIP_GIT=ON > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target mgba_libretro -j 8 > "$WORK/$NAME.build.log" 2>&1
  BIN=$(find "$WORK/$NAME" -name "mgba_libretro.*" \( -name "*.dylib" -o -name "*.so" \) | head -1)
  FW="$WORK/$NAME/mgba_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$BIN" "$FW/mgba_libretro"
  install_name_tool -id "@rpath/mgba_libretro.framework/mgba_libretro" "$FW/mgba_libretro"
  cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>mgba_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.mgba</string>
<key>CFBundleName</key><string>mgba_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>$TAG</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
EOF
  cp "$SRC/LICENSE" "$FW/LICENSE"
}

mkdir -p "$WORK" "$OUT"
build_slice ios iphoneos
build_slice sim iphonesimulator
rm -rf "$OUT/mgba_libretro.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/ios/mgba_libretro.framework" \
  -framework "$WORK/sim/mgba_libretro.framework" \
  -output "$OUT/mgba_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/mgba_libretro.xcframework"
echo "Built $OUT/mgba_libretro.xcframework"
