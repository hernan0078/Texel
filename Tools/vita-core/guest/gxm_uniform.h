// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>

struct parameter { int32_t name; uint8_t category_type, components_container, semantic, semantic_index; uint32_t array_size, resource; };

// Convert an IEEE binary32 component to the binary16 encoding used by USSE.
static uint16_t uniform_half(float value)
{
    union { float f; uint32_t u; } src={.f=value};
    uint32_t sign=(src.u>>16)&0x8000u, mantissa=src.u&0x7fffffu, exp=(src.u>>23)&255;
    if (exp==255) return (uint16_t)(sign|0x7c00u|(mantissa ? 0x0200u|(mantissa>>13) : 0));
    if (exp>142) return (uint16_t)(sign|0x7c00u);
    if (exp<102) return (uint16_t)sign;
    uint32_t shift=exp<113 ? 126-exp : 13;
    uint32_t significand=exp<113 ? mantissa|0x800000u : mantissa;
    uint32_t rounded=significand>>shift, remain=significand&((1u<<shift)-1);
    uint32_t midpoint=1u<<(shift-1);
    rounded+=(remain>midpoint || (remain==midpoint && (rounded&1)));
    return (uint16_t)(sign+rounded+(exp<113 ? 0 : (exp-112)<<10));
}

static inline uint32_t vita_uniform_store(uint8_t *buffer,const struct parameter *p,uint32_t offset,uint32_t count,const float *source)
{
    if (!buffer || !p || !source) return 0x805b0004;
    unsigned components=p->components_container & 15, type=p->category_type >> 4;
    if ((p->category_type & 15)!=1 || !components || components>4 || !p->array_size ||
        p->array_size>65536 || p->resource>65535 || offset>components*p->array_size ||
        count>components*p->array_size-offset) return 0x805b0003;
    if (type==2 || type>8) return 0x805b0009;
    const unsigned sizes[]={4,2,4,4,4,2,2,1,1};
    unsigned size=sizes[type], multiple=type<2?8:4;
    unsigned stride=components*size;
    if (components==1) stride=4;
    else if (p->array_size>1) stride=(stride+multiple-1)&~(multiple-1);
    unsigned vector=components==1?offset:components==2?offset/2:components==3?offset/3:offset/4;
    unsigned lane=offset-vector*components;
    uint8_t *element=buffer+4*p->resource+vector*stride;
    if (type==0 && stride==components*sizeof(float)) {
        uint8_t *out=element+lane*sizeof(float);
        for (uint32_t i=0;i<count;++i)
            __builtin_memcpy(out+i*sizeof(float),source+i,sizeof(float));
        return 0;
    }
    for (uint32_t i=0;i<count;++i) {
        uint32_t word=0; float f=source[i];
        switch(type) {
        case 0: { union {float f;uint32_t u;} x={.f=f}; word=x.u; break; }
        case 1: word=uniform_half(f); break;
        case 3: word=f!=f||f<=0?0:f>=4294967296.0f?UINT32_MAX:(uint32_t)f; break;
        case 4: word=f!=f?0:f<=-2147483648.0f?(uint32_t)INT32_MIN:f>=2147483648.0f?INT32_MAX:(uint32_t)(int32_t)f; break;
        case 5: word=f!=f||f<=0?0:f>=65535?65535:(uint16_t)f; break;
        case 6: word=f!=f?0:f<=-32768?(uint16_t)INT16_MIN:f>=32767?32767:(uint16_t)(int16_t)f; break;
        case 7: word=f!=f||f<=0?0:f>=255?255:(uint8_t)f; break;
        case 8: word=f!=f?0:f<=-128?(uint8_t)INT8_MIN:f>=127?127:(uint8_t)(int8_t)f; break;
        }
        uint8_t *out=element+lane*size;
        for (unsigned byte=0;byte<size;++byte) out[byte]=(uint8_t)(word>>(byte*8));
        if (++lane==components) { lane=0; element+=stride; }
    }
    return 0;
}
