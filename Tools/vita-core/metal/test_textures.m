// SPDX-License-Identifier: GPL-3.0-or-later
#import "textures.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void test_bc_textures(id<MTLDevice> device, uc_engine *cpu, uint32_t address)
{
    const uint8_t bc1[4][8] = {
        {0,0xf8,0x1f,0,0xe4}, {0xe0,7},
        {0,0,0xff,0xff,0x0e}, {0xff,0xff}
    };
    uint32_t descriptor[] = {0x80000000, 0x65004004, address, 0x80000000};
    assert(uc_mem_write(cpu, address, bc1, sizeof(bc1)) == UC_ERR_OK);
    if (device.supportsBCTextureCompression) {
        uint8_t compressed[sizeof(bc1)];
        descriptor[1] = 0x65007007;
        id<MTLTexture> native = vita_metal_texture(device, cpu, descriptor, nil);
        assert(native && native.pixelFormat == MTLPixelFormatBC1_RGBA);
        [native getBytes:compressed bytesPerRow:16 fromRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0];
        assert(!memcmp(compressed, bc1, sizeof(bc1)));
        puts("Native BC1 upload passed");
        return;
    }
    id<MTLTexture> texture = vita_metal_texture(device, cpu, descriptor, nil);
    assert(texture && texture.pixelFormat == MTLPixelFormatRGBA8Unorm);
    uint8_t pixels[25][4];
    [texture getBytes:pixels bytesPerRow:20 fromRegion:MTLRegionMake2D(0,0,5,5) mipmapLevel:0];
    const uint8_t first_row[][4] = {{255,0,0,255},{0,0,255,255},{170,0,85,255},{85,0,170,255},{0,255,0,255}};
    assert(!memcmp(pixels, first_row, sizeof(first_row)));
    assert(!memcmp(pixels[20], (uint8_t[]){127,127,127,255, 0,0,0,0}, 8));
    assert(!memcmp(pixels[24], (uint8_t[]){255,255,255,255}, 4));

    uint8_t block[16] = {0x10,0x32,0x54,0x76,0x98,0xba,0xdc,0xfe, 0x1f,0,0,0xf8,0xe4,0xe4,0xe4,0xe4};
    descriptor[1] = 0x66003003;
    assert(uc_mem_write(cpu, address, block, sizeof(block)) == UC_ERR_OK);
    texture = vita_metal_texture(device, cpu, descriptor, nil);
    assert(texture);
    MTLRegion region = MTLRegionMake2D(0,0,4,4);
    [texture getBytes:pixels bytesPerRow:16 fromRegion:region mipmapLevel:0];
    assert(!memcmp(pixels[2], (uint8_t[]){85,0,170,34}, 4));
    for (unsigned i = 0; i < 16; ++i) assert(pixels[i][3] == 17*i);

    descriptor[1] = 0x67003003;
    const uint8_t indices[] = {0x88,0xc6,0xfa,0x88,0xc6,0xfa}; // Alpha selectors 0 through 7 twice.
    memcpy(block+2, indices, sizeof(indices));
    const uint8_t expected[][8] = {{210,0,180,150,120,90,60,30}, {0,210,42,84,126,168,0,255}};
    for (unsigned mode = 0; mode < 2; ++mode) {
        block[0] = expected[mode][0]; block[1] = expected[mode][1];
        assert(uc_mem_write(cpu, address, block, sizeof(block)) == UC_ERR_OK);
        texture = vita_metal_texture(device, cpu, descriptor, nil);
        assert(texture);
        [texture getBytes:pixels bytesPerRow:16 fromRegion:region mipmapLevel:0];
        for (unsigned i = 0; i < 16; ++i) assert(pixels[i][3] == expected[mode][i%8]);
    }
    puts("BC1, BC2 and BC3 RGBA uploads passed");
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device);
        uc_engine *cpu = NULL;
        assert(uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu) == UC_ERR_OK);
        const uint32_t address = 0x10000;
        assert(uc_mem_map(cpu, address, 4096, UC_PROT_ALL) == UC_ERR_OK);
        uint8_t pixels[64], actual[64], reference[64];
        for (unsigned i = 0; i < sizeof(pixels); ++i) pixels[i] = (uint8_t)i;
        assert(uc_mem_write(cpu, address, pixels, sizeof(pixels)) == UC_ERR_OK);

        TVTextureCache *cache = [TVTextureCache new];
        uint32_t descriptor[] = {0, 0x60007007, address, 0x80000000};
        MTLRegion region = MTLRegionMake2D(0, 0, 8, 8);
        id<MTLTexture> first = vita_metal_texture(device, cpu, descriptor, cache);
        assert(first && first == vita_metal_texture(device, cpu, descriptor, cache));
        [first getBytes:actual bytesPerRow:8 fromRegion:region mipmapLevel:0];
        assert(memcmp(pixels, actual, sizeof(pixels)) == 0);

        pixels[29] = 200;
        assert(uc_mem_write(cpu, address, pixels, sizeof(pixels)) == UC_ERR_OK);
        id<MTLTexture> rewritten = vita_metal_texture(device, cpu, descriptor, cache);
        assert(rewritten && rewritten != first);
        [rewritten getBytes:actual bytesPerRow:8 fromRegion:region mipmapLevel:0];
        assert(memcmp(pixels, actual, sizeof(pixels)) == 0);
        [first getBytes:actual bytesPerRow:8 fromRegion:region mipmapLevel:0];
        assert(actual[29] == 29);

        descriptor[1] = 0x00030003; // The same bytes in an 8 by 8 swizzled texture.
        id<MTLTexture> swizzled = vita_metal_texture(device, cpu, descriptor, cache);
        id<MTLTexture> uncached = vita_metal_texture(device, cpu, descriptor, nil);
        assert(swizzled && uncached && swizzled != rewritten);
        [swizzled getBytes:actual bytesPerRow:8 fromRegion:region mipmapLevel:0];
        [uncached getBytes:reference bytesPerRow:8 fromRegion:region mipmapLevel:0];
        assert(actual[1] == pixels[2] && memcmp(actual, reference, sizeof(actual)) == 0);

        id<MTLSamplerState> sampler = vita_metal_sampler(device, descriptor, cache);
        assert(sampler && sampler == vita_metal_sampler(device, descriptor, cache));
        descriptor[0] |= 1 << 10; // Change minification from nearest to linear.
        id<MTLSamplerState> linear = vita_metal_sampler(device, descriptor, cache);
        assert(linear && linear != sampler);

        test_bc_textures(device, cpu, address);
        assert(uc_mem_unmap(cpu, address, 4096) == UC_ERR_OK);
        descriptor[0] = 0;
        assert(!vita_metal_texture(device, cpu, descriptor, cache));
        assert(uc_close(cpu) == UC_ERR_OK);
        puts("Metal texture reuse, guest rewrites, swizzle, sampler state and unmapped memory passed");
    }
    return 0;
}
