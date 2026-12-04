#!/usr/bin/env bash
# Compile Vita GXP translation and SPIRV-Cross for one Apple target.
set -euo pipefail
. "$(dirname "$0")/../vita-cpu/prepare-vion.sh"
sdk=${1:-macosx}
git -C "$VION" sparse-checkout add '/vita3k/shader/' '/vita3k/gxm/' '/vita3k/features/' \
    '/vita3k/threads/include/' '/vita3k/renderer/src/texture/astc_formats.inc'
mkdir -p "$WORK/graphics"
for lib in glslang SPIRV-Cross; do
    sha=$(git -C "$VION" ls-tree HEAD "external/$lib" | awk '{print $3}')
    url=$(git -C "$VION" config -f .gitmodules --get "submodule.external/$lib.url")
    checkout "$WORK/graphics/$lib" "$url" "$sha" '/*'
done
args=(-DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_BUILD_TYPE=Release -DTEXEL_ROOT="$ROOT")
case "$sdk" in
    iphoneos|iphonesimulator) args+=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$sdk" --show-sdk-path)" -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0) ;;
    macosx) ;;
    *) echo "Unknown Apple SDK: $sdk" >&2; exit 1 ;;
esac
dir="$WORK/graphics/build-$sdk"
cmake -S "$ROOT/Tools/vita-core/shader" -B "$dir" "${args[@]}"
cmake --build "$dir" --parallel "${JOBS:-6}"
