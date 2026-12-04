// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_gxm.h"
#include "guest_memory.h"
#include "guest_threads.h"
#include "metal/scene.h"
#include "guest/gxm_objects.h"
#include <math.h>
#include <stdio.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

static const uint32_t uninitialized = 0x805b0000, already_initialized = 0x805b0001;
static const uint32_t out_of_memory = 0x805b0002, invalid_value = 0x805b0003;
static const uint32_t invalid_pointer = 0x805b0004, unsupported = 0x805b0009;

uint32_t vita_gxm_initialize(struct vita_gxm *g, uc_engine *cpu, uint32_t params, uint32_t address, size_t available)
{
    struct vita_gxm_init_params p;
    if (g->notifications) return already_initialized;
    if (!params || uc_mem_read(cpu, params, &p, sizeof(p)) != UC_ERR_OK) return invalid_pointer;
    if ((p.flags != 0 && p.flags != 0x10000 && p.flags != 0x20000) || (p.parameter_size & 0x3ffff) ||
        (uint64_t)p.queue_depth * p.callback_size > 512 ||
        (p.callback && (!p.queue_depth || p.queue_depth > 16 || !p.callback_size))) return invalid_value;
    if (p.callback && !vita_guest_access(cpu, p.callback & ~1u, 2, UC_PROT_EXEC)) return invalid_pointer;
    if (available < vita_gxm_internal_bytes || (uint64_t)address + vita_gxm_internal_bytes > 0xf0000000 ||
        uc_mem_map(cpu, address, vita_gxm_internal_bytes, UC_PROT_READ | UC_PROT_WRITE) != UC_ERR_OK) return out_of_memory;
    g->params = p;
    g->notifications = address;
    return 0;
}

uint32_t vita_gxm_terminate(struct vita_gxm *g, uc_engine *cpu)
{
    if (!g->notifications) return uninitialized;
    if (g->count) return 0x805b000c;
    vita_gxm_close(g);
    if (uc_mem_unmap(cpu, g->notifications, vita_gxm_internal_bytes) != UC_ERR_OK) return invalid_pointer;
    *g = (struct vita_gxm){0};
    return 0;
}

uint32_t vita_gxm_map(struct vita_gxm *g, uc_engine *cpu, uint32_t address, uint32_t size,
                      uint32_t argument, enum vita_gxm_memory kind)
{
    if (!g->notifications) return uninitialized;
    if (!address || (kind != vita_gxm_data && !argument)) return invalid_pointer;
    uint32_t permissions = kind == vita_gxm_data ? argument : UC_PROT_READ;
    if (!permissions || (permissions & ~3u) || !size) return invalid_value;
    if (!vita_guest_access(cpu, address, size, permissions)) return invalid_pointer;
    struct vita_gxm_region *slot = NULL;
    for (unsigned i = 0; i < vita_gxm_max_maps; ++i) {
        struct vita_gxm_region *m = &g->maps[i];
        if (m->address == address && m->kind == kind) { slot = m; break; }
        if (!m->size && !slot) slot = m;
    }
    if (!slot) return out_of_memory;
    if (kind != vita_gxm_data && (!vita_guest_access(cpu, argument, 4, UC_PROT_WRITE) ||
        uc_mem_write(cpu, argument, &address, sizeof(address)) != UC_ERR_OK)) return invalid_pointer;
    *slot = (struct vita_gxm_region){address, size, permissions, kind};
    return 0;
}

uint32_t vita_gxm_unmap(struct vita_gxm *g, uint32_t address, enum vita_gxm_memory kind)
{
    if (!g->notifications) return uninitialized;
    for (unsigned i = 0; i < vita_gxm_max_maps; ++i) {
        struct vita_gxm_region *m = &g->maps[i];
        if (address && m->address == address && m->kind == kind) { *m = (struct vita_gxm_region){0}; return 0; }
    }
    return invalid_pointer;
}

static struct vita_gxm_context *find_context(struct vita_gxm *g, uint32_t handle)
{
    for (size_t i = 0; i < sizeof(g->contexts) / sizeof(*g->contexts); ++i)
        if (g->contexts[i].handle == handle) return &g->contexts[i];
    return NULL;
}

uint32_t vita_gxm_create_context(struct vita_gxm *g, uc_engine *cpu, uint32_t params, uint32_t output)
{
    if (!g->notifications) return uninitialized;
    struct vita_gxm_context_params p;
    if (!params || uc_mem_read(cpu, params, &p, sizeof(p)) != UC_ERR_OK ||
        !vita_guest_access(cpu, output, 4, UC_PROT_WRITE)) return invalid_pointer;
    if (p.host.size < 2048 || p.host.address > UINT32_MAX - 7) return invalid_value;
    const struct vita_gxm_ring regions[] = {p.host, p.vdm, p.vertex, p.fragment, p.fragment_usse};
    for (size_t i = 0; i < sizeof(regions) / sizeof(*regions); ++i) {
        if (regions[i].size && !vita_guest_access(cpu, regions[i].address, regions[i].size, UC_PROT_READ | UC_PROT_WRITE))
            return invalid_pointer;
    }
    uint32_t handle = (p.host.address + 7) & ~7u;
    if (find_context(g, handle)) return invalid_value;
    struct vita_gxm_context *slot = find_context(g, 0);
    if (!slot) return out_of_memory;
    if (uc_mem_write(cpu, output, &handle, 4) != UC_ERR_OK) return invalid_pointer;
    *slot = (struct vita_gxm_context){.handle = handle, .rings = p, .depth_func = 0x01c00000, .stencil = {0x0e000000,0,0,0,255,255}};
    return 0;
}

uint32_t vita_gxm_context_type(struct vita_gxm *g, uc_engine *cpu, uint32_t handle, uint32_t output)
{
    if (!g->notifications) return uninitialized;
    const uint32_t immediate = 0;
    if (!handle || !find_context(g, handle) || !vita_guest_access(cpu, output, 4, UC_PROT_WRITE) ||
        uc_mem_write(cpu, output, &immediate, 4) != UC_ERR_OK) return invalid_pointer;
    return 0;
}

uint32_t vita_gxm_destroy_context(struct vita_gxm *g, uint32_t handle)
{
    if (!g->notifications) return uninitialized;
    struct vita_gxm_context *ctx = find_context(g, handle);
    if (!handle || !ctx) return invalid_pointer;
    if (ctx->in_scene) return 0x805b0007;
    vita_metal_close(ctx->metal);
    *ctx = (struct vita_gxm_context){0};
    return 0;
}

static uint32_t store_word(uc_engine *cpu, uint32_t output, uint32_t value)
{
    if (!vita_guest_access(cpu, output, 4, UC_PROT_WRITE) ||
        uc_mem_write(cpu, output, &value, 4) != UC_ERR_OK) return invalid_pointer;
    return 0;
}

static struct vita_gxm_sync *find_sync(struct vita_gxm *g, uint32_t handle)
{
    for (size_t i=0; i<sizeof(g->syncs)/sizeof(*g->syncs); ++i)
        if (g->syncs[i].handle == handle) return &g->syncs[i];
    return NULL;
}

uint32_t vita_gxm_sync_create(struct vita_gxm *g, uc_engine *cpu, uint32_t output)
{
    if (!g->notifications) return uninitialized;
    struct vita_gxm_sync *s=find_sync(g,0);
    if (!s) return out_of_memory;
    uint32_t handle=g->notifications+vita_gxm_notification_bytes+16u*(uint32_t)(s-g->syncs);
    uint32_t err=store_word(cpu,output,handle);
    if (!err) *s=(struct vita_gxm_sync){.handle=handle};
    return err;
}

uint32_t vita_gxm_sync_destroy(struct vita_gxm *g, uint32_t handle)
{
    if (!g->notifications) return uninitialized;
    struct vita_gxm_sync *s=find_sync(g,handle);
    if (!handle || !s) return invalid_pointer;
    if (s->pending) return invalid_value;
    *s=(struct vita_gxm_sync){0};
    return 0;
}

uint32_t vita_gxm_target_service(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, uint32_t arg, uint32_t output)
{
    if (!g->notifications) return uninitialized;
    if (nid==0x207af96b || nid==0xb291c959) {
        struct vita_gxm_target_params p;
        if (!arg || uc_mem_read(cpu,arg,&p,sizeof(p))!=UC_ERR_OK) return invalid_pointer;
        if ((p.flags & 0xffff00ec) || !p.width || !p.height || p.width>4096 || p.height>4096 ||
            !p.scenes || p.multisample>2) return invalid_value;
        // The driver's independently allocated bookkeeping uses a 64 KiB block.
        if (nid==0xb291c959) return store_word(cpu,output,vita_gxm_driver_bytes);
        for (size_t i=0;i<sizeof(g->targets)/sizeof(*g->targets);++i) {
            if (g->targets[i].handle) continue;
            uint32_t handle=g->notifications+vita_gxm_notification_bytes+0x1000u+32u*(uint32_t)i;
            uint32_t err=store_word(cpu,output,handle);
            if (!err) g->targets[i]=(struct vita_gxm_target){handle,p};
            return err;
        }
        return out_of_memory;
    }
    for (size_t i=0;i<sizeof(g->targets)/sizeof(*g->targets);++i) {
        struct vita_gxm_target *target=&g->targets[i];
        if (!arg || target->handle!=arg) continue;
        if (nid==0x0b94c50a) { *target=(struct vita_gxm_target){0}; return 0; }
        return store_word(cpu,output,target->params.driver_memblock);
    }
    return invalid_pointer;
}

struct surface { uint32_t base, x, y; int32_t stride; uint32_t bytes; };

static unsigned pixel_bytes(uint32_t format)
{
    switch (format) {
    case 0: return 1;
    case 0x10000: case 0x20000: case 0x30000: case 0x40000: return 2;
    case 0x50000: return 3;
    case 0x60000: return 4;
    default: return 0;
    }
}

static int gpu_access(const struct vita_gxm *g, uint32_t address, uint64_t size, unsigned permissions)
{
    uint64_t end = (uint64_t)address + size, at = address;
    while (at < end) {
        uint64_t covered = at;
        for (unsigned i = 0; i < vita_gxm_max_maps; ++i) {
            const struct vita_gxm_region *m = &g->maps[i];
            uint64_t past = (uint64_t)m->address + m->size;
            if (m->kind == vita_gxm_data && (m->permissions & permissions) == permissions &&
                m->address <= at && past > covered) covered = past;
        }
        if (covered == at) return 0;
        at = covered;
    }
    return address && end <= (UINT64_C(1) << 32);
}

static uint32_t rectangle(const struct vita_gxm *g, uc_engine *cpu, const struct surface *s,
                          uint32_t width, uint32_t height, unsigned permission, uint32_t *first)
{
    if (!s->bytes) return unsupported;
    if (!s->base) return invalid_pointer;
    if (!width || !height || width > 4096 || height > 4096 || s->x > 4095 || s->y > 4095) return invalid_value;
    uint64_t stride = s->stride < 0 ? -(int64_t)s->stride : s->stride;
    if (((uint64_t)s->x + width) * s->bytes > stride) return invalid_value;
    int64_t row = (int64_t)s->base + (int64_t)s->x * s->bytes + (int64_t)s->y * s->stride;
    int64_t last = row + (int64_t)(height - 1) * s->stride;
    int64_t low = row < last ? row : last, high = row < last ? last : row;
    uint64_t length = (uint64_t)(high-low) + (uint64_t)width * s->bytes;
    if (low <= 0 || high > UINT32_MAX || !gpu_access(g, (uint32_t)low, length, permission) ||
        !vita_guest_access(cpu, (uint32_t)low, length, permission)) return invalid_pointer;
    *first = (uint32_t)row;
    return 0;
}

static uint32_t notification(uc_engine *cpu, uint32_t pointer, uint32_t words[2])
{
    if (!pointer) return 0;
    if (uc_mem_read(cpu, pointer, words, 8) != UC_ERR_OK || !vita_guest_access(cpu, words[0], 4, UC_PROT_WRITE))
        return invalid_pointer;
    return 0;
}

uint32_t vita_gxm_transfer(struct vita_gxm *g, uc_engine *cpu, uint32_t nid,
                           const uint32_t registers[4], uint32_t sp)
{
    if (!g->notifications) return uninitialized;
    if (nid == 0x45229c39) return 0; // All supported transfer commands finish synchronously.
    const int fill = nid == 0x69ddff5e;
    uint32_t a[20] = {0};
    memcpy(a, registers, 4 * sizeof(*a));
    if (uc_mem_read(cpu, sp, a+4, (fill ? 7 : 16)*sizeof(*a)) != UC_ERR_OK) return invalid_pointer;
    uint32_t width = fill ? a[5] : a[0], height = fill ? a[6] : a[1];
    struct surface dst = fill ? (struct surface){a[2],a[3],a[4],(int32_t)a[7],pixel_bytes(a[1])} :
                                (struct surface){a[13],a[14],a[15],(int32_t)a[16],pixel_bytes(a[11])};
    struct surface src = {a[7],a[8],a[9],(int32_t)a[10],pixel_bytes(a[5])};
    uint32_t sync=a[fill ? 8 : 17];
    if (sync && !find_sync(g,sync)) return invalid_pointer;
    if ((a[fill ? 9 : 18] & ~3u) || (sync && find_sync(g,sync)->pending)) return unsupported;
    if (!fill && (a[5] != a[11] || a[6] || a[12] || a[4])) return unsupported;
    uint32_t to, from = 0, note[2] = {0};
    uint32_t error = rectangle(g, cpu, &dst, width, height, UC_PROT_WRITE, &to);
    if (!error && !fill) error = rectangle(g, cpu, &src, width, height, UC_PROT_READ, &from);
    if (!error) error = notification(cpu, a[fill ? 10 : 19], note);
    if (error) return error;
    size_t row_size = (size_t)width * dst.bytes;
    // Read the entire source rectangle first. Overlapping copies must also preserve source rows.
    uint8_t *pixels = malloc(row_size * (fill ? 1 : height));
    if (!pixels) return out_of_memory;
    if (fill) {
        for (uint32_t x = 0; x < width; ++x) memcpy(pixels+(size_t)x*dst.bytes, &a[0], dst.bytes);
    } else {
        for (uint32_t y = 0; y < height; ++y)
            if (uc_mem_read(cpu, (uint32_t)(from+(int64_t)y*src.stride), pixels+y*row_size, row_size) != UC_ERR_OK) { error = invalid_pointer; break; }
    }
    if (!error) {
        for (uint32_t y = 0; y < height; ++y)
            if (uc_mem_write(cpu, (uint32_t)(to+(int64_t)y*dst.stride), pixels+(fill ? 0 : y*row_size), row_size) != UC_ERR_OK) { error = invalid_pointer; break; }
    }
    free(pixels);
    if (!error && note[0] && uc_mem_write(cpu, note[0], &note[1], 4) != UC_ERR_OK) return invalid_pointer;
    return error;
}

static void default_viewport(struct vita_gxm_context *ctx, uint32_t xmax, uint32_t ymax)
{
    float half_x = 0.5f * ((float)xmax + 1), half_y = 0.5f * ((float)ymax + 1);
    float viewport[] = {half_x, half_x, half_y, -half_y, 0.5f, 0.5f};
    memcpy(ctx->viewport, viewport, sizeof(viewport));
    ctx->viewport_set = 1;
    ctx->clip_mode = 0x80000000u;
    ctx->clip[0] = ctx->clip[1] = 0;
    ctx->clip[2] = xmax;
    ctx->clip[3] = ymax;
}

uint32_t vita_gxm_state(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, const uint32_t a[4], uint32_t sp)
{
    if (!g->notifications) return uninitialized;
    struct vita_gxm_context *ctx = a[0] ? find_context(g,a[0]) : NULL;
    if (!ctx) return invalid_pointer;
    const uint32_t value = a[1];
    switch (nid) {
    case 0x60cf708e: default_viewport(ctx, a[1], a[2]); return 0;
    case 0x3eb3380b: { // The Vita hard-float ABI passes the six viewport arguments in S0-S5.
        float values[6];
        for (unsigned i=0;i<6;++i)
            if (uc_reg_read(cpu, UC_ARM_REG_S0+i, &values[i]) != UC_ERR_OK || !isfinite(values[i])) return invalid_value;
        memcpy(ctx->viewport,values,sizeof(values)); ctx->viewport_set=1; return 0;
    }
    case 0x814f61eb: ctx->viewport_disabled = value != 0; return 0;
    case 0xe1ca72ae: if (value>2) return invalid_value; ctx->cull=value; return 0;
    case 0x14bd831f: if (value & ~0x01c00000u) return invalid_value; ctx->depth_func=value; return 0;
    case 0xf32cbf34: if (value & ~0x00100000u) return invalid_value; ctx->depth_write=value; return 0;
    case 0xfd93209d: if (value>0x30000 || (value&0x7fff)) return invalid_value; ctx->polygon=value; return 0;
    case 0x8fa6fe44: ctx->stencil_ref = value & 255; return 0;
    case 0xb8645a9a: {
        uint32_t state[6]={value,a[2],a[3]};
        if (uc_mem_read(cpu,sp,state+3,12)!=UC_ERR_OK) return invalid_pointer;
        if ((value & ~0x0e000000u) || state[1]>7 || state[2]>7 || state[3]>7) return invalid_value;
        memcpy(ctx->stencil,state,sizeof(state)); return 0;
    }
    case 0x70c86868: {
        uint32_t rect[4]={a[2],a[3]};
        if (uc_mem_read(cpu,sp,rect+2,8)!=UC_ERR_OK) return invalid_pointer;
        if ((value & ~0xc0000000u) || rect[0]>rect[2] || rect[1]>rect[3]) return invalid_value;
        memcpy(ctx->clip,rect,sizeof(rect)); ctx->clip_mode=value; return 0;
    }
    case 0x31ff8abd: case 0xad2f48d9: {
        unsigned stage = nid == 0xad2f48d9;
        struct vita_patched_shader program;
        if (!value || uc_mem_read(cpu,value,&program,sizeof(program))!=UC_ERR_OK || program.magic!=vita_program_magic ||
            program.fragment!=stage || !program.references) return invalid_pointer;
        ctx->stages[stage].program=value; return 0;
    }
    case 0x895df2e9:
        if (value>=16) return invalid_value;
        ctx->streams[value]=a[2]; return 0;
    case 0xc697cae5: case 0xa824eb24:
        ctx->stages[nid==0xa824eb24].uniforms[0]=value; return 0;
    case 0xc68015e4: case 0xea0fc310:
        if (value>=14) return invalid_value;
        ctx->stages[nid==0xea0fc310].uniforms[value+1]=a[2]; return 0;
    case 0x29c34df5: case 0x9eb4380f: {
        if (value>=16) return invalid_value;
        uint32_t texture[4];
        if (!a[2] || uc_mem_read(cpu,a[2],texture,sizeof(texture))!=UC_ERR_OK) return invalid_pointer;
        memcpy(ctx->stages[nid==0x29c34df5].textures[value],texture,sizeof(texture)); return 0;
    }
    case 0x97118913: case 0x7b1fabb6: {
        unsigned frag=nid==0x7b1fabb6;
        struct vita_patched_shader program;
        uint32_t words;
        if (uc_mem_read(cpu,ctx->stages[frag].program,&program,sizeof(program))!=UC_ERR_OK ||
            uc_mem_read(cpu,(uint64_t)program.gxp+100,&words,4)!=UC_ERR_OK) return invalid_pointer;
        const struct vita_gxm_ring *ring=frag?&ctx->rings.fragment:&ctx->rings.vertex;
        uint32_t *head=frag?&ctx->fragment_offset:&ctx->vertex_offset;
        if (words>16384 || *head>ring->size || words*4>ring->size-*head) return out_of_memory;
        uint32_t address=ring->address+*head;
        uint32_t err=store_word(cpu,value,address);
        if (err) return err;
        ctx->stages[frag].uniforms[0]=address;
        *head+=((words*4+15)&~15u);
        return 0;
    }
    default: return unsupported;
    }
}

void vita_gxm_close(struct vita_gxm *g)
{
    for (size_t i=0;i<sizeof(g->contexts)/sizeof(*g->contexts);++i) {
        vita_metal_close(g->contexts[i].metal);
        g->contexts[i].metal=NULL;
    }
}

uint32_t vita_gxm_scene(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, const uint32_t a[4], uint32_t sp)
{
    if (!g->notifications) return uninitialized;
    if (nid==0x3d25fce9) {
        struct vita_gxm_color surface;
        return a[0] && uc_mem_read(cpu,a[0],&surface,sizeof(surface))==UC_ERR_OK &&
               a[1] && find_sync(g,a[1]) ? 0 : invalid_pointer;
    }
    struct vita_gxm_context *ctx=a[0]?find_context(g,a[0]):NULL;
    if (!ctx) return invalid_pointer;
    if (nid==0x0733d8ae) return ctx->in_scene ? 0x805b0007 : 0;
    if (nid==0x8734ff4e) {
        if (ctx->in_scene) return 0x805b0007;
        if (a[1]&~15u) return invalid_value;
        const struct vita_gxm_target *target=NULL;
        for (size_t i=0;i<sizeof(g->targets)/sizeof(*g->targets);++i)
            if (a[2] && g->targets[i].handle==a[2]) { target=&g->targets[i]; break; }
        if (!target) return invalid_pointer;
        uint32_t extra[4],region[]={target->params.width-1u,target->params.height-1u};
        if (uc_mem_read(cpu,sp,extra,sizeof(extra))!=UC_ERR_OK ||
            (a[3] && uc_mem_read(cpu,a[3],region,sizeof(region))!=UC_ERR_OK)) return invalid_pointer;
        if (region[0]>=target->params.width || region[1]>=target->params.height) return invalid_value;
        for (unsigned i=0;i<2;++i) if (extra[i] && !find_sync(g,extra[i])) return invalid_pointer;
        struct vita_gxm_color color;
        struct vita_gxm_depth depth={0};
        if (!extra[2] || uc_mem_read(cpu,extra[2],&color,sizeof(color))!=UC_ERR_OK ||
            (extra[3] && uc_mem_read(cpu,extra[3],&depth,sizeof(depth))!=UC_ERR_OK)) return invalid_pointer;
        ctx->color=color; ctx->depth=depth; ctx->samples=1u << target->params.multisample;
        memcpy(ctx->region,region,sizeof(region));
        default_viewport(ctx, region[0], region[1]);
        if (!vita_metal_begin(ctx,cpu,g->renderer_error,sizeof(g->renderer_error))) return unsupported;
        ctx->vertex_sync=extra[0]; ctx->fragment_sync=extra[1];
        for (unsigned i=0;i<2;++i) if (extra[i]) find_sync(g,extra[i])->pending++;
        ctx->vertex_offset=ctx->fragment_offset=0;
        ctx->in_scene=1; return 0;
    }
    if (!ctx->in_scene) return 0x805b0006;
    if (nid==0xbc059afc) {
        uint32_t count;
        if (uc_mem_read(cpu,sp,&count,4)!=UC_ERR_OK) return invalid_pointer;
        return vita_metal_draw(ctx,cpu,a[1],a[2],a[3],count,g->renderer_error,sizeof(g->renderer_error)) ? 0 : unsupported;
    }
    uint32_t notes[2][2]={{0}};
    for (unsigned i=0;i<2;++i) if (notification(cpu,a[1+i],notes[i])) return invalid_pointer;
    int stored=vita_metal_end(ctx,cpu,g->renderer_error,sizeof(g->renderer_error));
    if (ctx->vertex_sync) find_sync(g,ctx->vertex_sync)->pending--;
    if (ctx->fragment_sync) find_sync(g,ctx->fragment_sync)->pending--;
    ctx->in_scene=0;
    if (!stored) return unsupported;
    for (unsigned i=0;i<2;++i)
        if (notes[i][0] && uc_mem_write(cpu,notes[i][0],&notes[i][1],4)!=UC_ERR_OK) return invalid_pointer;
    return 0;
}

uint32_t vita_gxm_queue_add(struct vita_gxm *g, struct vita_threads *threads,uint32_t old_sync,uint32_t new_sync,uint32_t data)
{
    if (!g->notifications || !g->params.callback) return uninitialized;
    struct vita_gxm_sync *old=old_sync?find_sync(g,old_sync):NULL,*next=new_sync?find_sync(g,new_sync):NULL;
    if (!old || !next || !data) return invalid_pointer;
    if (g->count>=g->params.queue_depth) return 0x805b000c;
    uint32_t tail=(g->head+g->count)%16;
    uint32_t copy=g->notifications+vita_gxm_notification_bytes+0x2000+tail*512;
    uint8_t bytes[512];
    if (g->params.callback_size>sizeof(bytes) || uc_mem_read(threads->cpu,data,bytes,g->params.callback_size)!=UC_ERR_OK ||
        uc_mem_write(threads->cpu,copy,bytes,g->params.callback_size)!=UC_ERR_OK) return invalid_pointer;
    if (!g->worker) {
        g->worker=vita_thread_create(threads,g->params.callback,64*1024);
        if ((int32_t)g->worker<0) { g->worker=0; return out_of_memory; }
    }
    if (!g->count && vita_thread_start_callback(threads,g->worker,g->params.callback_size,copy)) return out_of_memory;
    g->queue[tail].old_sync=old_sync; g->queue[tail].new_sync=new_sync; g->queue[tail].data=copy;
    ++g->count; ++old->pending; ++next->pending;
    return 0;
}

void vita_gxm_queue_done(struct vita_gxm *g,struct vita_threads *threads,uint32_t thread_id)
{
    if (thread_id!=g->worker || !g->count) return;
    find_sync(g,g->queue[g->head].old_sync)->pending--;
    find_sync(g,g->queue[g->head].new_sync)->pending--;
    g->head=(g->head+1)%16;
    if (--g->count && vita_thread_start_callback(threads,g->worker,g->params.callback_size,g->queue[g->head].data)) {
        snprintf(g->renderer_error,sizeof(g->renderer_error),"Could not resume the Vita display queue callback.");
    }
}
