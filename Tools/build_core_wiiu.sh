#!/bin/sh
# Builds the Wii U core (MuffinEMU's Cemu-based core plus its plain-C bridge, MPL-2.0) for iOS and
# packages it as Cores/Cemu.xcframework. The app embeds the framework without linking it and loads
# it at run time with dlopen, like the mGBA core.
#
# Only src/ (the core) and src/ios/Bridge are compiled. MuffinEMU's Swift app (src/ios/App,
# src/ios/Packages) is GPL-3.0 and is never built or copied.
#
# Usage: Tools/build_core_wiiu.sh [sim|ios|all]     (default: all)
# Needs Xcode, cmake, git, python3 and perl. Ninja and the C/C++ libraries come from vcpkg, which
# the MuffinEMU repo pins as a submodule. Nothing is installed outside Vendor/.
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
COMMIT=80f216c822c41ce871b4d0ce12dd30f30f21dcf6
SRC="$ROOT/Vendor/Muffin-EMU"
OUT="$ROOT/Cores"
WORK="$ROOT/Vendor/build-wiiu"
PATCH="$ROOT/Tools/patches/muffin-texel.patch"
WHAT="${1:-all}"

# vcpkg: no telemetry, and keep its binary cache inside Vendor/ instead of ~/.cache.
export VCPKG_DISABLE_METRICS=1
export VCPKG_DEFAULT_BINARY_CACHE="$ROOT/Vendor/vcpkg-cache"
mkdir -p "$VCPKG_DEFAULT_BINARY_CACHE" "$WORK" "$OUT"

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$ROOT/Vendor"
  git clone https://github.com/MuffinEMU/Muffin-EMU.git "$SRC"
fi
cd "$SRC"
if [ "$(git rev-parse HEAD)" != "$COMMIT" ]; then git checkout -q "$COMMIT"; fi
git submodule update --init --depth 1 dependencies/ZArchive dependencies/cubeb dependencies/Vulkan-Headers \
  dependencies/imgui dependencies/metal-cpp dependencies/xbyak_aarch64 dependencies/astc-encoder
git submodule update --init dependencies/vcpkg   # full history: vcpkg resolves port versions from it
if git apply --check "$PATCH" 2>/dev/null; then git apply "$PATCH"; fi
# Texel's numbered patches on top (threaded PowerPC interpreter, ...), each applied once.
for EXTRA in "$ROOT"/Tools/patches/muffin-texel-0*.patch; do
  [ -f "$EXTRA" ] || continue
  if git apply --check "$EXTRA" 2>/dev/null; then git apply "$EXTRA"; fi
done
cd "$ROOT"

VCPKG="$SRC/dependencies/vcpkg"
[ -x "$VCPKG/vcpkg" ] || "$VCPKG/bootstrap-vcpkg.sh" -disableMetrics > "$WORK/vcpkg-bootstrap.log" 2>&1
NINJA=$(command -v ninja || "$VCPKG/vcpkg" fetch ninja 2>/dev/null | tail -1)
# Several vcpkg ports (openssl, curl, ...) need pkg-config on the host. When the Mac has none, build
# pkgconf with the same pinned vcpkg and point vcpkg at it.
if ! command -v pkg-config >/dev/null 2>&1; then
  HOSTTOOLS="$ROOT/Vendor/tools/vcpkg-host"
  [ -x "$HOSTTOOLS/arm64-osx/tools/pkgconf/pkgconf" ] || "$VCPKG/vcpkg" install pkgconf:arm64-osx --classic \
    --x-install-root="$HOSTTOOLS" > "$WORK/vcpkg-pkgconf.log" 2>&1
  export PKG_CONFIG="$HOSTTOOLS/arm64-osx/tools/pkgconf/pkgconf"
fi

build_slice() { # <name> <sysroot> <vcpkg triplet> <lto ON|OFF>
  NAME="$1"; SYSROOT="$2"; TRIPLET="$3"; LTO="$4"
  START=$(date +%s)
  cmake -S "$SRC" -B "$WORK/$NAME" -G Ninja -DCMAKE_MAKE_PROGRAM="$NINJA" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SYSROOT" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DTEXEL_VCPKG_TRIPLET="$TRIPLET" -DTEXEL_LTO="$LTO" \
    -DBUILD_HEADLESS_DYLIB=ON -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_BUILD_TYPE=Release \
    > "$WORK/$NAME.configure.log" 2>&1
  cmake --build "$WORK/$NAME" --target CemuBin > "$WORK/$NAME.build.log" 2>&1
  BUILT=$(find "$WORK/$NAME" "$SRC/bin" -type d -name Cemu.framework -not -path '*/CMakeFiles/*' | head -1)
  FW="$WORK/$NAME-out/Cemu.framework"
  rm -rf "$WORK/$NAME-out" && mkdir -p "$FW"
  cp "$BUILT/Cemu" "$FW/Cemu"
  strip -x "$FW/Cemu"
  install_name_tool -id "@rpath/Cemu.framework/Cemu" "$FW/Cemu"
  cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Cemu</string>
<key>CFBundleIdentifier</key><string>app.texel.core.wiiu</string>
<key>CFBundleName</key><string>Cemu</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>11.8</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>15.0</string>
</dict></plist>
EOF
  cp "$SRC/LICENSE.txt" "$FW/LICENSE"
  echo "$NAME: built in $(( $(date +%s) - START ))s, $(du -h "$FW/Cemu" | cut -f1)" | tee -a "$WORK/times.log"
}

case "$WHAT" in
  sim) build_slice sim iphonesimulator arm64-ios-simulator OFF ;;
  ios) build_slice ios iphoneos arm64-ios ON ;;
  all) build_slice sim iphonesimulator arm64-ios-simulator OFF
       build_slice ios iphoneos arm64-ios ON ;;
  *) echo "usage: $0 [sim|ios|all]"; exit 2 ;;
esac

ARGS=""
for NAME in ios sim; do
  [ -d "$WORK/$NAME-out/Cemu.framework" ] && ARGS="$ARGS -framework $WORK/$NAME-out/Cemu.framework"
done
rm -rf "$OUT/Cemu.xcframework"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $ARGS -output "$OUT/Cemu.xcframework"
"$ROOT/Tools/privacy/package-core-manifest.sh" "$OUT/Cemu.xcframework"

# The core's own data: shared fonts (SIL OFL) and per-title game profiles. Copied into the app
# bundle as the folder CemuData by project.yml.
rm -rf "$OUT/CemuData" && mkdir -p "$OUT/CemuData/resources"
cp -R "$SRC/bin/resources/sharedFonts" "$OUT/CemuData/resources/sharedFonts"
cp -R "$SRC/bin/gameProfiles" "$OUT/CemuData/gameProfiles"
echo "Built $OUT/Cemu.xcframework"
