// Screen effects (LCD grid, CRT, scanlines) for the hardware-render presenter (TexelHardwareRender.c), which cannot
// speak Objective-C. Draws the core's picture through a fragment shader of ScreenEffects.metal into the image the
// present pass then shows, in the place MetalFX's scaler takes when it is on. Every pointer is a Metal object
// borrowed from MoltenVK through VK_EXT_metal_objects. Original Texel code.
#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Effect codes, as ScreenEffect.hardwareCode passes them.
enum { TEXEL_EFFECT_NONE = 0, TEXEL_EFFECT_LCD = 1, TEXEL_EFFECT_CRT = 2, TEXEL_EFFECT_SCANLINES = 3 };

/// Encodes `effect` from `input` (the core's image, 2D or a 2D array) into `output` (a render target the size of
/// the drawable) on a new command buffer of `queue` and commits it. `p0` and `p1` are the effect's first two
/// parameters (ScreenEffect.parameters). Call while holding the Vulkan queue lock, between the submit that
/// finishes `input` and the one that reads `output`.
bool texel_effect_encode(void *queue, int effect, float p0, float p1, void *input, void *output);

/// Forgets the shaders and texture views. Call when the Vulkan context goes away.
void texel_effect_reset(void);

#ifdef __cplusplus
}
#endif
