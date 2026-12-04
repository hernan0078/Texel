// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../guest_gxm.h"

int vita_metal_begin(struct vita_gxm_context *ctx, uc_engine *cpu, char *error, size_t capacity);
int vita_metal_draw(struct vita_gxm_context *ctx, uc_engine *cpu, uint32_t primitive, uint32_t index_type,
                    uint32_t indices, uint32_t count, char *error, size_t capacity);
int vita_metal_end(struct vita_gxm_context *ctx, uc_engine *cpu, char *error, size_t capacity);
void vita_metal_close(void *renderer);
