// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_io.h"
#include "guest_image.h"
#include "guest_memory.h"
#include <copyfile.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <removefile.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

enum { save_slots = 256, slot_param_size = 844, slot_flag_base = 0x200, slot_data_base = 0x400, slot_stride = 0x400 };
static const uint8_t slot_magic[10] = {'S','D','S','L',0,0,0,0,0,1};

uint32_t vita_io_read_save_slot(struct vita_io *io, uc_engine *cpu, uint32_t id, uint32_t output)
{
    if (id >= save_slots || !vita_guest_access(cpu, output, slot_param_size, UC_PROT_WRITE)) return 0x80100600u;
    if (io->save < 0) return 0x80100604u;
    uint8_t param[slot_param_size], magic[sizeof(slot_magic)], present = 0;
    int sys = openat(io->save, "sce_sys", O_DIRECTORY | O_RDONLY | O_NOFOLLOW);
    int table = sys < 0 ? -1 : openat(sys, "sdslot.dat", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (sys >= 0) close(sys);
    ssize_t size = -1;
    if (table >= 0) {
        int valid = pread(table, magic, sizeof(magic), 0) == sizeof(magic) && !memcmp(magic, slot_magic, sizeof(magic));
        if (valid && pread(table, &present, 1, slot_flag_base + id) == 1 && present)
            size = pread(table, param, sizeof(param), slot_data_base + id * slot_stride);
        close(table);
        if (valid && !present) return 0x80100641u;
    }
    if (size != sizeof(param)) {
        char name[32];
        snprintf(name, sizeof(name), "SlotParam_%u.bin", id);
        int file = openat(io->save, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (file < 0) return 0x80100641u;
        size = pread(file, param, sizeof(param), 0);
        close(file);
    }
    if (size != sizeof(param)) return 0x80100641u;
    memset(param, 0, 4); // The Vita reports an occupied slot with status zero.
    return uc_mem_write(cpu, output, param, sizeof(param)) == UC_ERR_OK ? 0 : 0x80100600u;
}

static const uint32_t invalid = 0x80100600u, no_space = 0x80100643u, denied = 0x80100605u;

struct save_change {
    int parent, stage, backup, installed, directory;
    char name[NAME_MAX + 1], temporary[40];
};
struct save_item { uint32_t path, buffer, size, pad; int64_t offset; int32_t mode; uint8_t reserved[36]; };
struct remove_item { uint32_t path, mode; uint8_t reserved[36]; };
_Static_assert(sizeof(struct save_item) == 64 && sizeof(struct remove_item) == 44, "Vita save item ABI");

static uint32_t storage_error(void)
{
    return errno == ENOSPC || errno == EDQUOT ? no_space : denied;
}

// Keep both the destination and its temporary files relative to an opened directory in this title.
static uint32_t resolve_save(struct save_change *c, int root, const char *path)
{
    c->parent = c->stage = -1;
    if (!strncmp(path, "savedata0:", 10)) path += 10;
    if (strchr(path, ':')) return invalid;
    char relative[1024];
    size_t size = strnlen(path, sizeof(relative));
    if (!size || size == sizeof(relative)) return invalid;
    memcpy(relative, path, size + 1);
    for (char *s = relative; *s; ++s) if (*s == '\\') *s = '/';
    int dir = dup(root);
    if (dir < 0) return storage_error();
    char *part = relative;
    while (*part == '/') ++part;
    for (;;) {
        char *next = strchr(part, '/');
        if (next) *next = 0;
        if (!*part || !strcmp(part, ".") || !strcmp(part, "..") || strlen(part) > NAME_MAX) {
            close(dir); return invalid;
        }
        if (!next) break;
        int child = openat(dir, part, O_DIRECTORY | O_NOFOLLOW | O_RDONLY);
        int error = errno;
        close(dir);
        if (child < 0) { errno = error; return storage_error(); }
        dir = child;
        part = next + 1;
    }
    c->parent = dir;
    memcpy(c->name, part, strlen(part) + 1);
    return 0;
}

static uint32_t open_stage(struct save_change *c)
{
    for (;;) {
        snprintf(c->temporary, sizeof(c->temporary), ".texel-save-%08x%08x", arc4random(), arc4random());
        if (!mkdirat(c->parent, c->temporary, 0700)) break;
        if (errno != EEXIST) { c->temporary[0] = 0; return storage_error(); }
    }
    c->stage = openat(c->parent, c->temporary, O_DIRECTORY | O_NOFOLLOW | O_RDONLY);
    return c->stage < 0 ? storage_error() : 0;
}

static void finish_change(struct save_change *c, int commit)
{
    if (c->parent < 0) return;
    if (!commit) {
        if (c->backup) {
            if (renameat(c->stage, "previous", c->parent, c->name) < 0) {
                // Preserve the previous file if the filesystem cannot complete a rollback.
                close(c->stage); close(c->parent); return;
            }
        } else if (c->installed) unlinkat(c->parent, c->name, c->directory ? AT_REMOVEDIR : 0);
    }
    if (c->stage >= 0) close(c->stage);
    if (c->temporary[0]) removefileat(c->parent, c->temporary, NULL, REMOVEFILE_RECURSIVE);
    close(c->parent);
}

static uint32_t make_directory(struct save_change *c)
{
    c->directory = 1;
    if (!mkdirat(c->parent, c->name, 0700)) { c->installed = 1; return 0; }
    struct stat st;
    if (errno == EEXIST && !fstatat(c->parent, c->name, &st, AT_SYMLINK_NOFOLLOW) && S_ISDIR(st.st_mode)) return 0;
    return storage_error();
}

static uint32_t remove_item(struct save_change *c)
{
    struct stat st;
    if (fstatat(c->parent, c->name, &st, AT_SYMLINK_NOFOLLOW) < 0) return errno == ENOENT ? 0 : storage_error();
    uint32_t error = open_stage(c);
    if (error) return error;
    if (renameat(c->parent, c->name, c->stage, "previous") < 0) return storage_error();
    c->backup = 1;
    return 0;
}

static uint32_t begin_file(struct save_change *c, int preserve, int *out)
{
    uint32_t error = open_stage(c);
    if (error) return error;
    *out = openat(c->stage, "new", O_RDWR | O_CREAT | O_EXCL, 0600);
    if (*out < 0) return storage_error();
    int old = openat(c->parent, c->name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (old < 0) return errno == ENOENT ? 0 : storage_error();
    struct stat st;
    if (fstat(old, &st) || !S_ISREG(st.st_mode)) error = denied;
    else if (preserve && fcopyfile(old, *out, NULL, COPYFILE_DATA) < 0) error = storage_error();
    close(old);
    if (!error && linkat(c->parent, c->name, c->stage, "previous", 0) < 0) return storage_error();
    if (!error) c->backup = 1;
    return error;
}

static uint32_t install_file(struct save_change *c, int fd, uint32_t error)
{
    if (fd >= 0 && close(fd) < 0 && !error) error = storage_error();
    if (!error && renameat(c->stage, "new", c->parent, c->name) < 0) error = storage_error();
    if (!error) c->installed = 1;
    return error;
}

static uint32_t write_item(struct save_change *c, uc_engine *cpu, const struct save_item *item)
{
    if (item->mode == 2) return make_directory(c);
    if (item->mode < 0 || item->mode > 1 || item->offset < 0 || INT64_MAX - item->offset < item->size ||
        (item->size && item->buffer && !vita_guest_access(cpu, item->buffer, item->size, UC_PROT_READ))) return invalid;
    if (!item->buffer && item->size && item->mode == 0) return invalid;
    int fd = -1;
    uint32_t error = begin_file(c, item->offset != 0 || item->mode == 0, &fd);
    uint8_t bytes[16384];
    for (uint32_t pos = 0; !error && item->buffer && pos < item->size;) {
        size_t chunk = item->size - pos;
        if (chunk > sizeof(bytes)) chunk = sizeof(bytes);
        if (uc_mem_read(cpu, (uint64_t)item->buffer + pos, bytes, chunk) != UC_ERR_OK) { error = invalid; break; }
        ssize_t written = pwrite(fd, bytes, chunk, item->offset + pos);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { error = storage_error(); break; }
        pos += (uint32_t)written;
    }
    if (!error && item->mode == 1 && ftruncate(fd, item->offset + item->size) < 0) error = storage_error();
    return install_file(c, fd, error);
}

static uint32_t import_legacy_slots(int title, int table)
{
    for (unsigned i = 0; i < save_slots; ++i) {
        char name[32];
        snprintf(name, sizeof(name), "SlotParam_%u.bin", i);
        int old = openat(title, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (old < 0) continue;
        uint8_t legacy[slot_param_size], occupied = 1;
        ssize_t size = pread(old, legacy, sizeof(legacy), 0);
        close(old);
        if (size == sizeof(legacy) && (pwrite(table, legacy, sizeof(legacy), slot_data_base + i * slot_stride) != sizeof(legacy) ||
                                       pwrite(table, &occupied, 1, slot_flag_base + i) != 1)) return storage_error();
    }
    return 0;
}

static uint32_t write_slot(struct save_change *c, int title, uint32_t id, const uint8_t *param)
{
    int fd = -1;
    uint32_t error = begin_file(c, 1, &fd);
    struct stat st;
    uint8_t magic[sizeof(slot_magic)], occupied = param != NULL;
    if (!error && fstat(fd, &st) < 0) error = storage_error();
    if (!error && !st.st_size) {
        if (ftruncate(fd, slot_data_base + save_slots * slot_stride) < 0 ||
            pwrite(fd, slot_magic, sizeof(slot_magic), 0) != sizeof(slot_magic)) error = storage_error();
        if (!error) error = import_legacy_slots(title, fd);
    } else if (!error && (pread(fd, magic, sizeof(magic), 0) != sizeof(magic) ||
                          memcmp(magic, slot_magic, sizeof(magic)))) error = invalid;
    if (!error && pwrite(fd, &occupied, 1, slot_flag_base + id) != 1) error = storage_error();
    if (!error && param && pwrite(fd, param, slot_param_size, slot_data_base + id * slot_stride) != slot_param_size)
        error = storage_error();
    return install_file(c, fd, error);
}

uint32_t vita_io_save_data(struct vita_io *io, uc_engine *cpu, int remove, uint32_t slot, uint32_t items,
                           uint32_t count, uint32_t required)
{
    if (io->save < 0) return 0x80100604u;
    uint32_t stride = remove ? sizeof(struct remove_item) : sizeof(struct save_item);
    if (count && (!items || !vita_guest_access(cpu, items, (uint64_t)count * stride, UC_PROT_READ))) return invalid;
    uint32_t slot_info[2] = {0}, zero = 0;
    uint8_t param[slot_param_size] = {0};
    if (slot && (uc_mem_read(cpu, slot, slot_info, sizeof(slot_info)) != UC_ERR_OK || slot_info[0] >= save_slots ||
                 (!remove && slot_info[1] && uc_mem_read(cpu, slot_info[1], param, sizeof(param)) != UC_ERR_OK))) return invalid;
    if (required && (!vita_guest_access(cpu, required, sizeof(zero), UC_PROT_WRITE) ||
                     uc_mem_write(cpu, required, &zero, sizeof(zero)) != UC_ERR_OK)) return invalid;
    struct save_change *changes = calloc((size_t)count + 2, sizeof(*changes));
    if (!changes) return 0x80100602u;
    if (flock(io->save, LOCK_EX) < 0) { free(changes); return storage_error(); }
    uint32_t error = 0, used = 0;
    int update_slot = slot != 0;
    for (uint32_t i = 0; !error && i < count; ++i) {
        uint32_t at = items + i * stride;
        struct save_item item = {0};
        struct remove_item removed = {0};
        if (uc_mem_read(cpu, at, remove ? (void *)&removed : (void *)&item, stride) != UC_ERR_OK ||
            (remove && removed.mode > 1)) { error = invalid; break; }
        if (remove && i == 0 && removed.mode == 1) update_slot = 0;
        char path[1024];
        if (!vita_read_string(cpu, remove ? removed.path : item.path, path, sizeof(path))) { error = invalid; break; }
        struct save_change *c = &changes[used++];
        error = resolve_save(c, io->save, path);
        if (!error) error = remove ? remove_item(c) : write_item(c, cpu, &item);
        if (error == no_space && required) {
            uint32_t kib = (uint32_t)(((uint64_t)item.size + 1023) / 1024);
            uc_mem_write(cpu, required, &kib, sizeof(kib));
        }
    }
    if (!error && update_slot) {
        struct save_change *directory = &changes[used++];
        error = resolve_save(directory, io->save, "sce_sys");
        if (!error) error = make_directory(directory);
        if (!error) {
            struct save_change *table = &changes[used++];
            error = resolve_save(table, io->save, "sce_sys/sdslot.dat");
            if (!error && !remove) {
                struct timespec now;
                struct tm date;
                if (!clock_gettime(CLOCK_REALTIME, &now) && localtime_r(&now.tv_sec, &date)) {
                    uint16_t calendar[6] = {(uint16_t)(date.tm_year + 1900), (uint16_t)(date.tm_mon + 1),
                        (uint16_t)date.tm_mday, (uint16_t)date.tm_hour, (uint16_t)date.tm_min, (uint16_t)date.tm_sec};
                    uint32_t microsecond = (uint32_t)now.tv_nsec / 1000;
                    memcpy(param + 780, calendar, sizeof(calendar));
                    memcpy(param + 792, &microsecond, sizeof(microsecond));
                }
            }
            if (!error) error = write_slot(table, io->save, slot_info[0], remove ? NULL : param);
        }
    }
    while (used) finish_change(&changes[--used], error == 0);
    flock(io->save, LOCK_UN);
    free(changes);
    return error;
}

int32_t vita_io_remove_file(struct vita_io *io, const char *path)
{
    if (strncmp(path, "savedata0:", 10)) return (int32_t)0x8001001e;
    if (io->save < 0) return (int32_t)0x80010002;
    struct save_change entry = {0};
    if (resolve_save(&entry, io->save, path)) return (int32_t)0x8001000d;
    int status = unlinkat(entry.parent, entry.name, 0);
    int error = errno;
    close(entry.parent);
    if (!status) return 0;
    return error == ENOENT ? (int32_t)0x80010002 : (int32_t)0x8001000d;
}
