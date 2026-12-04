// The C side of Texel's libretro frontend: the parts Swift cannot express.
//  - a log callback (libretro's is variadic)
//  - hardware rendering: RETRO_ENVIRONMENT_SET_HW_RENDER with the Vulkan interface (libretro_vulkan.h),
//    on MoltenVK, presenting into a CAMetalLayer.
// Original Texel code. It includes libretro.h (MIT) and the Khronos Vulkan headers (Apache-2.0 / MIT).
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: Logging

/// Receives every formatted line a core logs. `level` is libretro's: 0 debug, 1 info, 2 warning, 3 error.
typedef void (*texel_log_sink_t)(int level, const char *message);
void texel_log_set_sink(texel_log_sink_t sink);

// MARK: Hardware rendering

/// Opens the Vulkan driver (the MoltenVK framework binary). Safe to call more than once.
bool texel_hw_load_vulkan(const char *library_path);

/// Handles the environment commands this file owns (log interface, hardware render, context negotiation).
/// Returns -1 when the command is not one of them, otherwise 0 or 1 as the environment callback's result.
int texel_hw_environment(unsigned command, void *data);

/// True once the core has asked for a hardware context and been given one.
bool texel_hw_requested(void);

/// Creates the instance, device (through the core's negotiation interface when it set one), surface and
/// swapchain on `metal_layer` (a CAMetalLayer), then calls the core's context_reset.
/// Call after retro_load_game returns true, on the thread that owns the layer.
bool texel_hw_context_create(void *metal_layer, uint32_t width, uint32_t height);

/// The layer's drawable size changed. The swapchain is rebuilt before the next frame.
void texel_hw_set_drawable_size(uint32_t width, uint32_t height);

/// Draws the image the core last passed to set_image. Call from the video refresh callback when it reports
/// RETRO_HW_FRAME_BUFFER_VALID.
void texel_hw_present(void);

/// Upscaling of the core's picture to the screen: 0 = off (the present pass samples the core's image),
/// 1 = MetalFX spatial. Takes effect on the next frame and may be changed at any time from any thread. When
/// MetalFX is unavailable, the enlargement is under 1.25x or anything fails, frames take the ordinary path
/// (the reason is logged once). Screenshots, thumbnails and the ambient glow show the upscaled picture.
/// TEXEL_METALFX_MAX_SCALE (environment) caps the scaler's enlargement; the present pass stretches the rest.
void texel_hw_set_upscaler(int mode);

/// True once at least one frame of this context has been shown through the upscaler.
bool texel_hw_upscaler_active(void);

/// A screen effect over the picture (ScreenEffect.hardwareCode: 0 none, 1 LCD grid, 2 CRT, 3 scanlines) with its
/// first two parameters. Drawn at the drawable's size in MetalFX's place, so it wins when both are on. Takes effect
/// on the next frame; any thread.
void texel_hw_set_screen_effect(int effect, float parameter0, float parameter1);

/// The size of the swapchain the last frame was drawn to. False before the first frame.
bool texel_hw_frame_size(uint32_t *width, uint32_t *height);

/// Draws a four-colour test image through the same path a core's frames take (red top left, green top
/// right, blue bottom left, white bottom right). For checking the presenter without a working core.
bool texel_hw_present_test_pattern(void);

/// Calls the core's context_destroy and releases every Vulkan object. Call after retro_unload_game.
void texel_hw_notify_context_destroy(void);
void texel_hw_context_destroy(void);

/// Forgets the core's callbacks. Call before loading another core.
void texel_hw_reset(void);

/// Counters for diagnostics: frames presented and swapchain rebuilds since the context was created.
uint64_t texel_hw_presented_frames(void);

/// Asks for a copy of the next picture shown. It is made on the emulation thread during `texel_hw_present`.
void texel_hw_request_capture(void);

/// The latest copy: BGRA, top row first. Returns its serial number (0 when there is none yet) and its size.
/// Pixels are written only when `capacity` is large enough; pass NULL to ask for the size alone.
uint64_t texel_hw_copy_capture(uint8_t *destination, size_t capacity, uint32_t *width, uint32_t *height);

/// Ambient glow: asks for a tiny copy (TEXEL_HW_AMBIENT_WIDTH x TEXEL_HW_AMBIENT_HEIGHT, BGRA) of the next picture shown.
/// The GPU scales it down while presenting and the copy is collected a few frames later, so the emulation thread
/// never waits for it. Ignored while an earlier request is still in flight.
enum { TEXEL_HW_AMBIENT_WIDTH = 64, TEXEL_HW_AMBIENT_HEIGHT = 36 };
void texel_hw_request_ambient(void);

/// The latest ambient copy (top row first) into `destination`, which must hold
/// TEXEL_HW_AMBIENT_WIDTH * TEXEL_HW_AMBIENT_HEIGHT * 4 bytes. Returns its serial number, 0 when there is none yet.
uint64_t texel_hw_copy_ambient(uint8_t *destination, size_t capacity);

/// A short description of the last failure, or an empty string.
const char *texel_hw_last_error(void);

/// The Vulkan device name, once a context exists.
const char *texel_hw_device_name(void);

#ifdef __cplusplus
}
#endif
