// SPDX-License-Identifier: GPL-3.0-or-later
#include <stdint.h>
#include <stddef.h>

struct texture { uint32_t word[4]; };
struct color_surface {
    uint32_t flags, width, height, pitch, data, format, layout, output_size;
    struct texture background;
};
struct depth_surface { uint32_t control, depth, stencil, clear_depth, background; };
_Static_assert(sizeof(struct color_surface)==48 && sizeof(struct depth_surface)==20, "Vita surface ABI");
static const uint32_t invalid_pointer=0x805b0004, invalid_value=0x805b0003, invalid_alignment=0x805b0005;
enum { linear=0x60000000, swizzled=0, tiled=0x80000000, swizzled_arbitrary=0xa0000000, linear_strided=0xc0000000 };

static uint32_t init_texture(struct texture *tex, uint32_t data, uint32_t format, unsigned w, unsigned h, unsigned levels, uint32_t layout)
{
    if (!tex) return invalid_pointer;
    if (!w || w>4096 || !h || h>4096 || levels>13) return invalid_value;
    if (data & 3) return invalid_alignment;
    uint32_t dims;
    if (layout==swizzled || layout==0x40000000u) {
        if ((w & (w-1)) || (h & (h-1))) return invalid_value;
        dims=((31u-__builtin_clz(w))<<16) | (31u-__builtin_clz(h));
    } else dims=((w-1)<<12) | (h-1);
    tex->word[0]=(format & 0x80000000u) | (31u<<21) | (((levels-1)&15)<<17) | (2u<<6) | (2u<<3);
    tex->word[1]=layout | (format & 0x1f000000) | dims;
    tex->word[2]=data;
    tex->word[3]=0x80000000u | ((format & 0x7000) << 16);
    return 0;
}
#define TEXTURE_INIT(name, layout) \
uint32_t name(struct texture *t, uint32_t data, uint32_t format, unsigned w, unsigned h, unsigned levels) \
{ return init_texture(t, data, format, w, h, levels, layout); }
TEXTURE_INIT(texture_linear, linear)
TEXTURE_INIT(texture_swizzled, swizzled)
TEXTURE_INIT(texture_tiled, tiled)
TEXTURE_INIT(texture_cube, 0x40000000u)
TEXTURE_INIT(texture_cube_arbitrary, 0xe0000000u)
TEXTURE_INIT(texture_swizzled_arbitrary, swizzled_arbitrary)

uint32_t texture_strided(struct texture *t, uint32_t data, uint32_t format, unsigned w, unsigned h, uint32_t bytes)
{
    if (bytes & 3) return invalid_alignment;
    if (!bytes || bytes>131072) return invalid_value;
    uint32_t result=init_texture(t,data,format,w,h,1,linear_strided);
    if (result) return result;
    uint32_t stride=bytes/4-1;
    t->word[0]=(format & 0x80000000u) | (2u<<6) | (2u<<3) |
        ((stride&7)<<9) | (((stride>>3)&0x3ff)<<17) | ((stride>>13)<<1);
    return 0;
}

uint32_t color_init(struct color_surface *s,uint32_t format,uint32_t layout,uint32_t scale,uint32_t output,
                    uint32_t w,uint32_t h,uint32_t pitch,uint32_t data)
{
    if (!s) return invalid_pointer;
    if (!w || w>4096 || !h || h>4096 || pitch<w || pitch>8192 || scale>1 || output>1 || (data&3)) return invalid_value;
    if (pitch & 1) return invalid_alignment;
    if (layout!=0 && layout!=0x04000000 && layout!=0x08000000) return invalid_value;
    uint32_t texformat, bytes;
    switch (format & ~0x00700000u) {
    case 0x00000000: texformat=0x0c000000; bytes=4; break;
    case 0x10000000: texformat=0x98000000; bytes=3; break;
    case 0x30000000: texformat=0x05000000; bytes=2; break;
    case 0x40000000: texformat=0x04000000; bytes=2; break;
    case 0x50000000: texformat=0x02000000; bytes=2; break;
    case 0xb0800000: texformat=0x07000000; bytes=2; break;
    case 0x00800000: texformat=0x11000000; bytes=4; break;
    default: return 0x805b0009;
    }
    texformat |= (format & 0x00700000)>>8;
    struct color_surface temp={.flags=scale<<1,.width=w,.height=h,.pitch=pitch,.data=data,.format=format,.layout=layout,.output_size=output};
    uint32_t err;
    if (!layout && pitch!=((w+7)&~7u)) err=texture_strided(&temp.background,data,texformat,w,h,pitch*bytes);
    else err=init_texture(&temp.background,data,texformat,w,h,1,layout==0 ? linear : (layout==0x04000000 ? tiled : swizzled));
    if (!err) *s=temp;
    return err;
}
uint32_t color_disabled(struct color_surface *s)
{
    if (!s) return invalid_pointer;
    *s=(struct color_surface){.flags=1};
    return texture_linear(&s->background,0,0x0c003000,1,1,0);
}
uint32_t color_data(const struct color_surface *s) { return s ? s->data : 0; }
uint32_t color_set_data(struct color_surface *s,uint32_t data)
{
    if (!s) return invalid_pointer;
    if (data&3) return invalid_alignment;
    s->data=data; s->background.word[2]=(s->background.word[2]&3)|data; return 0;
}
uint32_t depth_init(struct depth_surface *s,uint32_t format,uint32_t type,uint32_t stride,uint32_t depth,uint32_t stencil)
{
    if (!s) return invalid_pointer;
    if (stride<32 || stride>8192 || (stride&31)) return invalid_value;
    *s=(struct depth_surface){ .control=1 | ((stride/32-1)<<3) | 0x00100000u | (type&0x11000) | (format&0x07eee000),
        .depth=depth,.stencil=stencil,.clear_depth=0x3f800000,.background=0x300};
    return 0;
}
uint32_t depth_disabled(struct depth_surface *s)
{
    if (!s) return invalid_pointer;
    *s=(struct depth_surface){.clear_depth=0x3f800000,.background=0x300}; return 0;
}
void depth_set_depth(struct depth_surface *s,uint32_t bits) { if(s) s->clear_depth=bits; }
void depth_set_stencil(struct depth_surface *s,uint32_t value) { if(s) s->background=(s->background&~255u)|(value&255); }
void depth_set_mask(struct depth_surface *s,uint32_t mask) { if(s) s->background=(s->background&~256u)|((mask!=0)<<8); }

static uint32_t set_sampler(struct texture *t,uint32_t value,unsigned shift,unsigned bits)
{
    if (!t) return invalid_pointer;
    if (value >= (1u<<bits)) return invalid_value;
    uint32_t layout=t->word[1]&0xe0000000u;
    if ((shift==9 || shift==10) && layout==linear_strided) return 0x805b0009;
    if (shift==3 || shift==6) {
        if (layout==0x40000000u || layout==0xe0000000u) {
            if (value!=2) return 0x805b0009;
        } else if (layout!=swizzled && (value==1 || value>=4)) return 0x805b0009;
    }
    uint32_t mask=((1u<<bits)-1u)<<shift;
    t->word[0]=(t->word[0]&~mask)|(value<<shift);
    return 0;
}
uint32_t texture_mag(struct texture *t,uint32_t mode) { return set_sampler(t,mode,12,2); }
uint32_t texture_min(struct texture *t,uint32_t mode) { return set_sampler(t,mode,10,2); }
uint32_t texture_mip(struct texture *t,uint32_t mode) { return set_sampler(t,mode!=0,9,1); }
uint32_t texture_u(struct texture *t,uint32_t mode) { return set_sampler(t,mode,6,3); }
uint32_t texture_v(struct texture *t,uint32_t mode) { return set_sampler(t,mode,3,3); }
uint32_t texture_palette(struct texture *t,uint32_t addr)
{
    if (!t) return invalid_pointer;
    if (addr&63) return invalid_alignment;
    t->word[3]=(t->word[3]&0xfc000000u)|(addr>>6);
    return 0;
}
uint32_t texture_format(const struct texture *t)
{
    if (!t) return invalid_pointer;
    return (t->word[0]&0x80000000u)|(t->word[1]&0x1f000000u)|((t->word[3]>>16)&0x7000u);
}
