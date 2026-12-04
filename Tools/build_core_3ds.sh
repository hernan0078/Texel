#!/bin/sh
# Builds the Azahar Nintendo 3DS libretro core (GPL-2.0-or-later) for iOS and packages it as
# Cores/azahar_libretro.xcframework (device arm64 + simulator arm64).
# App Store configuration: ENABLE_GENERIC=ON leaves out Dynarmic (the CPU JIT), oaknut and the shader JIT,
# so the binary contains no code generator at all; the CPU runs on Azahar's interpreters.
# Renderer: Vulkan (through the frontend's MoltenVK) and the software renderer. Azahar has no OpenGL on Apple.
# ENABLE_BUILTIN_KEYBLOB=OFF: the upstream default embeds a blob of console crypto keys; Texel does not ship it.
# The app embeds the framework without linking it and loads it at run time with dlopen.
# Usage: Tools/build_core_3ds.sh        (needs cmake, git and Xcode)
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
COMMIT=6f293a24daa292bd02b4ffee1a2adb5435e1ae00
SRC="$ROOT/Vendor/azahar"
WORK="$ROOT/Vendor/build-azahar"
OUT="$ROOT/Cores"
PATCHES="$ROOT/Tools/patches"
MIN_IOS=18.0
JOBS="${JOBS:-6}"

if [ ! -d "$SRC" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone https://github.com/azahar-emu/azahar.git "$SRC"
  git -C "$SRC" checkout "$COMMIT"
fi
if [ ! -d "$SRC/externals/boost/boost" ]; then
  # The configure step refuses to run unless every submodule is present, including the desktop-only ones.
  git -C "$SRC" submodule update --init --recursive --depth 1 --jobs 4
fi
# Texel's changes, applied once.
for PATCH in "$PATCHES"/azahar-*.patch; do
  [ -f "$PATCH" ] || continue
  if git -C "$SRC" apply --check "$PATCH" 2>/dev/null; then git -C "$SRC" apply "$PATCH"; fi
done

build_slice() { # <name> <sysroot>
  NAME="$1"; SYSROOT="$2"
  cmake -S "$SRC" -B "$WORK/$NAME" \
    -DCMAKE_SYSTEM_NAME=iOS -DIOS=ON -DCMAKE_OSX_SYSROOT="$SYSROOT" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON "-DCMAKE_C_FLAGS=-DIOS -flto=thin" "-DCMAKE_CXX_FLAGS=-DIOS -flto=thin" \
    "-DCMAKE_SHARED_LINKER_FLAGS=-flto=thin" \
    -DENABLE_LIBRETRO=ON -DENABLE_GENERIC=ON -DENABLE_BUILTIN_KEYBLOB=OFF \
    -DENABLE_VULKAN=ON -DENABLE_SOFTWARE_RENDERER=ON -DENABLE_TESTS=OFF -DENABLE_LTO=OFF \
    -DCITRA_USE_PRECOMPILED_HEADERS=OFF -DCITRA_WARNINGS_AS_ERRORS=OFF -DENABLE_OPT=OFF \
    > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target citra_libretro -j "$JOBS" > "$WORK/$NAME.build.log" 2>&1
  BIN=$(find "$WORK/$NAME/bin" -name 'azahar_libretro*.dylib' | head -1)
  FW="$WORK/$NAME/azahar_libretro.framework"
  rm -rf "$FW" && mkdir -p "$FW"
  cp "$BIN" "$FW/azahar_libretro"
  strip -x "$FW/azahar_libretro"
  install_name_tool -id "@rpath/azahar_libretro.framework/azahar_libretro" "$FW/azahar_libretro"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>azahar_libretro</string>
<key>CFBundleIdentifier</key><string>app.texel.core.azahar</string>
<key>CFBundleName</key><string>azahar_libretro</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST
  cp "$SRC/license.txt" "$FW/LICENSE"
  echo "Azahar $COMMIT, https://github.com/azahar-emu/azahar, built by Tools/build_core_3ds.sh" > "$FW/SOURCE"
  codesign --force --sign - --timestamp=none "$FW"
}

mkdir -p "$WORK" "$OUT"
build_slice ios iphoneos
build_slice sim iphonesimulator
rm -rf "$OUT/azahar_libretro.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/ios/azahar_libretro.framework" \
  -framework "$WORK/sim/azahar_libretro.framework" \
  -output "$OUT/azahar_libretro.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/azahar_libretro.xcframework"
echo "Built $OUT/azahar_libretro.xcframework"
