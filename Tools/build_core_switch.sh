#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/Vendor/build-switch"
src="$root/Vendor/MeloNX"
dotnet=${DOTNET:-$(command -v dotnet || true)}
if [[ -z "$dotnet" && -x "$work/dotnet/dotnet" ]]; then dotnet="$work/dotnet/dotnet"; fi
[[ -x "$dotnet" ]] || { echo 'Install .NET 10 and the mobile-librarybuilder workload, or set DOTNET.' >&2; exit 1; }
"$root/Tools/switch-core/prepare-melonx.sh"
build_slice() {
    local sdk=$1 rid=$2 platform=$3
    local dir="$work/$sdk" name=TexelSwitch
    # A64_PROFILE=1: the profiling interpreter (Tools/switch-core/a64/a64_profile.c), built beside the normal slice in
    # Vendor/build-switch/<sdk>-profile. It is never copied into Cores/.
    if [[ "${A64_PROFILE:-0}" == "1" ]]; then dir+=-profile; fi
    "$root/Tools/switch-core/build-cpu.sh" "$sdk"
    "$dotnet" publish "$src/src/Texel.Switch/Texel.Switch.csproj" -c Release -r "$rid" \
        -p:TexelInterpreterArchive="$dir/libtexel_switch_cpu.a" \
        -p:RestoreConfigFile="$work/NuGet.Config" -o "$dir/runtime"
    local fw="$dir/$name.framework"
    mkdir -p "$fw"
    cp "$dir/runtime/Texel.Switch.dylib" "$fw/$name"
    cp "$root/Tools/switch-core/PrivacyInfo.xcprivacy" "$fw/"
    cp "$src/LICENSE.txt" "$fw/LICENSE-MeloNX"
    cp "$src/distribution/legal/THIRDPARTY.md" "$fw/ThirdParty-MeloNX.txt"
    cp "$root/Vendor/switch-unicorn/COPYING" "$fw/LICENSE-Unicorn"
    cp "$root/Vendor/switch-unicorn/COPYING.LGPL2" "$fw/LICENSE-Unicorn-LGPL"
    cp "$root/Vendor/switch-unicorn/AUTHORS.TXT" "$fw/AUTHORS-Unicorn.txt"
    python3 "$root/Tools/switch-core/build-notices.py" "$fw"
    local sdk_root
    sdk_root=$(dirname "$("$dotnet" --list-sdks | tail -1 | sed -E 's/^[^[]+\[([^]]+)\]$/\1/')")
    cp "$sdk_root/LICENSE.txt" "$fw/LICENSE-DotNet"
    cp "$sdk_root/ThirdPartyNotices.txt" "$fw/ThirdParty-DotNet.txt"
    install_name_tool -id "@rpath/$name.framework/$name" "$fw/$name"
    python3 - "$fw/Info.plist" "$platform" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as output:
    plistlib.dump(dict(CFBundleIdentifier="app.texel.core.switch", CFBundleExecutable="TexelSwitch",
                      CFBundleName="TexelSwitch", CFBundlePackageType="FMWK", CFBundleVersion="1",
                      CFBundleShortVersionString="1.0", MinimumOSVersion="18.0",
                      CFBundleSupportedPlatforms=[sys.argv[2]]), output)
PY
}
if [[ ${1:-all} != iphonesimulator ]]; then build_slice iphoneos ios-arm64 iPhoneOS; fi
if [[ ${1:-all} != iphoneos ]]; then build_slice iphonesimulator iossimulator-arm64 iPhoneSimulator; fi
if [[ ${1:-all} == all && "${A64_PROFILE:-0}" != "1" ]]; then
    output="$work/export-$$"
    mkdir -p "$output"
    xcodebuild -create-xcframework -framework "$work/iphoneos/TexelSwitch.framework" \
        -framework "$work/iphonesimulator/TexelSwitch.framework" -output "$output/TexelSwitch.xcframework"
    mkdir -p "$root/Cores/TexelSwitch.xcframework"
    rsync -a --delete "$output/TexelSwitch.xcframework/" "$root/Cores/TexelSwitch.xcframework/"
    rm -r "$output"
    "$root/Tools/switch-core/export-ffmpeg.sh"
fi
