// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../guest/gxm_objects.h"
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
struct vita_msl_shader {
    char *source;
    char entry[64];
    int render_info, uniform_data;
    uint32_t inputs, textures, uniform_bytes[15];
    uint8_t attribute_locations[16];
};
int vita_compile_gxp(const void *image, size_t length, const struct vita_patched_shader *program,
                     uint32_t color, int invert_y, const uint32_t texture_formats[16], struct vita_msl_shader *shader,
                     char *error, size_t error_size);
#ifdef __cplusplus
}
#endif
