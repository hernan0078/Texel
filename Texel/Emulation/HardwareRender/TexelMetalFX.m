// MetalFX spatial upscaling for the hardware-render presenter. See TexelMetalFX.h.
//
// The presenter hands over Metal objects it exported from MoltenVK. A scaler is fixed to its input and output
// sizes and formats, and building one takes a few milliseconds, so it is built on a private queue once a
// request has been stable for a few frames; until then the presenter shows the frame the ordinary way.
// Original Texel code.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <os/lock.h>
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define TEXEL_HAS_METALFX 1
#else
#define TEXEL_HAS_METALFX 0
#endif

#include "TexelMetalFX.h"

bool texel_mfx_texture_info(void *texture, struct texel_mfx_texture_info *info) {
    id<MTLTexture> metal = (__bridge id<MTLTexture>)texture;
    if (!metal || !info) return false;
    info->width = (uint32_t)metal.width;
    info->height = (uint32_t)metal.height;
    info->pixel_format = (uint32_t)metal.pixelFormat;
    info->usage = (uint32_t)metal.usage;
    info->is_2d = metal.textureType == MTLTextureType2D;
    info->is_2d_array = metal.textureType == MTLTextureType2DArray;
    info->tracked = metal.hazardTrackingMode != MTLHazardTrackingModeUntracked;
    switch (metal.pixelFormat) {
    case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatBGRA10_XR_sRGB:
        info->srgb = true; break;
    default:
        info->srgb = false; break;
    }
    return true;
}

#if TEXEL_HAS_METALFX

struct scaler_key {
    uint32_t input_width, input_height, input_format, output_width, output_height, output_format;
    bool linear;
};

static bool same_key(const struct scaler_key *a, const struct scaler_key *b) {
    return a->input_width == b->input_width && a->input_height == b->input_height && a->input_format == b->input_format &&
           a->output_width == b->output_width && a->output_height == b->output_height &&
           a->output_format == b->output_format && a->linear == b->linear;
}

enum { STABLE_FRAMES = 3, FAILED_KEYS = 8, ARRAY_VIEWS = 4 };

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t build_queue;
static uint64_t generation;          // bumped by texel_mfx_reset so a build that finishes late is dropped
static id<MTLFXSpatialScaler> built; // the one scaler in use
static struct scaler_key built_key;
static bool building;
static struct scaler_key building_key;
static struct scaler_key asked_key;  // the request seen on the last frames, and how many in a row
static int asked_frames;
static struct scaler_key failed_keys[FAILED_KEYS];
static int failed_count;

// 2D views of 2D-array images (layer 0), kept with the texture they view so the pair stays unique.
static id<MTLTexture> array_sources[ARRAY_VIEWS], array_views[ARRAY_VIEWS];
static int array_next;

bool texel_mfx_available(void *device) {
    id<MTLDevice> metal = (__bridge id<MTLDevice>)device;
    if (!metal) return false;
    if (@available(iOS 16.0, *)) return [MTLFXSpatialScalerDescriptor supportsDevice:metal];
    return false;
}

static id<MTLFXSpatialScaler> build(id<MTLDevice> device, struct scaler_key key) {
    MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
    descriptor.inputWidth = key.input_width;
    descriptor.inputHeight = key.input_height;
    descriptor.outputWidth = key.output_width;
    descriptor.outputHeight = key.output_height;
    descriptor.colorTextureFormat = (MTLPixelFormat)key.input_format;
    descriptor.outputTextureFormat = (MTLPixelFormat)key.output_format;
    // Cores hand over display-ready (gamma-encoded) colours; sRGB textures are read as linear light.
    descriptor.colorProcessingMode = key.linear ? MTLFXSpatialScalerColorProcessingModeLinear
                                                : MTLFXSpatialScalerColorProcessingModePerceptual;
    return [descriptor newSpatialScalerWithDevice:device];
}

void *texel_mfx_scaler(void *device, uint32_t input_width, uint32_t input_height, uint32_t input_format,
                       uint32_t output_width, uint32_t output_height, uint32_t output_format, bool linear, bool *failed) {
    struct scaler_key key = { input_width, input_height, input_format, output_width, output_height, output_format, linear };
    *failed = false;
    void *answer = NULL;
    os_unfair_lock_lock(&lock);
    if (built && same_key(&built_key, &key)) {
        answer = (__bridge void *)built;
    } else {
        for (int i = 0; i < failed_count && i < FAILED_KEYS; i++) {
            if (same_key(&failed_keys[i], &key)) { *failed = true; break; }
        }
        if (!*failed && !(building && same_key(&building_key, &key))) {
            if (same_key(&asked_key, &key)) asked_frames++;
            else { asked_key = key; asked_frames = 1; }
            if (asked_frames >= STABLE_FRAMES && !building) {
                building = true;
                building_key = key;
                uint64_t started_generation = generation;
                id<MTLDevice> metal = (__bridge id<MTLDevice>)device;
                if (!build_queue) build_queue = dispatch_queue_create("app.texel.metalfx", DISPATCH_QUEUE_SERIAL);
                dispatch_async(build_queue, ^{
                    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
                    id<MTLFXSpatialScaler> scaler = build(metal, key);
                    double milliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000;
                    NSLog(@"texel-hw: MetalFX spatial scaler %ux%u -> %ux%u (format %u -> %u, %s) %s in %.1f ms",
                          key.input_width, key.input_height, key.output_width, key.output_height, key.input_format,
                          key.output_format, key.linear ? "linear" : "perceptual", scaler ? "built" : "FAILED", milliseconds);
                    os_unfair_lock_lock(&lock);
                    if (generation == started_generation) {
                        building = false;
                        if (scaler) {
                            built = scaler; // the previous one stays alive in the command buffers still using it
                            built_key = key;
                        } else {
                            failed_keys[failed_count % FAILED_KEYS] = key;
                            failed_count++;
                        }
                    }
                    os_unfair_lock_unlock(&lock);
                });
            }
        }
    }
    os_unfair_lock_unlock(&lock);
    return answer;
}

uint32_t texel_mfx_output_usage(void *scaler) {
    id<MTLFXSpatialScaler> metal = (__bridge id<MTLFXSpatialScaler>)scaler;
    return metal ? (uint32_t)metal.outputTextureUsage : 0;
}

static id<MTLTexture> flat_view(id<MTLTexture> texture) {
    if (texture.textureType == MTLTextureType2D) return texture;
    if (texture.textureType != MTLTextureType2DArray) return nil;
    for (int i = 0; i < ARRAY_VIEWS; i++) if (array_sources[i] == texture) return array_views[i];
    id<MTLTexture> view = [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D
                                                          levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
    if (!view) return nil;
    array_sources[array_next] = texture;
    array_views[array_next] = view;
    array_next = (array_next + 1) % ARRAY_VIEWS;
    return view;
}

bool texel_mfx_encode(void *queue, void *scaler, void *input, void *output) {
    id<MTLCommandQueue> commands = (__bridge id<MTLCommandQueue>)queue;
    id<MTLFXSpatialScaler> metal = (__bridge id<MTLFXSpatialScaler>)scaler;
    id<MTLTexture> source = flat_view((__bridge id<MTLTexture>)input);
    id<MTLTexture> target = (__bridge id<MTLTexture>)output;
    if (!commands || !metal || !source || !target) return false;
    id<MTLCommandBuffer> buffer = [commands commandBuffer];
    if (!buffer) return false;
    buffer.label = @"Texel MetalFX";
    metal.colorTexture = source;
    metal.inputContentWidth = MIN(source.width, metal.inputWidth);
    metal.inputContentHeight = MIN(source.height, metal.inputHeight);
    metal.outputTexture = target;
    [metal encodeToCommandBuffer:buffer];
    // The command buffer does not retain the scaler: hold it until the GPU is done with it. The handler also
    // logs the scaler's average GPU time every 600 frames.
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)metal;
        static double total;
        static int count;
        double seconds = done.GPUEndTime - done.GPUStartTime;
        if (done.status != MTLCommandBufferStatusCompleted || seconds <= 0) return;
        total += seconds;
        if (++count == 600) {
            NSLog(@"texel-hw: MetalFX GPU time %.3f ms per frame (%lux%lu -> %lux%lu)", total / count * 1000,
                  (unsigned long)metal.inputWidth, (unsigned long)metal.inputHeight,
                  (unsigned long)metal.outputWidth, (unsigned long)metal.outputHeight);
            total = 0;
            count = 0;
        }
    }];
    [buffer commit];
    return true;
}

void texel_mfx_reset(void) {
    dispatch_queue_t queue = nil;
    os_unfair_lock_lock(&lock);
    generation++;
    built = nil;
    building = false;
    asked_frames = 0;
    memset(&asked_key, 0, sizeof asked_key);
    failed_count = 0;
    for (int i = 0; i < ARRAY_VIEWS; i++) { array_sources[i] = nil; array_views[i] = nil; }
    queue = build_queue;
    os_unfair_lock_unlock(&lock);
    if (queue) dispatch_sync(queue, ^{});
}

#else // No MetalFX in this SDK (the Simulator): the presenter always takes the ordinary path.

bool texel_mfx_available(void *device) { (void)device; return false; }
void *texel_mfx_scaler(void *device, uint32_t input_width, uint32_t input_height, uint32_t input_format,
                       uint32_t output_width, uint32_t output_height, uint32_t output_format, bool linear, bool *failed) {
    *failed = true;
    return NULL;
}
uint32_t texel_mfx_output_usage(void *scaler) { return 0; }
bool texel_mfx_encode(void *queue, void *scaler, void *input, void *output) { return false; }
void texel_mfx_reset(void) {}

#endif
