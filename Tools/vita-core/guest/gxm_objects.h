// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>

enum { vita_patcher_magic = 0x47585048, vita_reg_magic = 0x47585049, vita_program_magic = 0x47585050 };
struct vita_patch_params {
    uint32_t user, host_alloc, host_free, buffer_alloc, buffer_free, buffer, buffer_size;
    uint32_t vertex_alloc, vertex_free, vertex, vertex_size, vertex_offset;
    uint32_t fragment_alloc, fragment_free, fragment, fragment_size, fragment_offset;
};
struct vita_patch_heap {
    uint32_t magic, host_bytes, registrations;
    struct vita_patch_params params;
};
struct vita_registered_shader { uint32_t magic, owner, gxp, programs; };
struct vita_vertex_attr { uint16_t stream, offset; uint8_t format, components; uint16_t reg; };
struct vita_vertex_stream { uint16_t stride, source; };
struct vita_patched_shader {
    uint32_t magic, owner, registration, gxp, references, fragment;
    uint32_t attribute_count, stream_count, blend, output_format, multisample, linked_vertex;
    struct vita_vertex_attr attributes[16];
    struct vita_vertex_stream streams[16];
};
