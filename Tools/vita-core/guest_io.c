// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_io.h"
#include "guest_memory.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <time.h>

static int32_t io_error(void)
{
    switch (errno) {
    case ENOENT: case ENOTDIR: return (int32_t)0x80010002;
    case EACCES: case ELOOP: case EPERM: return (int32_t)0x8001000d;
    case EMFILE: case ENFILE: return (int32_t)0x80010018;
    case EBADF: return (int32_t)0x80010009;
    case EINVAL: return (int32_t)0x80010016;
    case EEXIST: return (int32_t)0x80010011;
    case ENOSPC: return (int32_t)0x8001001c;
    case EROFS: return (int32_t)0x8001001e;
    default: return (int32_t)0x80010005;
    }
}
void vita_io_init(struct vita_io *io, const char *executable, const char *system)
{
    char parent[PATH_MAX];
    memset(io, 0xff, sizeof(*io));
    memset(io->directories, 0, sizeof(io->directories));
    const char *slash = strrchr(executable, '/');
    if (slash && (size_t)(slash - executable) < sizeof(parent)) {
        memcpy(parent, executable, slash - executable);
        parent[slash - executable] = 0;
        io->app = open(parent, O_RDONLY | O_DIRECTORY);
    }
    if (system && *system) io->system = open(system, O_RDONLY | O_DIRECTORY);
}

static int child_directory(int parent, const char *name)
{
    if (mkdirat(parent, name, 0700) < 0 && errno != EEXIST) return -1;
    return openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
}

int vita_io_mount_save(struct vita_io *io, const char *root, const char *title_id)
{
    if (!root || !title_id || !*title_id || strlen(title_id) > 32) return 0;
    for (const char *c = title_id; *c; ++c)
        if (!(*c >= 'A' && *c <= 'Z') && !(*c >= '0' && *c <= '9') &&
            !(*c >= 'a' && *c <= 'z') && *c != '_' && *c != '-') return 0;
    int base = open(root, O_RDONLY | O_DIRECTORY);
    if (base < 0) return 0;
    int parent = child_directory(base, "VitaSaves");
    close(base);
    if (parent < 0) return 0;
    int save = child_directory(parent, title_id);
    close(parent);
    if (save < 0) return 0;
    if (io->save >= 0) close(io->save);
    io->save = save;
    return 1;
}
void vita_io_close(struct vita_io *io)
{
    if (io->app >= 0) close(io->app);
    if (io->system >= 0) close(io->system);
    if (io->save >= 0) close(io->save);
    for (unsigned i = 0; i < VITA_FILES; ++i) {
        if (io->files[i] >= 0) close(io->files[i]);
        if (io->directories[i]) closedir(io->directories[i]);
    }
}

static int32_t open_path(struct vita_io *io, const char *path, const char *title_id, int flags)
{
    char local[1024];
    size_t n = strnlen(path, sizeof(local));
    if (n == sizeof(local)) return (int32_t)0x80010024;
    memcpy(local, path, n + 1);
    for (size_t i = 0; i < n; ++i) if (local[i] == '\\') local[i] = '/';
    char *rel = strchr(local, ':');
    if (!rel) return (int32_t)0x80010002;
    *rel++ = 0;
    while (*rel == '/') ++rel;
    int dir = -1;
    if (!strcmp(local, "savedata0")) {
        if (io->save >= 0) dir = dup(io->save);
    } else if (flags != O_RDONLY) return (int32_t)0x8001001e;
    else if (!strcmp(local, "app0")) dir = dup(io->app);
    else if (title_id && !strcmp(local, "ux0") && !strncmp(rel, "app/", 4)) {
        rel += 4;
        size_t id_length = strlen(title_id);
        if (strncmp(rel, title_id, id_length) || rel[id_length] != '/') return (int32_t)0x80010002;
        rel += id_length + 1;
        dir = dup(io->app);
    } else if (!strcmp(local, "vs0") || !strcmp(local, "sa0") || !strcmp(local, "pd0")) {
        if (io->system >= 0) dir = openat(io->system, local, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    }
    if (dir < 0) return (int32_t)0x80010002;
    while (*rel) {
        char *next = strchr(rel, '/');
        if (next) *next = 0;
        if (!*rel || !strcmp(rel, ".") || !strcmp(rel, "..")) { close(dir); return (int32_t)0x8001000d; }
        int mode = next ? O_RDONLY | O_DIRECTORY : flags;
        int child = openat(dir, rel, mode | O_NOFOLLOW | O_NONBLOCK, 0600);
        int32_t error = child < 0 ? io_error() : 0;
        close(dir);
        if (child < 0) return error;
        dir = child;
        if (!next) break;
        rel = next + 1;
    }
    return dir;
}

struct guest_stat { uint32_t mode, attr; int64_t size; struct vita_date created, accessed, modified; uint32_t priv[6]; };
_Static_assert(sizeof(struct guest_stat) == 88, "SceIoStat ABI");

static struct vita_date date_utc(struct timespec t)
{
    struct tm utc;
    if (!gmtime_r(&t.tv_sec, &utc)) return (struct vita_date){0};
    return (struct vita_date){utc.tm_year + 1900, utc.tm_mon + 1, utc.tm_mday, utc.tm_hour,
                               utc.tm_min, utc.tm_sec, (uint32_t)t.tv_nsec / 1000};
}

static struct guest_stat guest_stat(const struct stat *st)
{
    int regular = S_ISREG(st->st_mode);
    return (struct guest_stat){.mode = regular ? 0x2000 | 0444 : 0x1000 | 0555, .attr = regular ? 0x20 : 0x10,
        .size = regular ? st->st_size : 0, .created = date_utc(st->st_birthtimespec),
        .accessed = date_utc(st->st_atimespec), .modified = date_utc(st->st_mtimespec)};
}

static int32_t stat_fd(uc_engine *cpu, int fd, uint32_t address)
{
    struct stat st;
    if (fstat(fd, &st) < 0) return io_error();
    if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode)) return (int32_t)0x80010016;
    struct guest_stat out = guest_stat(&st);
    return vita_guest_access(cpu, address, sizeof(out), UC_PROT_WRITE) &&
           uc_mem_write(cpu, address, &out, sizeof(out)) == UC_ERR_OK ? 0 : (int32_t)0x8001000e;
}

int32_t vita_io_stat(struct vita_io *io, uc_engine *cpu, const char *path, const char *title_id, uint32_t address)
{
    int fd = open_path(io, path, title_id, O_RDONLY);
    if (fd < 0) return fd;
    int32_t result = stat_fd(cpu, fd, address);
    close(fd);
    return result;
}

int32_t vita_io_fstat(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t address)
{
    if (id - 3 >= VITA_FILES || io->files[id - 3] < 0) return (int32_t)0x80010009;
    return stat_fd(cpu, io->files[id - 3], address);
}

enum { first_directory = 3 + VITA_FILES };

int32_t vita_io_dopen(struct vita_io *io, const char *path, const char *title_id)
{
    int fd = open_path(io, path, title_id, O_RDONLY);
    if (fd < 0) return fd;
    // dup() shares its directory offset. Each guest handle needs an independent cursor.
    int cursor = openat(fd, ".", O_RDONLY | O_DIRECTORY);
    int32_t error = cursor < 0 ? io_error() : 0;
    close(fd);
    if (error) return error;
    DIR *directory = fdopendir(cursor);
    if (!directory) { error = io_error(); close(cursor); return error; }
    for (unsigned i = 0; i < VITA_FILES; ++i) {
        if (!io->directories[i]) { io->directories[i] = directory; return (int32_t)(i + first_directory); }
    }
    closedir(directory);
    return (int32_t)0x80010018;
}

int32_t vita_io_dread(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t output)
{
    struct { struct guest_stat stat; char name[256]; uint32_t private_data, reserved; } entry = {0};
    _Static_assert(sizeof(entry) == 352, "SceIoDirent ABI");
    if (id - first_directory >= VITA_FILES || !io->directories[id - first_directory]) return (int32_t)0x80010009;
    if (!vita_guest_access(cpu, output, sizeof(entry), UC_PROT_WRITE)) return (int32_t)0x8001000e;
    DIR *directory = io->directories[id - first_directory];
    for (;;) {
        errno = 0;
        struct dirent *child = readdir(directory);
        if (!child) return errno ? io_error() : 0;
        if (!strcmp(child->d_name, ".") || !strcmp(child->d_name, "..")) continue;
        struct stat st;
        if (fstatat(dirfd(directory), child->d_name, &st, AT_SYMLINK_NOFOLLOW) < 0) {
            if (errno == ENOENT) continue;
            return io_error();
        }
        if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode)) continue;
        size_t n = strlen(child->d_name);
        if (n >= sizeof(entry.name)) continue;
        memcpy(entry.name, child->d_name, n + 1);
        entry.stat = guest_stat(&st);
        return uc_mem_write(cpu, output, &entry, sizeof(entry)) == UC_ERR_OK ? 1 : (int32_t)0x8001000e;
    }
}

int32_t vita_io_dclose(struct vita_io *io, unsigned id)
{
    if (id - first_directory >= VITA_FILES || !io->directories[id - first_directory]) return (int32_t)0x80010009;
    DIR *directory = io->directories[id - first_directory];
    io->directories[id - first_directory] = NULL;
    return closedir(directory) < 0 ? io_error() : 0;
}

int32_t vita_io_open(struct vita_io *io, const char *path, unsigned flags, const char *title_id)
{
    unsigned access = flags & 3;
    int mode = access == 3 ? O_RDWR : access == 2 ? O_WRONLY : O_RDONLY;
    if (flags & 0x100) mode |= O_APPEND;
    if (flags & 0x200) mode |= O_CREAT;
    if (flags & 0x400) mode |= O_TRUNC;
    if (flags & 0x800) mode |= O_EXCL;
    int dir = open_path(io, path, title_id, mode);
    if (dir < 0) return dir;
    struct stat st;
    if (fstat(dir, &st) || !S_ISREG(st.st_mode)) { close(dir); return (int32_t)0x80010016; }
    for (unsigned i = 0; i < VITA_FILES; ++i) {
        if (io->files[i] < 0) { io->files[i] = dir; return (int32_t)i + 3; }
    }
    close(dir);
    return (int32_t)0x80010018;
}

int32_t vita_io_release(struct vita_io *io, unsigned id)
{
    if (id < 3 || id - 3 >= VITA_FILES || io->files[id - 3] < 0) return (int32_t)0x80010009;
    int fd = io->files[id - 3];
    io->files[id - 3] = -1;
    return close(fd) < 0 ? io_error() : 0;
}
int64_t vita_io_seek(struct vita_io *io, unsigned id, int64_t offset, unsigned whence)
{
    if (id < 3 || id - 3 >= VITA_FILES || io->files[id - 3] < 0) return (int32_t)0x80010009;
    if (whence > 2) return (int32_t)0x80010016;
    off_t position = lseek(io->files[id - 3], offset, (int)whence);
    return position < 0 ? io_error() : position;
}
static int32_t read_file(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size, int64_t offset)
{
    if (id < 3 || id - 3 >= VITA_FILES || io->files[id - 3] < 0) return (int32_t)0x80010009;
    if (size > INT32_MAX || (uint64_t)size + buffer > UINT64_C(0x100000000)) return (int32_t)0x80010016;
    int fd = io->files[id - 3];
    uint32_t total = 0;
    uint8_t bytes[16384];
    while (total < size) {
        size_t chunk = size - total < sizeof(bytes) ? size - total : sizeof(bytes);
        ssize_t n = offset < 0 ? read(fd, bytes, chunk) : pread(fd, bytes, chunk, offset + total);
        if (n < 0) { if (errno == EINTR) continue; return total ? (int32_t)total : io_error(); }
        if (!n) break;
        if (!vita_guest_access(cpu, buffer + total, (size_t)n, UC_PROT_WRITE) ||
            uc_mem_write(cpu, (uint64_t)buffer + total, bytes, (size_t)n) != UC_ERR_OK) {
            if (offset < 0) lseek(fd, -n, SEEK_CUR);
            return total ? (int32_t)total : (int32_t)0x8001000e;
        }
        total += (uint32_t)n;
        if ((size_t)n < chunk) break;
    }
    return (int32_t)total;
}

int32_t vita_io_read(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size)
{
    return read_file(io, cpu, id, buffer, size, -1);
}

int32_t vita_io_pread(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size, int64_t offset)
{
    if (offset < 0 || offset > INT64_MAX - size) return (int32_t)0x80010016;
    return read_file(io, cpu, id, buffer, size, offset);
}

int32_t vita_io_write(struct vita_io *io, uc_engine *cpu, unsigned id, uint32_t buffer, uint32_t size)
{
    if (id < 3 || id - 3 >= VITA_FILES || io->files[id - 3] < 0) return (int32_t)0x80010009;
    if (size > INT32_MAX || (uint64_t)size + buffer > UINT64_C(0x100000000)) return (int32_t)0x80010016;
    uint32_t total = 0;
    uint8_t bytes[16384];
    while (total < size) {
        size_t chunk = size - total < sizeof(bytes) ? size - total : sizeof(bytes);
        if (uc_mem_read(cpu, (uint64_t)buffer + total, bytes, chunk) != UC_ERR_OK)
            return total ? (int32_t)total : (int32_t)0x8001000e;
        ssize_t n = write(io->files[id - 3], bytes, chunk);
        if (n < 0) { if (errno == EINTR) continue; return total ? (int32_t)total : io_error(); }
        total += (uint32_t)n;
        if ((size_t)n != chunk) break;
    }
    return (int32_t)total;
}
