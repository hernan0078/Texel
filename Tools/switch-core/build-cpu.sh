#!/usr/bin/env bash
# Build the shared-memory ARM interpreter for MeloNX. Use the host dylib with
# its managed CPU check. The iOS archive links directly into the NativeAOT core.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
target=${1:-host}
work="$root/Vendor/build-switch/$target"
src="$root/Vendor/switch-unicorn"
source "$root/Tools/vita-cpu/prepare-unicorn.sh"
prepare_vita_unicorn "$src" "$root/Tools/patches/vita"
for patch in "$root"/Tools/patches/melonx-unicorn/*.patch; do
    if ! git -C "$src" apply --reverse --check "$patch" 2>/dev/null; then
        git -C "$src" apply --check "$patch"
        git -C "$src" apply "$patch"
    fi
done
mkdir -p "$work"

cmake_args=(-DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF
    '-DUNICORN_ARCH=arm;aarch64' -DUNICORN_TCG_INTERPRETER=ON
    -DUNICORN_BUILD_TESTS=OFF -DUNICORN_INSTALL=OFF)
clang_args=(-std=c11 -O2 -Wall -Wextra -Werror -I"$src/include")
# A64_CFLAGS adds compiler flags to the interpreter, e.g. A64_CFLAGS=-DA64_DIAG for the diagnostic build
# (event ring in the fault report and invariant checks; see a64/a64_internal.h).
if [[ -n "${A64_CFLAGS:-}" ]]; then
    read -r -a extra_flags <<< "$A64_CFLAGS"
    clang_args+=("${extra_flags[@]}")
fi
# A64_PROFILE=1 builds the opt-in profiling and slice-recording interpreter (a64/a64_profile.c) into
# Vendor/build-switch/<target>-profile. Never ship it.
out="$work"
if [[ "${A64_PROFILE:-0}" == "1" ]]; then
    clang_args+=(-DA64_PROFILE)
    out="$work-profile"
    mkdir -p "$out"
fi
case "$target" in
    host) ;;
    iphoneos|iphonesimulator)
        sysroot=$(xcrun --sdk "$target" --show-sdk-path)
        triple=arm64-apple-ios18.0
        if [[ "$target" == iphonesimulator ]]; then triple+=-simulator; fi
        cmake_args+=(-DCMAKE_SYSTEM_NAME=iOS "-DCMAKE_OSX_SYSROOT=$sysroot"
            "-DCMAKE_C_COMPILER_TARGET=$triple" -DCMAKE_OSX_ARCHITECTURES=arm64
            -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0)
        clang_args+=(-target "$triple" -isysroot "$sysroot")
        ;;
    *) echo "usage: $0 [host|iphoneos|iphonesimulator]" >&2; exit 2 ;;
esac
engine="$work/unicorn"
if [[ ! -f "$engine/libunicorn-static.a" || "${REBUILD_UNICORN:-0}" == "1" ]]; then
    cmake -S "$src" -B "$engine" "${cmake_args[@]}"
    grep -q '^#define CONFIG_ATOMIC64 1' "$engine/config-host.h" || {
        echo "The Switch interpreter requires native 64-bit atomic operations." >&2
        exit 1
    }
    cmake --build "$engine" --config Release --target unicorn -j "${JOBS:-6}"
fi
archives=("$engine/libunicorn-static.a" "$engine/libarm-softmmu.a" "$engine/libaarch64-softmmu.a" "$engine/libunicorn-common.a")
clang "${clang_args[@]}" -c "$root/Tools/switch-core/interpreter.c" -o "$out/interpreter.o"
clang "${clang_args[@]}" -O3 -c "$root/Tools/switch-core/a64/a64_decode.c" -o "$out/a64_decode.o"
clang "${clang_args[@]}" -O3 -mllvm -enable-tail-merge=false -c "$root/Tools/switch-core/a64/a64_exec.c" -o "$out/a64_exec.o"
clang "${clang_args[@]}" -O3 -mllvm -enable-tail-merge=false -c "$root/Tools/switch-core/a64/a64_neon.c" -o "$out/a64_neon.o"
clang "${clang_args[@]}" -O3 -c "$root/Tools/switch-core/a64/a64_profile.c" -o "$out/a64_profile.o"
a64_objs=("$out/interpreter.o" "$out/a64_decode.o" "$out/a64_exec.o" "$out/a64_neon.o" "$out/a64_profile.o")
if [[ "$target" == host ]]; then
    clang -dynamiclib "${a64_objs[@]}" "${archives[@]}" -o "$out/libtexel_switch_cpu.dylib"
else
    xcrun libtool -static -o "$out/libtexel_switch_cpu.a" "${a64_objs[@]}" "${archives[@]}"
fi
