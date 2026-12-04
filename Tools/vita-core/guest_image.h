// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <unicorn/unicorn.h>

enum { VITA_SEGMENTS = 16, VITA_IMPORTS = 8192, VITA_IMAGE_LIMIT = 128 * 1024 * 1024 };
struct vita_segment {
    uint32_t address, size, page, mapped, protection, filesz;
};
struct vita_import {
    uint32_t address, nid, library_id;
    char library[64];
};
struct vita_export { uint32_t library_id, nid, address; int variable; };
struct vita_var_import { uint32_t library_id, nid, records, length; int bound; };
struct vita_image {
    struct vita_segment segments[VITA_SEGMENTS];
    struct vita_import *imports;
    struct vita_export *exports;
    struct vita_var_import *variables;
    size_t export_count, variable_count;
    uint32_t process_param, preload_disabled;
    size_t count, mapped;
    uint32_t entry, attributes, stop, exidx_top, exidx_end, extab_top, extab_end, tls, tls_file, tls_size;
    char name[28];
};

// The caller owns the fd. Relocatable images use the supplied arena. Fixed images keep their linked addresses.
int vita_load_image(uc_engine *cpu, int fd, uint32_t arena, size_t budget, struct vita_image *out, char *error, size_t capacity);
void vita_unload_image(uc_engine *cpu, struct vita_image *image);
const struct vita_import *vita_find_import(const struct vita_image *image, uint32_t pc);
uint32_t vita_find_export(const struct vita_image *image, const struct vita_import *function);
int vita_bind_variables(uc_engine *cpu, struct vita_image *consumer, const struct vita_image *provider, int *changed);
int vita_open_module(const char *guest, const char *executable, const char *system);
int vita_read_string(uc_engine *cpu, uint32_t address, char *text, size_t capacity);
int vita_start_cpu(uc_engine **cpu, uint32_t return_address);
