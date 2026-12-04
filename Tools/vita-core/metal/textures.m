// SPDX-License-Identifier: GPL-3.0-or-later
#import "textures.h"
#include "../guest_memory.h"
#include <string.h>

@interface TVTextureEntry : NSObject
@property (nonatomic, strong) NSData *guestBytes;
@property (nonatomic, strong) id<MTLTexture> texture;
@end
@implementation TVTextureEntry
@end

@interface TVTextureCache ()
@property (nonatomic, strong) NSCache<NSData *, TVTextureEntry *> *textures;
@property (nonatomic, strong) NSCache<NSData *, id<MTLSamplerState>> *samplers;
@property (nonatomic, strong) NSMutableData *scratch;
@end

@implementation TVTextureCache
- (instancetype)init
{
    self = [super init];
    if (self) {
        _textures = [NSCache new];
        _textures.countLimit = 128;
        _textures.totalCostLimit = 64 * 1024 * 1024;
        _samplers = [NSCache new];
        _samplers.countLimit = 128;
        _scratch = [NSMutableData new];
    }
    return self;
}
@end

uint32_t vita_texture_format(const uint32_t w[4])
{
    return (w[0]&0x80000000u)|(w[1]&0x1f000000u)|((w[3]>>16)&0x7000u);
}

static unsigned spread(unsigned x)
{
    x=(x|(x<<8))&0x00ff00ff; x=(x|(x<<4))&0x0f0f0f0f;
    x=(x|(x<<2))&0x33333333; return (x|(x<<1))&0x55555555;
}

static size_t texel(unsigned x,unsigned y,unsigned width,unsigned height,uint32_t layout)
{
    if (layout==0x80000000u)
        return ((size_t)(y/32)*((width+31)/32)+(x/32))*1024 + 32*(y&31)+(x&31);
    unsigned side=MIN(width,height), mask=side-1;
    return (size_t)((x&~mask)|(y&~mask))*side + (spread(x&mask)<<1)+spread(y&mask);
}

static void decode_bc_block(const uint8_t *block, MTLPixelFormat format, uint8_t rgba[16][4])
{
    const bool bc1 = format == MTLPixelFormatBC1_RGBA;
    const uint8_t *color = block + (bc1 ? 0 : 8);
    uint16_t endpoints[2];
    uint8_t palette[4][4] = {0};
    for (unsigned i = 0; i < 2; ++i) {
        endpoints[i] = color[2*i] | ((uint16_t)color[2*i+1] << 8);
        unsigned r = endpoints[i] >> 11, g = (endpoints[i] >> 5) & 63, b = endpoints[i] & 31;
        palette[i][0] = (r << 3) | (r >> 2);
        palette[i][1] = (g << 2) | (g >> 4);
        palette[i][2] = (b << 3) | (b >> 2);
        palette[i][3] = 255;
    }
    if (bc1 && endpoints[0] <= endpoints[1]) {
        for (unsigned c = 0; c < 3; ++c)
            palette[2][c] = (palette[0][c] + palette[1][c]) / 2;
        palette[2][3] = 255; // The fourth color remains transparent black.
    } else {
        for (unsigned c = 0; c < 4; ++c) {
            palette[2][c] = (2*palette[0][c] + palette[1][c]) / 3;
            palette[3][c] = (palette[0][c] + 2*palette[1][c]) / 3;
        }
    }

    uint8_t alpha[8] = {0};
    uint64_t alpha_indices = 0;
    if (format == MTLPixelFormatBC3_RGBA) {
        alpha[0] = block[0];
        alpha[1] = block[1];
        unsigned steps = alpha[0] > alpha[1] ? 7 : 5;
        alpha[7] = 255;
        for (unsigned i = 1; i < steps; ++i)
            alpha[1+i] = ((steps-i)*alpha[0] + i*alpha[1]) / steps;
        for (unsigned i = 0; i < 6; ++i)
            alpha_indices |= (uint64_t)block[2+i] << (8*i);
    }
    for (unsigned i = 0; i < 16; ++i) {
        unsigned index = (color[4+i/4] >> (2*(i%4))) & 3;
        memcpy(rgba[i], palette[index], 4);
        if (format == MTLPixelFormatBC2_RGBA)
            rgba[i][3] = ((block[i/2] >> (4*(i%2))) & 15) * 17;
        else if (format == MTLPixelFormatBC3_RGBA)
            rgba[i][3] = alpha[(alpha_indices >> (3*i)) & 7];
    }
}

static NSData *decode_bc_texture(NSData *blocks, size_t stride, unsigned width, unsigned height, MTLPixelFormat format)
{
    NSMutableData *decoded = [NSMutableData dataWithLength:(size_t)width*height*4];
    const size_t block_size = format == MTLPixelFormatBC1_RGBA ? 8 : 16;
    const uint8_t *src = blocks.bytes;
    uint8_t *dst = decoded.mutableBytes;
    for (unsigned y = 0; y < height; y += 4) {
        for (unsigned x = 0; x < width; x += 4) {
            uint8_t rgba[16][4];
            decode_bc_block(src + (y/4)*stride + (x/4)*block_size, format, rgba);
            for (unsigned row = 0; row < MIN(4u, height-y); ++row)
                memcpy(dst + ((size_t)(y+row)*width + x)*4, &rgba[row*4], MIN(4u, width-x)*4);
        }
    }
    return decoded;
}

id<MTLTexture> vita_metal_texture(id<MTLDevice> device,uc_engine *cpu,const uint32_t w[4],TVTextureCache *cache)
{
    uint32_t layout=w[1]&0xe0000000u, base=vita_texture_format(w)&0xff000000u;
    if (layout!=0 && layout!=0x60000000u && layout!=0x80000000u && layout!=0xa0000000u && layout!=0xc0000000u) return nil;
    unsigned width=layout ? ((w[1]>>12)&4095)+1 : 1u<<((w[1]>>16)&15);
    unsigned height=layout ? (w[1]&4095)+1 : 1u<<(w[1]&15);
    if (width>4096 || height>4096) return nil;
    unsigned bpp=0,block=1;
    MTLPixelFormat format;
    switch (base) {
    case 0x00000000: format=MTLPixelFormatR8Unorm; bpp=1; break;
    case 0x07000000: format=MTLPixelFormatRG8Unorm; bpp=2; break;
    case 0x0c000000: format=MTLPixelFormatRGBA8Unorm; bpp=4; break;
    case 0x85000000: format=MTLPixelFormatBC1_RGBA; bpp=8; block=4; break;
    case 0x86000000: format=MTLPixelFormatBC2_RGBA; bpp=16; block=4; break;
    case 0x87000000: format=MTLPixelFormatBC3_RGBA; bpp=16; block=4; break;
    default: return nil;
    }
    unsigned bw=(width+block-1)/block,bh=(height+block-1)/block;
    unsigned stored_w=bw,stored_h=bh;
    if (layout==0xa0000000u) {
        stored_w=bw==1?1:1u<<(32-__builtin_clz(bw-1));
        stored_h=bh==1?1:1u<<(32-__builtin_clz(bh-1));
    }
    size_t stride=(size_t)stored_w*bpp;
    bool linear=layout==0x60000000u || layout==0xc0000000u;
    if (layout==0x60000000u) stride=(size_t)(((width+7)&~7u)+block-1)/block*bpp;
    if (layout==0xc0000000u) {
        unsigned encoded=((w[0]>>9)&7)|(((w[0]>>17)&0x3ff)<<3)|(((w[0]>>12)&3)<<13);
        stride=(encoded+1)*4u;
        if (stride<(size_t)bw*bpp) return nil;
    }
    if (layout==0x80000000u) { stride=(size_t)((bw+31)&~31u)*bpp; stored_h=(bh+31)&~31u; }
    size_t size=linear?(bh-1)*stride+(size_t)bw*bpp:stride*stored_h;
    uint32_t address=w[2]&~3u;
    if (!size || size>64*1024*1024 || !vita_guest_access(cpu,address,size,UC_PROT_READ)) return nil;
    // A descriptor can point at memory the guest rewrites between successive draws.
    // Keep the uploaded bytes for comparison, including guest padding and block layout.
    BOOL cacheable = cache && size <= 16 * 1024 * 1024;
    NSMutableData *input = cacheable ? cache.scratch : [NSMutableData dataWithLength:size];
    if (input.length < size) input.length = size;
    if (uc_mem_read(cpu,address,input.mutableBytes,size)!=UC_ERR_OK) return nil;
    NSData *key = nil;
    if (cacheable) {
        key = [NSData dataWithBytes:w length:4 * sizeof(*w)];
        TVTextureEntry *entry = [cache.textures objectForKey:key];
        if (entry && entry.guestBytes.length == size && memcmp(entry.guestBytes.bytes, input.bytes, size) == 0)
            return entry.texture;
    }
    NSData *pixels=input;
    if (!linear) {
        NSMutableData *ordered=[NSMutableData dataWithLength:(size_t)bw*bh*bpp];
        const uint8_t *source = input.bytes;
        uint8_t *destination = ordered.mutableBytes;
        for (unsigned y=0;y<bh;++y)
            for (unsigned x=0;x<bw;++x) {
                size_t at=texel(x,y,stored_w,stored_h,layout);
                if (at>=size/bpp) return nil;
                memcpy(destination+((size_t)y*bw+x)*bpp,source+at*bpp,bpp);
            }
        pixels=ordered; stride=(size_t)bw*bpp;
    }
    if (block == 4 && !device.supportsBCTextureCompression) {
        pixels = decode_bc_texture(pixels, stride, width, height, format);
        stride = (size_t)width * 4;
        format = MTLPixelFormatRGBA8Unorm;
    }
    MTLTextureDescriptor *desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.usage=MTLTextureUsageShaderRead; desc.storageMode=MTLStorageModeShared;
    unsigned swizzle=(w[3]>>28)&7;
    static const MTLTextureSwizzle r=MTLTextureSwizzleRed,g=MTLTextureSwizzleGreen,b=MTLTextureSwizzleBlue,a=MTLTextureSwizzleAlpha;
    static const MTLTextureSwizzle z=MTLTextureSwizzleZero,o=MTLTextureSwizzleOne;
    if (base==0 || base==0x07000000) {
        const MTLTextureSwizzleChannels one[]={ {r,z,z,o},{r,z,z,z},{r,o,o,o},{r,r,r,r},{r,r,r,z},{r,r,r,o},{z,z,z,r},{o,o,o,r}};
        const MTLTextureSwizzleChannels two[]={ {r,g,z,o},{r,g,z,z},{r,r,r,g},{g,g,g,r},{r,g,r,g},{g,r,z,z}};
        if (base && swizzle>=6) return nil;
        desc.swizzle=base?two[swizzle]:one[swizzle];
    } else {
        const MTLTextureSwizzleChannels four[]={ {r,g,b,a},{b,g,r,a},{a,b,g,r},{g,b,a,r},{r,g,b,o},{b,g,r,o},{a,b,g,o},{g,b,a,o}};
        desc.swizzle=four[swizzle];
    }
    id<MTLTexture> texture=[device newTextureWithDescriptor:desc];
    if (!texture) return nil;
    [texture replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:stride];
    if (cacheable) {
        TVTextureEntry *entry = [TVTextureEntry new];
        entry.guestBytes = [NSData dataWithBytes:input.bytes length:size];
        entry.texture = texture;
        [cache.textures setObject:entry forKey:key cost:size + texture.allocatedSize];
    }
    return texture;
}

id<MTLSamplerState> vita_metal_sampler(id<MTLDevice> device,const uint32_t w[4],TVTextureCache *cache)
{
    static const MTLSamplerAddressMode addresses[]={MTLSamplerAddressModeRepeat,MTLSamplerAddressModeMirrorRepeat,
        MTLSamplerAddressModeClampToEdge,MTLSamplerAddressModeMirrorClampToEdge,MTLSamplerAddressModeRepeat,
        MTLSamplerAddressModeClampToZero,MTLSamplerAddressModeClampToEdge,MTLSamplerAddressModeClampToZero};
    NSData *key = nil;
    if (cache) {
        const uint32_t flags[] = {w[0] & 0x3df8u, w[1] & 0xe0000000u, w[3] >> 31};
        key = [NSData dataWithBytes:flags length:sizeof(flags)];
        id<MTLSamplerState> cached = [cache.samplers objectForKey:key];
        if (cached) return cached;
    }
    MTLSamplerDescriptor *s=[MTLSamplerDescriptor new];
    s.normalizedCoordinates=(w[3]>>31)!=0;
    s.sAddressMode=addresses[(w[0]>>6)&7]; s.tAddressMode=addresses[(w[0]>>3)&7];
    if (!s.normalizedCoordinates) s.sAddressMode=s.tAddressMode=MTLSamplerAddressModeClampToEdge;
    unsigned min=(w[0]>>10)&3,mag=(w[0]>>12)&3;
    if ((w[1]&0xe0000000u)==0xc0000000u) min=mag=1;
    s.minFilter=(min==1||min==2)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
    s.magFilter=(mag==1||mag==2)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:s];
    if (cache && sampler) [cache.samplers setObject:sampler forKey:key];
    return sampler;
}
