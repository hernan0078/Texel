#!/bin/sh
# Builds the PPSSPP libretro core (GPL-2.0-or-later) for iOS and packages it as Cores/ppsspp_libretro.xcframework,
# together with the support files the core reads at run time (Cores/ppsspp_assets).
# Built as an App Store configuration (no JIT; Texel selects the IR interpreter) and with FFmpeg, which PSP video
# (PSMF/MPEG cutscenes) needs. FFmpeg is the part of 3.0.2 that PPSSPP vendors in ext/ffmpeg (from
# hrydgard/ppsspp-ffmpeg b87f7c6) and compiles itself from ext/ffmpeg-build: LGPL-2.1-or-later, nothing GPL or nonfree
# enabled, no assembly, linked statically into the core. No submodule or prebuilt library is needed.
# Usage: Tools/build_core_ppsspp.sh        (needs cmake and Xcode)
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
COMMIT=77106069bf68fd80d4a7a5a519ae9d06b5677c4b
SRC="$ROOT/Vendor/ppsspp"
WORK="$ROOT/Vendor/build-ppsspp"
OUT="$ROOT/Cores"
MIN_IOS=15.0

if [ ! -d "$SRC" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone https://github.com/hrydgard/ppsspp.git "$SRC"
  git -C "$SRC" checkout "$COMMIT"
  git -C "$SRC" submodule update --init --recursive --depth 1 \
    libretro/libretro-common ext/armips ext/glslang ext/SPIRV-Cross ext/rapidjson ext/miniupnp ext/zstd \
    ext/cpu_features ext/rcheevos ext/libchdr ext/lua ext/freetype ext/nanosvg ext/aemu_postoffice \
    ext/discord-rpc ext/OpenXR-SDK
fi
for patch in "$ROOT"/Tools/patches/ppsspp-*.patch; do
  if ! git -C "$SRC" apply --reverse --check "$patch" 2>/dev/null; then
    git -C "$SRC" apply "$patch"
  fi
done

build_slice() { # <name> <IOS_PLATFORM>
  NAME="$1"; PLATFORM="$2"
  cmake -S "$SRC" -B "$WORK/$NAME" -DCMAKE_TOOLCHAIN_FILE=cmake/Toolchains/ios.cmake -DIOS_PLATFORM="$PLATFORM" \
    -DLIBRETRO=ON -DIOS_APP_STORE=ON -DUSE_FFMPEG=ON -DUSE_DISCORD=OFF -DUSE_MINIUPNPC=OFF \
    -DUSE_SYSTEM_LIBPNG=OFF -DUSE_CCACHE=OFF -DCMAKE_BUILD_TYPE=Release > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target ppsspp_libretro -j 8 > "$WORK/$NAME.build.log" 2>&1
  FW="$WORK/$NAME/ppsspp_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$WORK/$NAME/lib/ppsspp_libretro.dylib" "$FW/ppsspp_libretro"
  strip -x "$FW/ppsspp_libretro"
  install_name_tool -id "@rpath/ppsspp_libretro.framework/ppsspp_libretro" "$FW/ppsspp_libretro"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ppsspp_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.ppsspp</string>
<key>CFBundleName</key><string>ppsspp_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST
  cp "$SRC/LICENSE.TXT" "$FW/LICENSE"
  cp "$SRC/ext/ffmpeg/COPYING.LGPLv2.1" "$FW/LICENSE.FFmpeg"
  echo "PPSSPP $COMMIT, https://github.com/hrydgard/ppsspp, built by Tools/build_core_ppsspp.sh, with its vendored FFmpeg 3.0.2 (LGPL-2.1-or-later)" > "$FW/SOURCE"
}

mkdir -p "$WORK" "$OUT"
build_slice ios OS
build_slice sim SIMULATOR
rm -rf "$OUT/ppsspp_libretro.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/ios/ppsspp_libretro.framework" \
  -framework "$WORK/sim/ppsspp_libretro.framework" \
  -output "$OUT/ppsspp_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/ppsspp_libretro.xcframework"

# Support files: compatibility list, PSP system fonts and the UI atlases.
A="$WORK/sim/assets"; D="$OUT/ppsspp_assets"
rm -rf "$D" && mkdir -p "$D/lang"
cp -R "$A/compat.ini" "$A/flash0" "$A/ppge_atlas.meta" "$A/ppge_atlas.zim" "$A/font_atlas.meta" "$A/font_atlas.zim" \
  "$A/asciifont_atlas.meta" "$A/asciifont_atlas.zim" "$A/langregion.ini" "$D/"
cp "$A/lang/en_US.ini" "$D/lang/"
echo "Built $OUT/ppsspp_libretro.xcframework"
