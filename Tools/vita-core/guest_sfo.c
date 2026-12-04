// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_sfo.h"
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct vita_sfo vita_sfo_open(const char *executable)
{
    struct vita_sfo sfo = {0};
    char directory[PATH_MAX];
    const char *slash = strrchr(executable, '/');
    if (!slash || (size_t)(slash - executable) >= sizeof(directory)) return sfo;
    memcpy(directory, executable, slash - executable);
    directory[slash - executable] = 0;
    int root = open(directory, O_RDONLY | O_DIRECTORY);
    if (root < 0) return sfo;
    int sys = openat(root, "sce_sys", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(root);
    if (sys < 0) return sfo;
    int fd = openat(sys, "param.sfo", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    close(sys);
    if (fd < 0) return sfo;
    struct stat st;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size >= 20 && st.st_size <= 256 * 1024) {
        uint8_t *data = malloc((size_t)st.st_size);
        if (data && pread(fd, data, (size_t)st.st_size, 0) == st.st_size && !memcmp(data, "\0PSF", 4)) {
            sfo.bytes = data; sfo.size = (size_t)st.st_size;
        } else free(data);
    }
    close(fd);
    return sfo;
}

static uint16_t u16(const uint8_t *p) { return p[0] | (uint16_t)p[1] << 8; }
static uint32_t u32(const uint8_t *p) { return u16(p) | (uint32_t)u16(p + 2) << 16; }
const char *vita_sfo_string(const struct vita_sfo *sfo, unsigned parameter, size_t *length)
{
    static const char *const fields[] = {"CONTENT_ID","NP_COMMUNICATION_ID","CATEGORY","TITLE","STITLE",NULL,"TITLE_ID"};
    if (parameter == 100) parameter = 6;
    if (parameter == 101) parameter = 9;
    if (!sfo->bytes || parameter < 6 || parameter > 12 || !fields[parameter - 6]) return NULL;
    const uint8_t *data = sfo->bytes;
    size_t keys = u32(data + 8), values = u32(data + 12), count = u32(data + 16);
    if (keys < 20 || keys > values || values > sfo->size || count > (keys - 20) / 16) return NULL;
    const char *name = fields[parameter - 6];
    for (size_t i = 0; i < count; ++i) {
        const uint8_t *entry = data + 20 + i * 16;
        size_t key = keys + u16(entry), value = values + u32(entry + 12), size = u32(entry + 4);
        if (key >= values || strlen(name) + 1 > values - key || memcmp(data + key, name, strlen(name) + 1)) continue;
        if (u16(entry + 2) != 0x0204 || value > sfo->size || size > sfo->size - value || size == 0) return NULL;
        const uint8_t *end = memchr(data + value, 0, size);
        if (!end) return NULL;
        *length = (size_t)(end - (data + value)) + 1;
        return (const char *)(data + value);
    }
    return NULL;
}
