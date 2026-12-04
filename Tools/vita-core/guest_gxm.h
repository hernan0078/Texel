// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <unicorn/unicorn.h>
struct vita_threads;

enum { vita_gxm_notification_bytes = 1024 * 1024, vita_gxm_max_maps = 256, vita_gxm_driver_bytes = 0x10000,
       vita_gxm_internal_bytes = vita_gxm_notification_bytes + vita_gxm_driver_bytes };
enum vita_gxm_memory { vita_gxm_data, vita_gxm_vertex_code, vita_gxm_fragment_code };
struct vita_gxm_region { uint32_t address, size, permissions; enum vita_gxm_memory kind; };
struct vita_gxm_init_params { uint32_t flags, queue_depth, callback, callback_size, parameter_size; };
struct vita_gxm_ring { uint32_t address, size; };
struct vita_gxm_context_params {
    struct vita_gxm_ring host, vdm, vertex, fragment, fragment_usse;
    uint32_t fragment_usse_offset;
};
struct vita_gxm_color { uint32_t flags, width, height, pitch, data, format, layout, output_size, background[4]; };
struct vita_gxm_depth { uint32_t control, depth, stencil, clear_depth, background; };
struct vita_gxm_stage { uint32_t program, uniforms[15], textures[16][4]; };
struct vita_gxm_context {
    uint32_t handle;
    struct vita_gxm_context_params rings;
    uint32_t vertex_offset, fragment_offset;
    struct vita_gxm_stage stages[2];
    struct vita_gxm_color color;
    struct vita_gxm_depth depth;
    uint32_t streams[16], vertex_sync, fragment_sync, region[2], samples;
    uint32_t clip_mode, clip[4], cull, depth_func, depth_write, polygon, stencil_ref, stencil[6];
    float viewport[6];
    int viewport_set, viewport_disabled, in_scene;
    void *metal;
};
struct vita_gxm_target_params {
    uint32_t flags;
    uint16_t width, height, scenes, multisample;
    uint32_t sample_locations, driver_memblock;
};
struct vita_gxm_target { uint32_t handle; struct vita_gxm_target_params params; };
struct vita_gxm_sync { uint32_t handle, pending; };
struct vita_gxm {
    struct vita_gxm_init_params params;
    struct vita_gxm_region maps[vita_gxm_max_maps];
    uint32_t notifications;
    struct vita_gxm_context contexts[16];
    struct vita_gxm_target targets[128];
    struct vita_gxm_sync syncs[256];
    struct { uint32_t old_sync, new_sync, data; } queue[16];
    uint32_t head, count, worker;
    char renderer_error[192];
};
uint32_t vita_gxm_initialize(struct vita_gxm *g, uc_engine *cpu, uint32_t params, uint32_t address, size_t available);
uint32_t vita_gxm_terminate(struct vita_gxm *g, uc_engine *cpu);
uint32_t vita_gxm_map(struct vita_gxm *g, uc_engine *cpu, uint32_t address, uint32_t size,
                      uint32_t argument, enum vita_gxm_memory kind);
uint32_t vita_gxm_unmap(struct vita_gxm *g, uint32_t address, enum vita_gxm_memory kind);
uint32_t vita_gxm_transfer(struct vita_gxm *g, uc_engine *cpu, uint32_t nid,
                           const uint32_t registers[4], uint32_t sp);
uint32_t vita_gxm_create_context(struct vita_gxm *g, uc_engine *cpu, uint32_t params, uint32_t output);
uint32_t vita_gxm_context_type(struct vita_gxm *g, uc_engine *cpu, uint32_t handle, uint32_t output);
uint32_t vita_gxm_destroy_context(struct vita_gxm *g, uint32_t handle);
uint32_t vita_gxm_sync_create(struct vita_gxm *g, uc_engine *cpu, uint32_t output);
uint32_t vita_gxm_sync_destroy(struct vita_gxm *g, uint32_t handle);
uint32_t vita_gxm_target_service(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, uint32_t params, uint32_t output);
uint32_t vita_gxm_state(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, const uint32_t args[4], uint32_t sp);

void vita_gxm_close(struct vita_gxm *g);
uint32_t vita_gxm_scene(struct vita_gxm *g, uc_engine *cpu, uint32_t nid, const uint32_t args[4], uint32_t sp);
uint32_t vita_gxm_queue_add(struct vita_gxm *g, struct vita_threads *threads, uint32_t old_sync, uint32_t new_sync, uint32_t data);
void vita_gxm_queue_done(struct vita_gxm *g, struct vita_threads *threads, uint32_t thread_id);
