// SPDX-License-Identifier: GPL-3.0-or-later
#include <stddef.h>
#include <stdint.h>
#include "gxm_uniform.h"
int strncmp(const char *,const char *,size_t);
struct program {
    uint32_t magic, version, size, binary_guid, source_guid, flags, buffers, textures[2], parameter_count, parameters, varyings;
    uint16_t primary_regs, secondary_regs;
    uint32_t temporary_regs;
    uint16_t other_temps, phases;
    uint32_t primary_count, primary_code, secondary_count, secondary_code, secondary_end;
    uint32_t scratch, threads, literal_size, data_size, texture_size, default_uniforms;
};
_Static_assert(sizeof(struct parameter)==16 && offsetof(struct program,default_uniforms)==100,"GXP header layout");
uint32_t program_check(const struct program *p) { return !p ? 0x805b0004u : p->magic==0x00505847 ? 0 : 0x805b0008u; }
uint32_t program_uniform_size(const struct program *p) { return p ? p->default_uniforms*4 : 0; }
uint32_t program_count(const struct program *p) { return p ? p->parameter_count : 0; }
uint32_t program_size(const struct program *p) { return p ? p->size : 0; }
uint32_t program_type(const struct program *p) { return p ? p->flags&1 : 0; }

static const struct parameter *table(const struct program *p)
{
    if (!p || p->magic!=0x00505847 || p->size<sizeof(*p) || !p->parameters) return NULL;
    uint64_t off=offsetof(struct program,parameters)+(uint64_t)p->parameters;
    if (off+(uint64_t)p->parameter_count*sizeof(struct parameter)>p->size) return NULL;
    return (const struct parameter *)((const uint8_t *)p+(uint32_t)off);
}
const struct parameter *program_parameter(const struct program *p,uint32_t index)
{
    const struct parameter *t=table(p);
    return t && index<p->parameter_count ? &t[index] : NULL;
}
const char *param_name(const struct parameter *q) { return q && q->name ? (const char *)q+q->name : NULL; }
const struct parameter *program_find_name(const struct program *p,const char *name)
{
    const struct parameter *t=table(p);
    if (!t || !name) return NULL;
    for (uint32_t i=0;i<p->parameter_count;++i) {
        const char *n=param_name(t+i);
        uintptr_t start=(uintptr_t)n-(uintptr_t)p;
        if (n && start<p->size && !strncmp(n,name,p->size-start)) return &t[i];
    }
    return NULL;
}
const struct parameter *program_find_semantic(const struct program *p,uint32_t semantic,uint32_t index)
{
    const struct parameter *t=table(p);
    if (!t || !semantic) return NULL;
    for (uint32_t i=0;i<p->parameter_count;++i)
        if ((t[i].category_type&15)==0 && t[i].semantic==semantic && (t[i].semantic_index&15)==index) return &t[i];
    return NULL;
}
uint32_t param_index(const struct program *p,const struct parameter *q)
{
    const struct parameter *t=table(p);
    if (!t || (uintptr_t)q<(uintptr_t)t) return UINT32_MAX;
    uint32_t n=((uintptr_t)q-(uintptr_t)t)/sizeof(*t); return n<p->parameter_count ? n : UINT32_MAX;
}
uint32_t param_type(const struct parameter *q) { return q ? q->category_type>>4 : 0; }
uint32_t param_category(const struct parameter *q) { return q ? q->category_type&15 : 0; }
uint32_t param_components(const struct parameter *q) { return q ? q->components_container&15 : 0; }
uint32_t param_container(const struct parameter *q) { return q ? q->components_container>>4 : 0; }
uint32_t param_array(const struct parameter *q) { return q ? q->array_size : 0; }
uint32_t param_resource(const struct parameter *q) { return q ? q->resource : 0; }
uint32_t param_semantic(const struct parameter *q) { return q && !(q->category_type&15) ? q->semantic : 0; }
uint32_t param_semantic_index(const struct parameter *q) { return q ? q->semantic_index&15 : 0; }

uint32_t uniform_data_f(uint8_t *buffer,const struct parameter *p,uint32_t offset,uint32_t count,const float *source)
{
    return vita_uniform_store(buffer, p, offset, count, source);
}
