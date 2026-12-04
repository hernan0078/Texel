#!/bin/bash
# Build one of the six classic-console cores for iPhone and the arm64 simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
jobs=${JOBS:-6}
case "${1:-}" in
  mesen)   repo=libretro/Mesen; rev=0102910c39ad1a62bc3f784466f3f67ca9eae335 ;;
  mesens)  repo=libretro/Mesen-S; rev=9e4fdeb9b336470bc96beb8765b2e79c86a2da1e ;;
  clownmdemu) repo=Clownacy/clownmdemu-libretro; rev=004044c2cee2b3e3c7452145a40f7b5ea648d8c4 ;;
  pcsx_rearmed) repo=libretro/pcsx_rearmed; rev=7b0e8f8fadfbce3d170d195b9d9eecaabfa08c8e ;;
  melonds) repo=libretro/melonDS; rev=4081e8358e66f1ea11879560be6b813dfeaab75a ;;
  mupen64plus_next) repo=libretro/mupen64plus-libretro-nx; rev=15bada85906593376e8fd697f1b0b3af3a20f512 ;;
  all) for core in mesens mesen clownmdemu pcsx_rearmed melonds mupen64plus_next; do "$0" "$core"; done; exit ;;
  *) echo "Usage: $0 {mesen|mesens|clownmdemu|pcsx_rearmed|melonds|mupen64plus_next|all}" >&2; exit 2 ;;
esac
core=$1
name=${core}_libretro
src="$root/Vendor/${repo##*/}"
work="$root/Vendor/build-$core"
mkdir -p "$work" "$root/Cores"
if [[ ! -d "$src/.git" ]]; then
  git init -q "$src"
  git -C "$src" remote add origin "https://github.com/$repo.git"
fi
if ! git -C "$src" cat-file -e "$rev^{commit}" 2>/dev/null; then
  git -C "$src" fetch -q --depth=1 --filter=blob:none origin "$rev"
fi
git -C "$src" sparse-checkout set --no-cone '/*' '!**/tests/' '!**/test/' '!**/samples/' '!**/demos/' \
  '!*.nes' '!*.sfc' '!*.smc' '!*.z64' '!*.n64' '!*.nds' '!*.gba' '!*.gbc' '!*.gb' '!*.iso' '!*.pbp' '!*.chd'
git -C "$src" checkout -q --detach "$rev"
if [[ $core == clownmdemu ]]; then
  git -C "$src" submodule update -q --init --recursive --depth 1
fi
for patch in "$root"/Tools/patches/"$core"-*.patch; do
  [[ -f "$patch" ]] || continue
  if ! git -C "$src" apply --reverse --check "$patch" 2>/dev/null; then
    git -C "$src" apply "$patch"
  fi
done

build_slice() {
  local sdk=$1 triple=$2 slice="$work/$1" sdkpath file license=LICENSE
  sdkpath=$(xcrun --sdk "$sdk" --show-sdk-path)
  mkdir -p "$slice"
  if [[ $core == clownmdemu ]]; then
    cmake -S "$src" -B "$slice/cmake" -G "Unix Makefiles" -DCMAKE_SYSTEM_NAME=iOS \
      -DCMAKE_OSX_SYSROOT="$sdkpath" -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DUNITY_BUILD=ON
    cmake --build "$slice/cmake" -j "$jobs"
    file="$slice/cmake/clownmdemu_libretro.dylib"
    license=LICENCE.txt
  else
    # The makefiles write objects beside their sources. Keep the two targets independent.
    mkdir -p "$slice/source"
    rsync -a --exclude=.git "$src/" "$slice/source/"
    local cc="$(xcrun -f clang) -target $triple -isysroot $sdkpath"
    local cxx="$(xcrun -f clang++) -target $triple -isysroot $sdkpath"
    local -a args=("CC=$cc" "CXX=$cxx" "CC_AS=$cc" "IOSSDK=$sdkpath" "MINVERSION=")
    case "$core" in
      mesen|mesens)
        # The Darwin cross-build rule takes a complete Apple target triple.
        make -C "$slice/source/Libretro" -j"$jobs" platform=osx CROSS_COMPILE=1 \
          LIBRETRO_APPLE_PLATFORM="$triple" LIBRETRO_APPLE_ISYSROOT="$sdkpath" "${args[@]}"
        file="$slice/source/Libretro/${name}.dylib" ;;
      pcsx_rearmed)
        make -C "$slice/source" -f Makefile.libretro -j"$jobs" platform=ios-arm64 \
          DYNAREC=0 BUILTIN_GPU=neon "${args[@]}"
        file="$slice/source/${name}_ios.dylib"
        license=COPYING ;;
      melonds)
        make -C "$slice/source" -j"$jobs" platform=ios-arm64 JIT_ARCH= HAVE_OPENGL=0 HAVE_OPENGLES3=0 "${args[@]}"
        file="$slice/source/melonds_libretro_ios.dylib" ;;
      mupen64plus_next)
        make -C "$slice/source" -j"$jobs" platform=ios-arm64 WITH_DYNAREC= \
          HAVE_PARALLEL_RSP=0 HAVE_PARALLEL_RDP=0 HAVE_THR_AL=0 LLE=0 \
          'PLATCFLAGS=-DHAVE_POSIX_MEMALIGN -DIOS -DOS_IOS -DNO_ASM -Wno-error=implicit-function-declaration' "${args[@]}"
        file="$slice/source/mupen64plus_next_libretro_ios.dylib" ;;
    esac
  fi
  local fw="$slice/$name.framework" platform=IOS
  [[ $sdk == iphoneos ]] || platform=IOSSIMULATOR
  mkdir -p "$fw"
  cp "$file" "$fw/$name"
  install_name_tool -id "@rpath/$name.framework/$name" "$fw/$name"
  strip -x "$fw/$name"
  xcrun vtool -show-build "$fw/$name" | awk -v expected="$platform" '$1=="platform" && $2==expected {ok=1} END {exit !ok}'
  cp "$src/$license" "$fw/LICENSE"
  echo "https://github.com/$repo/tree/$rev" > "$fw/SOURCE"
  cat > "$fw/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>app.texel.core.${core//_/-}</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>18.0</string>
</dict></plist>
EOF
}

for sdk in iphoneos iphonesimulator; do
  triple=arm64-apple-ios18.0
  [[ $sdk == iphoneos ]] || triple+=-simulator
  echo "Building $name ($sdk)"
  # Run under errexit and retain the full compiler diagnostics on failure.
  (set -e; build_slice "$sdk" "$triple") > "$work/$sdk.log" 2>&1 &
  pid=$!
  wait "$pid" || { tail -15 "$work/$sdk.log" >&2; exit 1; }
done
out="$name.xcframework"
rm -rf "$work/$out" 2>/dev/null
xcodebuild -create-xcframework -framework "$work/iphoneos/$name.framework" \
  -framework "$work/iphonesimulator/$name.framework" -output "$work/$out"
mkdir -p "$root/Cores/$out"
"$root/Tools/privacy/package-core-manifest.sh" "$work/$out"
rsync -a --delete "$work/$out/" "$root/Cores/$out/"
