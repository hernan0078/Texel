// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Metal/Metal.h>
#include <unicorn/unicorn.h>

@interface TVTextureCache : NSObject
@end

uint32_t vita_texture_format(const uint32_t descriptor[4]);
id<MTLTexture> vita_metal_texture(id<MTLDevice> device, uc_engine *cpu, const uint32_t descriptor[4], TVTextureCache *cache);
id<MTLSamplerState> vita_metal_sampler(id<MTLDevice> device, const uint32_t descriptor[4], TVTextureCache *cache);
