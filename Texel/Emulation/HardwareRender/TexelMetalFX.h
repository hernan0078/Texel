// MetalFX spatial upscaling for the hardware-render presenter (TexelHardwareRender.c), which cannot speak
// Objective-C. Every pointer here is a Metal object (id<MTLDevice>, id<MTLCommandQueue>, id<MTLTexture>)
// borrowed from MoltenVK through VK_EXT_metal_objects. Original Texel code.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// True when this GPU and SDK have MetalFX spatial scaling (never in the Simulator).
bool texel_mfx_available(void *device);

/// What a Metal texture is, for checking it can feed or receive the scaler.
struct texel_mfx_texture_info {
    uint32_t width, height;
    uint32_t pixel_format;   // MTLPixelFormat
    uint32_t usage;          // MTLTextureUsage
    bool is_2d;              // MTLTextureType2D (2D arrays are viewed as 2D by texel_mfx_encode)
    bool is_2d_array;
    bool tracked;            // Metal tracks its hazards, which is what orders the scaler between Vulkan submits
    bool srgb;
};
bool texel_mfx_texture_info(void *texture, struct texel_mfx_texture_info *info);

/// A scaler for exactly these sizes and formats. Returns it once it is built, or NULL while it is being
/// built off the calling thread (after the same request has been seen on a few consecutive frames) or when
/// building it failed (`*failed` is then true and the same request is not tried again).
/// `linear` selects linear colour processing (sRGB textures, whose reads are already linear); otherwise perceptual.
void *texel_mfx_scaler(void *device, uint32_t input_width, uint32_t input_height, uint32_t input_format,
                       uint32_t output_width, uint32_t output_height, uint32_t output_format, bool linear, bool *failed);

/// The MTLTextureUsage the scaler needs on its output texture.
uint32_t texel_mfx_output_usage(void *scaler);

/// Encodes the scaler from `input` into `output` on a new command buffer of `queue` and commits it.
/// Call while holding the Vulkan queue lock, between the submit that finishes `input` and the one that reads `output`.
bool texel_mfx_encode(void *queue, void *scaler, void *input, void *output);

/// Forgets every scaler (waits for a build in progress). Call when the Vulkan context goes away.
void texel_mfx_reset(void);

#ifdef __cplusplus
}
#endif
