// Screen effects for the hardware-render presenter. See TexelScreenEffectHW.h. Original Texel code; the shaders
// and their authors' notices are in ScreenEffects.metal.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>

#include "TexelScreenEffectHW.h"

// Must match ScreenEffectUniforms in ScreenEffects.metal.
struct effect_uniforms {
    simd_float2 source_origin, source_size, texture_size, output_size, grid_size, flags;
    simd_float4 parameters;
};

static id<MTLLibrary> library;
static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipelines;
static id<MTLTexture> array_source, array_view; // a 2D view of the core's 2D-array image (layer 0)
static bool logged_failure;

static NSString *function_name(int effect) {
    switch (effect) {
    case TEXEL_EFFECT_LCD: return @"screenEffectLCD";
    case TEXEL_EFFECT_CRT: return @"screenEffectCRT";
    case TEXEL_EFFECT_SCANLINES: return @"screenEffectScanlines";
    default: return nil;
    }
}

static bool is_srgb(MTLPixelFormat format) {
    return format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB;
}

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> device, NSString *name, MTLPixelFormat format) {
    NSString *key = [NSString stringWithFormat:@"%@.%lu", name, (unsigned long)format];
    id<MTLRenderPipelineState> state = pipelines[key];
    if (state) return state;
    if (!library) library = [device newDefaultLibrary];
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.label = [@"Texel screen effect " stringByAppendingString:name];
    descriptor.vertexFunction = [library newFunctionWithName:@"screenEffectVertex"];
    descriptor.fragmentFunction = [library newFunctionWithName:name];
    descriptor.colorAttachments[0].pixelFormat = format;
    NSError *error = nil;
    state = descriptor.vertexFunction && descriptor.fragmentFunction
        ? [device newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
    if (!state) {
        if (!logged_failure) NSLog(@"texel-hw: screen effect %@ has no pipeline: %@", name, error);
        logged_failure = true;
        return nil;
    }
    if (!pipelines) pipelines = [NSMutableDictionary new];
    pipelines[key] = state;
    NSLog(@"texel-hw: screen effect %@ ready (format %lu)", name, (unsigned long)format);
    return state;
}

static id<MTLTexture> flat_view(id<MTLTexture> texture) {
    if (texture.textureType == MTLTextureType2D) return texture;
    if (texture.textureType != MTLTextureType2DArray) return nil;
    if (array_source == texture) return array_view;
    array_view = [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D
                                                 levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
    array_source = array_view ? texture : nil;
    return array_view;
}

bool texel_effect_encode(void *queue, int effect, float p0, float p1, void *input, void *output) {
    id<MTLCommandQueue> commands = (__bridge id<MTLCommandQueue>)queue;
    id<MTLTexture> source = flat_view((__bridge id<MTLTexture>)input);
    id<MTLTexture> target = (__bridge id<MTLTexture>)output;
    NSString *name = function_name(effect);
    if (!commands || !source || !target || !name) return false;
    id<MTLRenderPipelineState> state = pipeline(commands.device, name, target.pixelFormat);
    if (!state) return false;

    // The console's grid: the frame's own lines, or a half or a third of them at a raised internal resolution.
    float height = (float)source.height;
    float divisor = fmaxf(1, roundf(height / 240));
    bool crt = effect == TEXEL_EFFECT_CRT;
    struct effect_uniforms uniforms = {
        .source_origin = simd_make_float2(0, 0),
        .source_size = simd_make_float2((float)source.width, height),
        .texture_size = simd_make_float2((float)source.width, height),
        .output_size = simd_make_float2((float)target.width, (float)target.height),
        .grid_size = simd_make_float2(fmaxf(1, roundf(source.width / divisor)), fmaxf(1, roundf(height / divisor))),
        // CRT works in linear light: it converts on its own whatever side isn't sRGB-typed.
        .flags = simd_make_float2(crt && !is_srgb(source.pixelFormat) ? 1 : 0, crt && !is_srgb(target.pixelFormat) ? 1 : 0),
        .parameters = simd_make_float4(p0, p1, 0, 0),
    };

    id<MTLCommandBuffer> buffer = [commands commandBuffer];
    if (!buffer) return false;
    buffer.label = @"Texel screen effect";
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return false;
    [encoder setRenderPipelineState:state];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof uniforms atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    // Logs the pass's average GPU time every 600 frames.
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
        static double total;
        static int count;
        double seconds = done.GPUEndTime - done.GPUStartTime;
        if (done.status != MTLCommandBufferStatusCompleted || seconds <= 0) return;
        total += seconds;
        if (++count == 600) {
            NSLog(@"texel-hw: screen effect %@ GPU time %.3f ms per frame (%lux%lu -> %lux%lu)", name, total / count * 1000,
                  (unsigned long)source.width, (unsigned long)source.height,
                  (unsigned long)target.width, (unsigned long)target.height);
            total = 0;
            count = 0;
        }
    }];
    [buffer commit];
    return true;
}

void texel_effect_reset(void) {
    library = nil;
    pipelines = nil;
    array_source = nil;
    array_view = nil;
    logged_failure = false;
}
