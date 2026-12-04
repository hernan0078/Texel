#!/bin/bash
# Builds the ARMSX2 libretro core (GPL-3.0, a PCSX2 fork) for iOS and packages it as
# Cores/armsx2_libretro.xcframework, plus Cores/MoltenVK.xcframework (Apache-2.0), the Vulkan driver the
# core renders through. The app embeds both without linking them and loads them at run time with dlopen.
#
# The dependency recipe (versions, checksums, per-library options) follows ARMSX2's own
# .github/workflows/scripts/macos/build-dependencies-embedded.sh and build-dependencies-slice.sh, with
# two differences: a simulator slice is built too, and shaderc is added because this build keeps the
# Vulkan renderer on (upstream's iOS job turns it off).
#
# Usage: Tools/build_core_armsx2.sh [sim] [ios]     (default: both; needs cmake, python3 and Xcode)
#        JOBS=8 Tools/build_core_armsx2.sh sim
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

COMMIT=f41b5b5eb1d31727acdda895abd9cde85a7e1fb7     # ARMSX2/ARMSX2, 2026-11-20
SRC="$ROOT/Vendor/ARMSX2"
# Texel's patches (iOS libretro build plus the interpreter speed work) live in the repository.
PATCHES="$ROOT/Tools/patches/armsx2"
WORK="$ROOT/Vendor/build-armsx2"
DL="$WORK/downloads"
OUT="$ROOT/Cores"
MIN_IOS=18.0
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

FREETYPE=2.14.3
SDL=SDL3-3.4.12
ZSTD=1.5.7
LZ4=1.10.0
LIBPNG=1.6.58
LIBJPEGTURBO=3.2.0
LIBWEBP=1.6.0
PLUTOVG=1.3.2
PLUTOSVG=0.0.7
SHADERC=2026.2
SHADERC_GLSLANG=275822a6261ee689aadb1da5f09a0ec2f058685c
SHADERC_SPIRVHEADERS=58006c901d1d5c37dece6b6610e9af87fa951375
SHADERC_SPIRVTOOLS=6337eb62cadd7d124ac6789bf39c0f71148f0a73
MOLTENVK=1.4.1

SLICES=("$@")
[ ${#SLICES[@]} -eq 0 ] && SLICES=(sim ios)

log() { printf '\n== %s (%s)\n' "$*" "$(date +%H:%M:%S)"; }

# ---------------------------------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------------------------------
if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$SRC"
  git -C "$SRC" init -q
  git -C "$SRC" remote add origin https://github.com/ARMSX2/ARMSX2.git
fi
if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$COMMIT" ]; then
  git -C "$SRC" fetch --depth 1 origin "$COMMIT"
  git -C "$SRC" checkout -q --detach FETCH_HEAD
fi
# Later patches edit lines introduced by earlier ones. Compare cumulative patches so that
# rerunning a build, or upgrading a checkout with a previously applied prefix, works too.
apply_core_patches() (
  local series=("$PATCHES"/*.patch)
  [ -f "${series[0]}" ] || return 0
  local tmp matched p
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp" 2>/dev/null' EXIT
  index_git() { GIT_INDEX_FILE="$tmp/index" git -C "$SRC" "$@"; }
  index_git read-tree "$COMMIT"
  matched="$COMMIT"
  for p in "${series[@]}"; do
    index_git apply --cached "$p"
    index_git diff --cached --binary --no-ext-diff "$COMMIT" > "$tmp/series.diff"
    if git -C "$SRC" apply --reverse --check "$tmp/series.diff" 2>/dev/null; then
      matched=$(index_git write-tree)
    fi
  done
  index_git diff --cached --binary --no-ext-diff "$matched" > "$tmp/remaining.diff"
  if [ -s "$tmp/remaining.diff" ]; then
    git -C "$SRC" apply "$tmp/remaining.diff"
  fi
)
apply_core_patches

mkdir -p "$DL" "$OUT"
cd "$DL"
grep . > SHASUMS <<EOF
36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f  freetype-$FREETYPE.tar.xz
f07b958a9ac5020fb7a44cadb957f658b2149c3c8abb4f63145fac9303249db7  $SDL.tar.gz
eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3  zstd-$ZSTD.tar.gz
537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b  lz4-$LZ4.tar.gz
28eb403f51f0f7405249132cecfe82ea5c0ef97f1b32c5a65828814ae0d34775  libpng-$LIBPNG.tar.xz
e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564  libwebp-$LIBWEBP.tar.gz
6f30092cef9fb839779646608f4ee14ae3cbac989c47fa05e841b0841f09878e  libjpeg-turbo-$LIBJPEGTURBO.tar.gz
7bd4e79ce18b1d47517e7e91fbb7cf19d4f01942804a519bc7c0bf32b6325dd5  plutovg-$PLUTOVG.tar.gz
78561b571ac224030cdc450ca2986b4de915c2ba7616004a6d71a379bffd15f3  plutosvg-$PLUTOSVG.tar.gz
f924178e75e3293082481b25ed64d5e48a795b479dac3bd3c83d23070855df42  shaderc-$SHADERC.tar.gz
971848a1cc639ce8dc244e778b17efe0f690e32ac398a75e31d1c67ad06d3e0a  shaderc-glslang-$SHADERC_GLSLANG.tar.gz
a6cb1b300bb8171795e116457e858e555334749f9cacaed8068ae0ef8681110c  shaderc-spirv-headers-$SHADERC_SPIRVHEADERS.tar.gz
e156be0bd81c8812f1bff8e520422bfa9df61b3045587b9eb483185f1074a7b2  shaderc-spirv-tools-$SHADERC_SPIRVTOOLS.tar.gz
EOF
if ! shasum -sa 256 --check SHASUMS 2>/dev/null; then
  log "Downloading dependency sources"
  curl -fL --retry 3 \
    -O "https://sourceforge.net/projects/freetype/files/freetype2/$FREETYPE/freetype-$FREETYPE.tar.xz" \
    -O "https://libsdl.org/release/$SDL.tar.gz" \
    -O "https://github.com/facebook/zstd/releases/download/v$ZSTD/zstd-$ZSTD.tar.gz" \
    -O "https://github.com/lz4/lz4/releases/download/v$LZ4/lz4-$LZ4.tar.gz" \
    -O "https://downloads.sourceforge.net/project/libpng/libpng16/$LIBPNG/libpng-$LIBPNG.tar.xz" \
    -O "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$LIBJPEGTURBO/libjpeg-turbo-$LIBJPEGTURBO.tar.gz" \
    -O "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$LIBWEBP.tar.gz" \
    -O "https://github.com/sammycage/plutovg/archive/v$PLUTOVG/plutovg-$PLUTOVG.tar.gz" \
    -O "https://github.com/sammycage/plutosvg/archive/v$PLUTOSVG/plutosvg-$PLUTOSVG.tar.gz" \
    -O "https://github.com/google/shaderc/archive/v$SHADERC/shaderc-$SHADERC.tar.gz" \
    -O "https://github.com/KhronosGroup/glslang/archive/$SHADERC_GLSLANG/shaderc-glslang-$SHADERC_GLSLANG.tar.gz" \
    -O "https://github.com/KhronosGroup/SPIRV-Headers/archive/$SHADERC_SPIRVHEADERS/shaderc-spirv-headers-$SHADERC_SPIRVHEADERS.tar.gz" \
    -O "https://github.com/KhronosGroup/SPIRV-Tools/archive/$SHADERC_SPIRVTOOLS/shaderc-spirv-tools-$SHADERC_SPIRVTOOLS.tar.gz"
fi
shasum -a 256 --check --strict SHASUMS

# MoltenVK: Khronos' own release build. The all-platforms archive is the one that carries a simulator slice.
MVK_TAR="MoltenVK-all-$MOLTENVK.tar"
if [ ! -f "$MVK_TAR" ]; then
  curl -fL --retry 3 -o "$MVK_TAR" "https://github.com/KhronosGroup/MoltenVK/releases/download/v$MOLTENVK/MoltenVK-all.tar"
fi
echo "2c498bf8c98b88ba1e84c1f153403d4c1a8490c122d9e2a3df238b25d4e10557  $MVK_TAR" | shasum -a 256 --check --strict -

# ---------------------------------------------------------------------------------------------------
# One slice: static dependencies into a private prefix, then the core.
# ---------------------------------------------------------------------------------------------------
build_slice() { # <name> <sysroot>
  local NAME="$1" SYSROOT="$2"
  local S="$WORK/$NAME" PREFIX="$WORK/$NAME/deps" B="$WORK/$NAME/deps-build"
  mkdir -p "$PREFIX" "$B"
  local COMMON=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_SYSTEM_NAME=iOS
    -DCMAKE_OSX_SYSROOT="$SYSROOT"
    -DCMAKE_OSX_ARCHITECTURES=arm64
    -DCMAKE_SYSTEM_PROCESSOR=arm64
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS"
    -DCMAKE_PREFIX_PATH="$PREFIX"
    -DCMAKE_FIND_ROOT_PATH="$PREFIX"
    -DCMAKE_INSTALL_PREFIX="$PREFIX"
    -DCMAKE_MACOSX_BUNDLE=OFF
    -DBUILD_SHARED_LIBS=OFF
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5
  )
  dep() { # <stamp> <archive> <dir> <source subdir or .> [cmake args...]
    local STAMP="$1" ARCHIVE="$2" DIR="$3" SUB="$4"; shift 4
    [ -f "$B/$STAMP.done" ] && return 0
    log "$NAME: $STAMP"
    rm -rf "$B/$DIR"
    tar xf "$DL/$ARCHIVE" -C "$B"
    ( cd "$B/$DIR"
      cmake "${COMMON[@]}" "$@" -S "$SUB" -B _build > "$B/$STAMP.configure.log" 2>&1
      cmake --build _build --parallel "$JOBS" > "$B/$STAMP.build.log" 2>&1
      cmake --install _build > "$B/$STAMP.install.log" 2>&1 )
    touch "$B/$STAMP.done"
  }

  dep libpng "libpng-$LIBPNG.tar.xz" "libpng-$LIBPNG" . \
    -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_FRAMEWORK=OFF
  dep libjpeg "libjpeg-turbo-$LIBJPEGTURBO.tar.gz" "libjpeg-turbo-$LIBJPEGTURBO" . \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DWITH_SIMD=OFF -DWITH_TURBOJPEG=OFF
  if [ ! -f "$B/libwebp.done" ]; then
    dep libwebp "libwebp-$LIBWEBP.tar.gz" "libwebp-$LIBWEBP" . \
      -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
      -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
      -DWEBP_BUILD_EXTRAS=OFF
    # The tree's find module names only libwebp; a static build splits sharpyuv out, so fold it back in.
    libtool -static -o "$PREFIX/lib/libwebp_merged.a" "$PREFIX/lib/libwebp.a" "$PREFIX/lib/libsharpyuv.a" 2>/dev/null
    mv "$PREFIX/lib/libwebp_merged.a" "$PREFIX/lib/libwebp.a"
  fi
  dep zstd "zstd-$ZSTD.tar.gz" "zstd-$ZSTD" build/cmake \
    -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF
  dep lz4 "lz4-$LZ4.tar.gz" "lz4-$LZ4" build/cmake -DLZ4_BUILD_CLI=OFF -DLZ4_BUILD_LEGACY_LZ4C=OFF
  dep freetype "freetype-$FREETYPE.tar.xz" "freetype-$FREETYPE" . \
    -DFT_REQUIRE_PNG=TRUE -DFT_REQUIRE_ZLIB=TRUE -DFT_DISABLE_BZIP2=TRUE -DFT_DISABLE_BROTLI=TRUE \
    -DFT_DISABLE_HARFBUZZ=TRUE
  dep sdl3 "$SDL.tar.gz" "$SDL" . \
    -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_POWER=OFF -DSDL_SENSOR=OFF -DSDL_DIALOG=OFF -DSDL_TRAY=OFF \
    -DSDL_TEST_LIBRARY=OFF -DSDL_EXAMPLES=OFF
  dep plutovg "plutovg-$PLUTOVG.tar.gz" "plutovg-$PLUTOVG" . -DPLUTOVG_BUILD_EXAMPLES=OFF
  dep plutosvg "plutosvg-$PLUTOSVG.tar.gz" "plutosvg-$PLUTOSVG" . \
    -DPLUTOSVG_ENABLE_FREETYPE=ON -DPLUTOSVG_BUILD_EXAMPLES=OFF

  # shaderc, as one static archive with glslang and SPIRV-Tools folded in (libshaderc_combined.a).
  if [ ! -f "$B/shaderc.done" ]; then
    log "$NAME: shaderc"
    rm -rf "$B/shaderc-$SHADERC"
    tar xf "$DL/shaderc-$SHADERC.tar.gz" -C "$B"
    ( cd "$B/shaderc-$SHADERC/third_party"
      tar xf "$DL/shaderc-glslang-$SHADERC_GLSLANG.tar.gz" && mv "glslang-$SHADERC_GLSLANG" glslang
      tar xf "$DL/shaderc-spirv-headers-$SHADERC_SPIRVHEADERS.tar.gz" && mv "SPIRV-Headers-$SHADERC_SPIRVHEADERS" spirv-headers
      tar xf "$DL/shaderc-spirv-tools-$SHADERC_SPIRVTOOLS.tar.gz" && mv "SPIRV-Tools-$SHADERC_SPIRVTOOLS" spirv-tools
      cd ..
      patch -p1 < "$SRC/.github/workflows/scripts/common/shaderc-changes-static.patch" > "$B/shaderc.patch.log"
      cmake "${COMMON[@]}" -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
        -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_SKIP_TESTS=ON -DENABLE_GLSLANG_BINARIES=OFF -DGLSLANG_TESTS=OFF \
        -S . -B _build > "$B/shaderc.configure.log" 2>&1
      cmake --build _build --parallel "$JOBS" --target shaderc_combined > "$B/shaderc.build.log" 2>&1
      cp _build/libshaderc/libshaderc_combined.a "$PREFIX/lib/"
      cp -R libshaderc/include/shaderc "$PREFIX/include/" )
    touch "$B/shaderc.done"
  fi

  log "$NAME: armsx2_libretro (configure)"
  cmake -S "$SRC" -B "$S/core" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SYSROOT" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_PREFIX_PATH="$PREFIX" -DCMAKE_FIND_ROOT_PATH="$PREFIX" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_MACOSX_BUNDLE=OFF \
    -DENABLE_LIBRETRO=ON -DENABLE_QT_UI=OFF -DENABLE_SDL_FRONTEND=OFF -DENABLE_GSRUNNER=OFF \
    -DENABLE_TESTS=OFF -DENABLE_RECOMPILER_TEST_HOOKS=OFF -DENABLE_SETCAP=OFF -DUSE_BACKTRACE=OFF \
    -DUSE_VULKAN=ON -DX11_API=OFF -DWAYLAND_API=OFF -DDISABLE_ADVANCE_SIMD=TRUE \
    -DCMAKE_DISABLE_PRECOMPILE_HEADERS=ON > "$S/core.configure.log" 2>&1
  log "$NAME: armsx2_libretro (build)"
  cmake --build "$S/core" --target pcsx2-libretro --parallel "$JOBS" > "$S/core.build.log" 2>&1

  local BIN
  BIN=$(find "$S/core" -name "armsx2_libretro.dylib" | head -1)
  [ -n "$BIN" ] || { echo "armsx2_libretro.dylib not found for $NAME"; exit 1; }
  local FW="$S/armsx2_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$BIN" "$FW/armsx2_libretro"
  strip -x "$FW/armsx2_libretro"
  install_name_tool -id "@rpath/armsx2_libretro.framework/armsx2_libretro" "$FW/armsx2_libretro"
  cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>armsx2_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.armsx2</string>
<key>CFBundleName</key><string>armsx2_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>2.6.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
EOF
  if [ "$NAME" = ios ]; then
    log "$NAME: native Metal shaders"
    local shader_dir="$SRC/pcsx2/GS/Renderers/Metal" metal_dir="$S/metal-shaders" shader
    local air_files=()
    mkdir -p "$metal_dir"
    {
      for shader in cas convert fxaa interlace merge misc present tfx; do
        xcrun -sdk iphoneos metal -std=ios-metal2.3 -target air64-apple-ios17.0 \
          -c "$shader_dir/$shader.metal" -o "$metal_dir/$shader.air"
        air_files+=("$metal_dir/$shader.air")
      done
      xcrun -sdk iphoneos metallib "${air_files[@]}" -o "$FW/Metal23.metallib"
    } > "$B/metal-shaders.build.log" 2>&1
  fi
  cp "$SRC/COPYING.GPLv3" "$FW/LICENSE"
  printf 'ARMSX2 %s\nhttps://github.com/ARMSX2/ARMSX2\n' "$COMMIT" > "$FW/SOURCE"
}

START=$(date +%s)
ARGS=()
for slice in "${SLICES[@]}"; do
  case "$slice" in
    ios) build_slice ios iphoneos ;;
    sim) build_slice sim iphonesimulator ;;
    *) echo "unknown slice '$slice' (expected sim or ios)"; exit 2 ;;
  esac
done
# Package every slice that has been built, not only the ones built in this run.
for slice in ios sim; do
  [ -d "$WORK/$slice/armsx2_libretro.framework" ] && ARGS+=(-framework "$WORK/$slice/armsx2_libretro.framework")
done
rm -rf "$OUT/armsx2_libretro.xcframework"
xcodebuild -create-xcframework "${ARGS[@]}" -output "$OUT/armsx2_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/armsx2_libretro.xcframework"
# PCSX2's game patches (widescreen, no-interlacing), built from the pinned source's patches folder. Texel copies the
# archive into the core's resources folder (GameMemoryCards.preparePS2).
for slice in ios sim; do
  if [ -f "$WORK/$slice/core/pcsx2/patches.zip" ]; then
    mkdir -p "$OUT/armsx2_data" && cp "$WORK/$slice/core/pcsx2/patches.zip" "$OUT/armsx2_data/patches.zip"
    break
  fi
done

# MoltenVK: keep only the two iOS slices of the dynamic xcframework.
rm -rf "$WORK/moltenvk" && mkdir -p "$WORK/moltenvk"
MVK_IN="MoltenVK/MoltenVK/dynamic/MoltenVK.xcframework"
tar xf "$DL/$MVK_TAR" -C "$WORK/moltenvk" MoltenVK/LICENSE MoltenVK/MoltenVK/include \
  "$MVK_IN/ios-arm64" "$MVK_IN/ios-arm64_x86_64-simulator"
rm -rf "$OUT/MoltenVK.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/moltenvk/$MVK_IN/ios-arm64/MoltenVK.framework" \
  -framework "$WORK/moltenvk/$MVK_IN/ios-arm64_x86_64-simulator/MoltenVK.framework" \
  -output "$OUT/MoltenVK.xcframework"
cp "$WORK/moltenvk/MoltenVK/LICENSE" "$OUT/MoltenVK.xcframework/LICENSE"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/MoltenVK.xcframework"

# Headers the app's C shim compiles against: Vulkan (Apache-2.0 / MIT) and the libretro API (MIT).
rm -rf "$OUT/include" && mkdir -p "$OUT/include"
cp -R "$WORK/moltenvk/MoltenVK/MoltenVK/include/vulkan" "$WORK/moltenvk/MoltenVK/MoltenVK/include/vk_video" "$OUT/include/"
cp "$SRC/3rdparty/libretro/libretro.h" "$SRC/3rdparty/libretro/libretro_vulkan.h" "$OUT/include/"

du -sh "$OUT/armsx2_libretro.xcframework"/*/ "$OUT/MoltenVK.xcframework"/*/
echo "Built $OUT/armsx2_libretro.xcframework and $OUT/MoltenVK.xcframework in $(( $(date +%s) - START )) s"
