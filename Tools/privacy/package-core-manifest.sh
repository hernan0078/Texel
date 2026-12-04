#!/bin/sh
# Run after -create-xcframework so cached slices also receive the current declaration.
set -eu
xcframework=${1:?Pass the packaged xcframework directory}
core=$(basename "$xcframework" .xcframework)
case "$core" in
    azahar_libretro|dolphin_libretro|flycast_libretro|melonds_libretro|mesen_libretro|mesens_libretro|mgba_libretro|mupen64plus_next_libretro|pcsx_rearmed_libretro|play_libretro|texel_vita_libretro|libavutil)
        manifest=ContainerFiles ;;
    libavcodec|libswresample)
        # Switch video decoding; neither packaged slice imports a required-reason API (libavutil uses fstat).
        exit 0 ;;
    armsx2_libretro|Cemu|ppsspp_libretro|MoltenVK)
        manifest=$core ;;
    clownmdemu_libretro)
        # Neither packaged slice imports a required-reason API.
        exit 0 ;;
    *)
        echo "Review privacy API usage for $core before packaging it." >&2
        exit 1 ;;
esac
for framework in "$xcframework"/*/"$core.framework"; do
    test -f "$framework/$core"
    cp "$(dirname "$0")/$manifest/PrivacyInfo.xcprivacy" "$framework/PrivacyInfo.xcprivacy"
done
