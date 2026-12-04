// SPDX-License-Identifier: GPL-3.0-or-later
// These routines execute under the guest interpreter so ARM/Thumb allocator callbacks
// run on the calling thread with its own TLS, stack and normal Vita imports.
#include "gxm_objects.h"
#include <stddef.h>
void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);

static const uint32_t invalid_pointer = 0x805b0004, invalid_value = 0x805b0003;
static const uint32_t no_memory = 0x805b0002, in_use = 0x805b000c;
typedef void *(*allocate_fn)(void *, uint32_t);
typedef void (*release_fn)(void *, void *);

static void *allocate(const struct vita_patch_params *p, uint32_t size)
{
    if (!p->host_alloc) return NULL;
    void *mem = ((allocate_fn)p->host_alloc)((void *)p->user, size);
    if (mem) memset(mem, 0, size);
    return mem;
}
static void release(const struct vita_patch_params *p, void *address)
{
    if (p->host_free) ((release_fn)p->host_free)((void *)p->user, address);
}

uint32_t patcher_create(const struct vita_patch_params *p, struct vita_patch_heap **out)
{
    if (!p || !out) return invalid_pointer;
    struct vita_patch_heap *h = allocate(p, sizeof(*h));
    *out = h;
    if (!h) return no_memory;
    h->magic = vita_patcher_magic;
    h->host_bytes = sizeof(*h);
    memcpy(&h->params, p, sizeof(*p));
    return 0;
}
uint32_t patcher_destroy(struct vita_patch_heap *h)
{
    if (!h || h->magic != vita_patcher_magic) return invalid_pointer;
    if (h->registrations) return in_use;
    h->magic = 0;
    release(&h->params, h);
    return 0;
}
uint32_t patcher_register(struct vita_patch_heap *h, const uint32_t *gxp, struct vita_registered_shader **out)
{
    if (!h || h->magic != vita_patcher_magic || !gxp || !out) return invalid_pointer;
    if (gxp[0] != 0x00505847 || gxp[2] < 156) return invalid_value;
    struct vita_registered_shader *r = allocate(&h->params, sizeof(*r));
    *out = r;
    if (!r) return no_memory;
    r->magic = vita_reg_magic;
    r->owner = (uint32_t)h;
    r->gxp = (uint32_t)gxp;
    h->registrations++;
    h->host_bytes += sizeof(*r);
    return 0;
}
uint32_t patcher_unregister(struct vita_patch_heap *h, struct vita_registered_shader *r)
{
    if (!h || h->magic != vita_patcher_magic || !r || r->magic != vita_reg_magic || r->owner != (uint32_t)h) return invalid_pointer;
    if (r->programs) return in_use;
    r->magic = 0;
    h->registrations--;
    h->host_bytes -= sizeof(*r);
    release(&h->params, r);
    return 0;
}
uint32_t patcher_gxp(const struct vita_registered_shader *r) { return r && r->magic == vita_reg_magic ? r->gxp : 0; }
uint32_t patcher_user(const struct vita_patch_heap *h) { return h && h->magic == vita_patcher_magic ? h->params.user : 0; }
void patcher_set_user(struct vita_patch_heap *h, uint32_t data) { if (h && h->magic == vita_patcher_magic) h->params.user = data; }
uint32_t patcher_usage(const struct vita_patch_heap *h) { return h && h->magic == vita_patcher_magic ? h->host_bytes : 0; }

static uint32_t new_program(struct vita_patch_heap *h, struct vita_registered_shader *r, int fragment,
                            struct vita_patched_shader **out)
{
    if (!h || h->magic != vita_patcher_magic || !r || r->magic != vita_reg_magic || r->owner != (uint32_t)h || !out) return invalid_pointer;
    if ((((uint32_t *)r->gxp)[5] & 1) != (uint32_t)fragment) return invalid_value;
    struct vita_patched_shader *s = allocate(&h->params, sizeof(*s));
    *out = s;
    if (!s) return no_memory;
    s->magic = vita_program_magic;
    s->gxp = r->gxp;
    s->owner = (uint32_t)h;
    s->registration = (uint32_t)r;
    s->references = 1;
    s->fragment = fragment;
    ++r->programs;
    h->host_bytes += sizeof(*s);
    return 0;
}
uint32_t patcher_vertex(struct vita_patch_heap *h, struct vita_registered_shader *r, const struct vita_vertex_attr *attributes,
                        uint32_t attribute_count, const struct vita_vertex_stream *streams, uint32_t stream_count,
                        struct vita_patched_shader **out)
{
    if (attribute_count > 16 || stream_count > 16) return invalid_value;
    if ((attribute_count && !attributes) || (stream_count && !streams)) return invalid_pointer;
    for (uint32_t i = 0; i < attribute_count; ++i)
        if (attributes[i].stream >= stream_count || !attributes[i].components || attributes[i].components > 4) return invalid_value;
    uint32_t err = new_program(h, r, 0, out);
    if (err) return err;
    struct vita_patched_shader *s = *out;
    s->attribute_count = attribute_count;
    s->stream_count = stream_count;
    if (attribute_count) memcpy(s->attributes, attributes, attribute_count * sizeof(*attributes));
    if (stream_count) memcpy(s->streams, streams, stream_count * sizeof(*streams));
    return 0;
}
uint32_t patcher_fragment(struct vita_patch_heap *h, struct vita_registered_shader *r, uint32_t format, uint32_t msaa,
                          const uint32_t *blend, uint32_t linked_vertex, struct vita_patched_shader **out)
{
    uint32_t err = new_program(h, r, 1, out);
    if (err) return err;
    (*out)->output_format = format;
    (*out)->multisample = msaa;
    (*out)->blend = blend ? *blend : 15;
    (*out)->linked_vertex = linked_vertex;
    return 0;
}
static int owns_program(const struct vita_patch_heap *h, const struct vita_patched_shader *s)
{
    return h && h->magic == vita_patcher_magic && s && s->magic == vita_program_magic && s->owner == (uint32_t)h;
}
uint32_t patcher_refcount(const struct vita_patch_heap *h, const struct vita_patched_shader *s, uint32_t *out)
{
    if (!owns_program(h,s) || !out) return invalid_pointer;
    *out = s->references;
    return 0;
}
uint32_t patcher_addref(struct vita_patch_heap *h, struct vita_patched_shader *s)
{
    if (!owns_program(h,s)) return invalid_pointer;
    ++s->references;
    return 0;
}
uint32_t patcher_release(struct vita_patch_heap *h, struct vita_patched_shader *s)
{
    if (!owns_program(h,s)) return invalid_pointer;
    if (--s->references == 0) {
        struct vita_registered_shader *r = (struct vita_registered_shader *)s->registration;
        --r->programs;
        h->host_bytes -= sizeof(*s);
        s->magic = 0;
        release(&h->params,s);
    }
    return 0;
}
