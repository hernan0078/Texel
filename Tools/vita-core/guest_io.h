// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <dirent.h>
#include <stdint.h>
#include <unicorn/unicorn.h>
#define VITA_FILES 64
struct vita_date { uint16_t year, month, day, hour, minute, second; uint32_t microsecond; };
struct vita_io { int app, system, save, files[VITA_FILES]; DIR *directories[VITA_FILES]; };
void vita_io_init(struct vita_io *io, const char *executable, const char *system);
int vita_io_mount_save(struct vita_io *io, const char *root, const char *title_id);
uint32_t vita_io_read_save_slot(struct vita_io *io, uc_engine *cpu, uint32_t id, uint32_t output);
uint32_t vita_io_save_data(struct vita_io *io, uc_engine *cpu, int remove, uint32_t slot, uint32_t items,
                           uint32_t count, uint32_t required);
void vita_io_close(struct vita_io *io);
int32_t vita_io_open(struct vita_io *io, const char *path, unsigned flags, const char *title_id);
int32_t vita_io_dopen(struct vita_io *io, const char *path, const char *title_id);
int32_t vita_io_dread(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t output);
int32_t vita_io_dclose(struct vita_io *io, unsigned id);
int32_t vita_io_remove_file(struct vita_io *io, const char *path);
int32_t vita_io_stat(struct vita_io *io, uc_engine *cpu, const char *path, const char *title_id, uint32_t address);
int32_t vita_io_fstat(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t address);
int32_t vita_io_read(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size);
int32_t vita_io_pread(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size, int64_t offset);
int32_t vita_io_write(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size);
int32_t vita_io_release(struct vita_io *io, unsigned id);
int64_t vita_io_seek(struct vita_io *io, unsigned id, int64_t offset, unsigned whence);
