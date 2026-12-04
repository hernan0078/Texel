// SPDX-License-Identifier: GPL-3.0-or-later
// Errors, CommonCrypto wrappers, the keys-file parser, the AES key scrambler,
// title keys, seeddb.bin and file helpers.
//
// The key scrambler and the keys-file format follow Azahar
// (src/core/hw/aes/key.cpp and arithmetic128.cpp, GPL-2.0-or-later /
// GPL-3.0-or-later). The title key decryption and the seeddb.bin layout follow
// GodMode9 (arm9/source/game/ticketdb.c and seedsave.c, GPL-2.0) and 3dbrew.
// No key values are stored here: every key is looked up by name in the
// player's keys file.
#include "n3c_internal.h"

#include <CommonCrypto/CommonCrypto.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

_Static_assert(sizeof(CC_SHA256_CTX) <= sizeof(((n3c_sha *)0)->state), "SHA-256 context storage");

n3ds_status n3c_fail(n3ds_error *error, n3ds_status code, const char *format, ...)
{
    if (error) {
        error->code = code;
        va_list args;
        va_start(args, format);
        vsnprintf(error->message, sizeof(error->message), format, args);
        va_end(args);
    }
    return code;
}

const char *n3ds_status_name(n3ds_status status)
{
    switch (status) {
    case N3DS_OK: return "ok";
    case N3DS_ERR_INVALID_ARGUMENT: return "invalid argument";
    case N3DS_ERR_IO: return "file error";
    case N3DS_ERR_NO_MEMORY: return "out of memory";
    case N3DS_ERR_KEYS_FILE: return "invalid keys file";
    case N3DS_ERR_MISSING_KEY: return "missing key";
    case N3DS_ERR_NEEDS_SEED: return "needs seed";
    case N3DS_ERR_UNSUPPORTED_FORMAT: return "unsupported format";
    case N3DS_ERR_NO_SPACE: return "not enough space";
    case N3DS_ERR_CORRUPT: return "corrupt file";
    case N3DS_ERR_CANCELLED: return "cancelled";
    }
    return "unknown error";
}

// ------------------------------------------------------------------ crypto

int n3c_aes_cbc(bool encrypt, const uint8_t key[16], const uint8_t iv[16], const uint8_t *in, uint8_t *out, size_t len)
{
    if (len % 16) return -1;
    if (!len) return 0;
    size_t moved = 0;
    CCCryptorStatus s = CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0, key, 16, iv, in, len, out, len, &moved);
    return s == kCCSuccess && moved == len ? 0 : -1;
}

int n3c_aes_ctr_xor(const uint8_t key[16], const uint8_t ctr[16], uint64_t stream_offset, uint8_t *data, size_t len)
{
    enum { BLOCKS = 4096 }; // 64 KB of keystream per ECB call
    if (!len) return 0;
    uint8_t *counters = malloc(2 * 16 * BLOCKS);
    if (!counters) return -1;
    uint8_t *stream = counters + 16 * BLOCKS;
    // counter = ctr + stream_offset / 16, carried across all 128 bits
    uint8_t counter[16];
    memcpy(counter, ctr, 16);
    uint64_t add = stream_offset / 16;
    unsigned carry = 0;
    for (int i = 15; i >= 0; --i) {
        unsigned sum = counter[i] + (unsigned)(add & 0xFF) + carry;
        counter[i] = (uint8_t)sum;
        carry = sum >> 8;
        add >>= 8;
    }
    size_t skip = (size_t)(stream_offset % 16);
    CCCryptorRef ref = NULL;
    if (CCCryptorCreate(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, 16, NULL, &ref) != kCCSuccess) {
        free(counters);
        return -1;
    }
    int result = 0;
    size_t done = 0;
    while (done < len) {
        size_t want = len - done + skip;
        size_t blocks = (want + 15) / 16;
        if (blocks > BLOCKS) blocks = BLOCKS;
        for (size_t b = 0; b < blocks; ++b) {
            memcpy(counters + 16 * b, counter, 16);
            for (int i = 15; i >= 0 && ++counter[i] == 0; --i) {}
        }
        size_t moved = 0;
        if (CCCryptorUpdate(ref, counters, 16 * blocks, stream, 16 * BLOCKS, &moved) != kCCSuccess ||
            moved != 16 * blocks) {
            result = -1;
            break;
        }
        size_t usable = 16 * blocks - skip;
        if (usable > len - done) usable = len - done;
        const uint8_t *ks = stream + skip;
        uint8_t *d = data + done;
        size_t i = 0;
        for (; i + 8 <= usable; i += 8) {
            uint64_t a, b;
            memcpy(&a, d + i, 8);
            memcpy(&b, ks + i, 8);
            a ^= b;
            memcpy(d + i, &a, 8);
        }
        for (; i < usable; ++i) d[i] ^= ks[i];
        done += usable;
        skip = 0;
    }
    CCCryptorRelease(ref);
    free(counters);
    return result;
}

void n3c_sha256(const void *data, size_t len, uint8_t out[32])
{
    n3c_sha sha;
    n3c_sha_init(&sha);
    n3c_sha_update(&sha, data, len);
    n3c_sha_final(&sha, out);
}

void n3c_sha_init(n3c_sha *sha) { CC_SHA256_Init((CC_SHA256_CTX *)(void *)sha->state); }

void n3c_sha_update(n3c_sha *sha, const void *data, size_t len)
{
    const uint8_t *p = data;
    while (len) { // CC_LONG is 32-bit
        CC_LONG part = len > (1u << 30) ? (1u << 30) : (CC_LONG)len;
        CC_SHA256_Update((CC_SHA256_CTX *)(void *)sha->state, p, part);
        p += part;
        len -= part;
    }
}

void n3c_sha_final(n3c_sha *sha, uint8_t out[32]) { CC_SHA256_Final(out, (CC_SHA256_CTX *)(void *)sha->state); }

// ------------------------------------------------------------------ keys file

typedef struct n3c_key {
    char name[40];
    uint8_t value[16];
} n3c_key;

struct n3ds_keys {
    n3c_key *items;
    size_t count;
};

static int hexval(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static n3c_key *find_key(const n3ds_keys *keys, const char *name)
{
    if (!keys) return NULL;
    for (size_t i = 0; i < keys->count; ++i)
        if (strcasecmp(keys->items[i].name, name) == 0) return &keys->items[i];
    return NULL;
}

n3ds_status n3ds_keys_parse(const char *text, size_t length, n3ds_keys **out, n3ds_error *error)
{
    if (!out || (!text && length)) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No keys text.");
    *out = NULL;
    n3ds_keys *keys = calloc(1, sizeof *keys);
    if (!keys) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory reading the keys file.");
    size_t capacity = 0;
    bool in_aes = true; // lines before any section header are read too
    size_t pos = 0;
    while (pos < length) {
        size_t end = pos;
        while (end < length && text[end] != '\n' && text[end] != '\r') ++end;
        const char *line = text + pos;
        size_t n = end - pos;
        pos = end + 1;
        while (n && isspace((unsigned char)*line)) { ++line; --n; }
        while (n && isspace((unsigned char)line[n - 1])) --n;
        if (!n || line[0] == '#') continue;
        if (line[0] == ':') {
            in_aes = n == 4 && strncasecmp(line + 1, "AES", 3) == 0;
            continue;
        }
        if (!in_aes) continue;
        const char *eq = memchr(line, '=', n);
        if (!eq) continue;
        size_t name_len = (size_t)(eq - line);
        while (name_len && isspace((unsigned char)line[name_len - 1])) --name_len;
        const char *value = eq + 1;
        size_t value_len = n - (size_t)(value - line);
        while (value_len && isspace((unsigned char)*value)) { ++value; --value_len; }
        // A trailing comment after the value.
        const char *hash = memchr(value, '#', value_len);
        if (hash) {
            value_len = (size_t)(hash - value);
            while (value_len && isspace((unsigned char)value[value_len - 1])) --value_len;
        }
        if (!name_len || name_len >= sizeof(((n3c_key *)0)->name) || value_len != 32) continue;
        uint8_t bytes[16];
        bool ok = true;
        for (int i = 0; i < 16 && ok; ++i) {
            int hi = hexval(value[2 * i]), lo = hexval(value[2 * i + 1]);
            if (hi < 0 || lo < 0) ok = false;
            else bytes[i] = (uint8_t)(hi << 4 | lo);
        }
        if (!ok) continue;
        char name[40];
        memcpy(name, line, name_len);
        name[name_len] = 0;
        n3c_key *existing = find_key(keys, name);
        if (existing) { // the last value wins, as in Azahar
            memcpy(existing->value, bytes, 16);
            continue;
        }
        if (keys->count == capacity) {
            size_t grown = capacity ? capacity * 2 : 64;
            n3c_key *items = realloc(keys->items, grown * sizeof *items);
            if (!items) {
                n3ds_keys_free(keys);
                return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory reading the keys file.");
            }
            keys->items = items;
            capacity = grown;
        }
        memcpy(keys->items[keys->count].name, name, name_len + 1);
        memcpy(keys->items[keys->count].value, bytes, 16);
        keys->count++;
    }
    *out = keys;
    return N3DS_OK;
}

n3ds_status n3ds_keys_load_file(const char *path, n3ds_keys **out, n3ds_error *error)
{
    if (!path || !out) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No keys file.");
    FILE *f = fopen(path, "rb");
    if (!f) return n3c_fail(error, N3DS_ERR_KEYS_FILE, "Can't open the keys file %s: %s.", path, strerror(errno));
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (size < 0 || size > (4 << 20)) {
        fclose(f);
        return n3c_fail(error, N3DS_ERR_KEYS_FILE, "The keys file %s is too large to be an aes_keys.txt.", path);
    }
    char *text = malloc((size_t)size + 1);
    if (!text) {
        fclose(f);
        return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory reading the keys file.");
    }
    size_t got = fread(text, 1, (size_t)size, f);
    fclose(f);
    n3ds_status s = got == (size_t)size ? n3ds_keys_parse(text, got, out, error)
                                        : n3c_fail(error, N3DS_ERR_KEYS_FILE, "Can't read the keys file %s.", path);
    free(text);
    return s;
}

void n3ds_keys_free(n3ds_keys *keys)
{
    if (!keys) return;
    if (keys->items) memset(keys->items, 0, keys->count * sizeof *keys->items);
    free(keys->items);
    free(keys);
}

const uint8_t *n3ds_keys_get(const n3ds_keys *keys, const char *name)
{
    n3c_key *key = name ? find_key(keys, name) : NULL;
    return key ? key->value : NULL;
}

size_t n3ds_keys_count(const n3ds_keys *keys) { return keys ? keys->count : 0; }

size_t n3ds_keys_missing(const n3ds_keys *keys, int all, char *buffer, size_t capacity)
{
    static const char *const basic[] = {"generatorConstant", "slot0x2CKeyX"};
    static const char *const more[] = {"slot0x25KeyX", "slot0x18KeyX", "slot0x1BKeyX", "slot0x3DKeyX", "common0", "common1"};
    size_t missing = 0, used = 0;
    if (buffer && capacity) buffer[0] = 0;
    for (int pass = 0; pass < (all ? 2 : 1); ++pass) {
        const char *const *names = pass ? more : basic;
        size_t count = pass ? sizeof more / sizeof *more : sizeof basic / sizeof *basic;
        for (size_t i = 0; i < count; ++i) {
            if (n3ds_keys_get(keys, names[i])) continue;
            if (buffer && capacity > used) {
                int w = snprintf(buffer + used, capacity - used, "%s%s", missing ? ", " : "", names[i]);
                if (w > 0) used += (size_t)w < capacity - used ? (size_t)w : capacity - used - 1;
            }
            ++missing;
        }
    }
    return missing;
}

// ------------------------------------------------------------------ key scrambler

// Big-endian 128-bit rotate left, as Azahar's Lrot128.
static void rol128(const uint8_t in[16], unsigned rot, uint8_t out[16])
{
    rot %= 128;
    unsigned byte_shift = rot / 8, bit_shift = rot % 8;
    for (unsigned i = 0; i < 16; ++i) {
        unsigned a = in[(i + byte_shift) % 16], b = in[(i + byte_shift + 1) % 16];
        out[i] = (uint8_t)(((a << bit_shift) | (b >> (8 - bit_shift))) & 0xFF);
    }
}

void n3c_scramble(const uint8_t key_x[16], const uint8_t key_y[16], const uint8_t constant[16], uint8_t normal[16])
{
    uint8_t t[16], sum[16];
    rol128(key_x, 2, t);
    for (int i = 0; i < 16; ++i) t[i] ^= key_y[i];
    unsigned carry = 0;
    for (int i = 15; i >= 0; --i) {
        unsigned s = t[i] + constant[i] + carry;
        sum[i] = (uint8_t)s;
        carry = s >> 8;
    }
    rol128(sum, 87, normal);
}

n3ds_status n3c_slot_key(const n3ds_keys *keys, unsigned slot, const uint8_t key_y[16], uint8_t normal[16],
                         n3ds_error *error)
{
    char name[24];
    snprintf(name, sizeof name, "slot0x%02XKeyX", slot);
    const uint8_t *x = n3ds_keys_get(keys, name);
    const uint8_t *c = n3ds_keys_get(keys, "generatorConstant");
    if (!x && !c) return n3c_fail(error, N3DS_ERR_MISSING_KEY, "The keys file is missing: %s, generatorConstant.", name);
    if (!x) return n3c_fail(error, N3DS_ERR_MISSING_KEY, "The keys file is missing: %s.", name);
    if (!c) return n3c_fail(error, N3DS_ERR_MISSING_KEY, "The keys file is missing: generatorConstant.");
    n3c_scramble(x, key_y, c, normal);
    return N3DS_OK;
}

n3ds_status n3c_title_key(const n3ds_keys *keys, unsigned common_index, const uint8_t encrypted[16],
                          const uint8_t title_id[8], uint8_t out[16], n3ds_error *error)
{
    if (common_index > 5)
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "The ticket names common key %u; 3DS titles use 0 to 5.",
                        common_index);
    char name[16];
    snprintf(name, sizeof name, "common%u", common_index);
    const uint8_t *y = n3ds_keys_get(keys, name);
    const uint8_t *x = n3ds_keys_get(keys, "slot0x3DKeyX");
    const uint8_t *c = n3ds_keys_get(keys, "generatorConstant");
    if (!x || !y || !c) {
        char list[96] = "";
        if (!x) strlcat(list, "slot0x3DKeyX", sizeof list);
        if (!y) { if (*list) strlcat(list, ", ", sizeof list); strlcat(list, name, sizeof list); }
        if (!c) { if (*list) strlcat(list, ", ", sizeof list); strlcat(list, "generatorConstant", sizeof list); }
        return n3c_fail(error, N3DS_ERR_MISSING_KEY, "The keys file is missing: %s.", list);
    }
    uint8_t key[16], iv[16] = {0};
    n3c_scramble(x, y, c, key);
    memcpy(iv, title_id, 8);
    int r = n3c_aes_cbc(false, key, iv, encrypted, out, 16);
    memset(key, 0, sizeof key);
    return r ? n3c_fail(error, N3DS_ERR_IO, "AES failed while decrypting the title key.") : N3DS_OK;
}

// ------------------------------------------------------------------ seeddb.bin

n3ds_status n3c_seeddb_load(const char *path, n3c_seeddb *db, n3ds_error *error)
{
    memset(db, 0, sizeof *db);
    if (!path || !*path) return N3DS_OK;
    FILE *f = fopen(path, "rb");
    if (!f) {
        if (errno == ENOENT) return N3DS_OK;
        return n3c_fail(error, N3DS_ERR_IO, "Can't open %s: %s.", path, strerror(errno));
    }
    uint8_t head[16];
    if (fread(head, 1, 16, f) != 16) {
        fclose(f);
        return n3c_fail(error, N3DS_ERR_CORRUPT, "%s isn't a seeddb.bin (too short).", path);
    }
    uint32_t count = n3c_le32(head);
    if (count > (1u << 20)) {
        fclose(f);
        return n3c_fail(error, N3DS_ERR_CORRUPT, "%s isn't a seeddb.bin (it claims %u seeds).", path, count);
    }
    db->data = malloc((size_t)count * 0x20 + 1);
    if (!db->data) {
        fclose(f);
        return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory reading seeddb.bin.");
    }
    size_t got = fread(db->data, 0x20, count, f);
    fclose(f);
    db->count = got;
    return N3DS_OK;
}

void n3c_seeddb_free(n3c_seeddb *db)
{
    free(db->data);
    memset(db, 0, sizeof *db);
}

// ------------------------------------------------------------------ files

n3ds_status n3c_pread(int fd, uint64_t offset, void *buffer, size_t length, const char *path, n3ds_error *error)
{
    uint8_t *p = buffer;
    while (length) {
        ssize_t r = pread(fd, p, length, (off_t)offset);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) return n3c_fail(error, N3DS_ERR_IO, "Can't read %s: %s.", path, strerror(errno));
        if (r == 0) return n3c_fail(error, N3DS_ERR_CORRUPT, "%s ends early (at byte %llu).", path, (unsigned long long)offset);
        p += r;
        offset += (uint64_t)r;
        length -= (size_t)r;
    }
    return N3DS_OK;
}

n3ds_status n3c_pwrite(int fd, uint64_t offset, const void *buffer, size_t length, const char *path, n3ds_error *error)
{
    const uint8_t *p = buffer;
    while (length) {
        ssize_t w = pwrite(fd, p, length, (off_t)offset);
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && errno == ENOSPC)
            return n3c_fail(error, N3DS_ERR_NO_SPACE, "The disk is full while writing %s.", path);
        if (w <= 0) return n3c_fail(error, N3DS_ERR_IO, "Can't write %s: %s.", path, strerror(errno));
        p += w;
        offset += (uint64_t)w;
        length -= (size_t)w;
    }
    return N3DS_OK;
}

n3ds_status n3c_check_space(const char *path, uint64_t needed, n3ds_error *error)
{
    char dir[1024];
    strlcpy(dir, path, sizeof dir);
    char *slash = strrchr(dir, '/');
    if (slash) *(slash == dir ? slash + 1 : slash) = 0;
    else strlcpy(dir, ".", sizeof dir);
    struct statfs fs;
    if (statfs(dir, &fs) != 0) return N3DS_OK; // can't tell; the writes will report a full disk
    uint64_t free_bytes = (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
    uint64_t margin = 32ull << 20;
    if (free_bytes < needed + margin) {
        unsigned long long mb = (needed + margin - free_bytes + (1 << 20) - 1) >> 20;
        return n3c_fail(error, N3DS_ERR_NO_SPACE, "Not enough free space for the decrypted copy (needs %llu MB free).", mb);
    }
    return N3DS_OK;
}
