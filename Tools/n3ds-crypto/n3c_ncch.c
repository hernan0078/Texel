// SPDX-License-Identifier: GPL-3.0-or-later
// NCCH: header parsing, key selection, the map of encrypted ranges, hash checks.
//
// Ported from GodMode9 (arm9/source/game/ncch.c: GetNcchCtr, SetNcchKey,
// CryptNcch, GPL-2.0) and checked against 3dbrew's NCCH, ExeFS and AES key
// scrambler pages and ctrtool's ncch_get_counter (MIT):
//   - primary key: slot 0x2C, KeyY = the first 16 bytes of the NCCH signature;
//   - secondary key: slot 0x2C / 0x25 / 0x18 / 0x1B for crypto method
//     0x00 / 0x01 / 0x0A / 0x0B; with seed crypto (flags[7] bit 5) its KeyY is
//     SHA-256(signature[0..16] || seed)[0..16];
//   - fixed-key crypto (flags[7] bit 0): an all-zero key for applications;
//   - ExHeader (0x800 bytes: header + access descriptor) and the ExeFS header
//     use the primary key; ExeFS "icon" and "banner" and every file's padding up
//     to 0x200 use the primary key, every other ExeFS file (.code, logo, ...) the
//     secondary key; RomFS uses the secondary key;
//   - counters: NCCH version 0 and 2 use the partition ID (byte-reversed) and
//     the section number (1 ExHeader, 2 ExeFS, 3 RomFS) in byte 8; version 1
//     uses the partition ID as stored plus the section's byte offset.
#include "n3c_internal.h"

#include <stdlib.h>
#include <string.h>

#define H_SIGNATURE 0x000
#define H_MAGIC 0x100
#define H_CONTENT_SIZE 0x104
#define H_PARTITION_ID 0x108
#define H_VERSION 0x112
#define H_SEED_HASH 0x114
#define H_PROGRAM_ID 0x118
#define H_EXHEADER_HASH 0x160
#define H_EXHEADER_SIZE 0x180
#define H_FLAGS 0x188
#define H_EXEFS 0x1A0
#define H_ROMFS 0x1B0
#define H_EXEFS_HASH 0x1C0
#define H_ROMFS_HASH 0x1E0

n3ds_status n3c_ncch_parse(const uint8_t header[N3C_NCCH_HEADER], uint64_t size_limit, n3c_ncch *ncch,
                           n3ds_error *error)
{
    memset(ncch, 0, sizeof *ncch);
    if (memcmp(header + H_MAGIC, "NCCH", 4) != 0)
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "This isn't a 3DS program (no NCCH header).");
    memcpy(ncch->header, header, N3C_NCCH_HEADER);
    const uint8_t *flags = header + H_FLAGS;
    if (flags[6] > 8) return n3c_fail(error, N3DS_ERR_CORRUPT, "The NCCH header has an impossible media unit (%u).", flags[6]);
    ncch->media_unit = 0x200u << flags[6];
    ncch->size = (uint64_t)n3c_le32(header + H_CONTENT_SIZE) * ncch->media_unit;
    ncch->encrypted = !(flags[7] & 0x04);
    if (ncch->size < N3C_NCCH_HEADER || ncch->size > size_limit)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The NCCH is %llu bytes but only %llu are there: the file is truncated or damaged.",
                        (unsigned long long)ncch->size, (unsigned long long)size_limit);
    uint32_t exh = n3c_le32(header + H_EXHEADER_SIZE);
    if (exh && (exh > 0x400 || N3C_NCCH_HEADER + N3C_EXHEADER_CRYPT_SIZE > ncch->size))
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The NCCH header has an impossible ExHeader size.");
    for (int s = 0; s < 2; ++s) {
        const uint8_t *r = header + (s ? H_ROMFS : H_EXEFS);
        uint64_t off = (uint64_t)n3c_le32(r) * ncch->media_unit, size = (uint64_t)n3c_le32(r + 4) * ncch->media_unit;
        uint64_t hashed = (uint64_t)n3c_le32(r + 8) * ncch->media_unit;
        if (size && (off < N3C_NCCH_HEADER || off > ncch->size || size > ncch->size - off || hashed > size))
            return n3c_fail(error, N3DS_ERR_CORRUPT, "The NCCH header's %s lies outside the program.", s ? "RomFS" : "ExeFS");
    }
    // Counters.
    uint16_t version = n3c_le16(header + H_VERSION);
    for (int section = 1; section <= 3; ++section) {
        uint8_t *ctr = ncch->ctr[section];
        memset(ctr, 0, 16);
        if (version == 1) {
            memcpy(ctr, header + H_PARTITION_ID, 8);
            uint64_t add = section == 1 ? 0x200
                         : section == 2 ? (uint64_t)n3c_le32(header + H_EXEFS) * ncch->media_unit
                                        : (uint64_t)n3c_le32(header + H_ROMFS) * ncch->media_unit;
            unsigned carry = 0;
            for (int i = 15; i >= 0; --i) {
                unsigned sum = ctr[i] + (unsigned)(add & 0xFF) + carry;
                ctr[i] = (uint8_t)sum;
                carry = sum >> 8;
                add >>= 8;
            }
        } else {
            for (int i = 0; i < 8; ++i) ctr[i] = header[H_PARTITION_ID + 7 - i];
            ctr[8] = (uint8_t)section;
        }
    }
    return N3DS_OK;
}

void n3c_ncch_free(n3c_ncch *ncch)
{
    free(ncch->segments);
    memset(ncch, 0, sizeof *ncch);
}

static void add_missing(char *list, size_t capacity, const char *name)
{
    if (strstr(list, name)) return;
    if (*list) strlcat(list, ", ", capacity);
    strlcat(list, name, capacity);
}

n3ds_status n3c_ncch_setup_keys(n3c_ncch *ncch, const n3ds_keys *keys, const n3c_seeddb *seeds, n3ds_error *error)
{
    if (!ncch->encrypted) return N3DS_OK;
    const uint8_t *h = ncch->header;
    const uint8_t *flags = h + H_FLAGS;
    uint64_t program_id = n3c_le64(h + H_PROGRAM_ID);
    if (flags[7] & 0x01) { // fixed-key crypto
        if (program_id & (0x10ull << 32))
            return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT,
                            "Title %016llX is a system title encrypted with the fixed system key, which Texel doesn't decrypt.",
                            (unsigned long long)program_id);
        memset(ncch->keys, 0, sizeof ncch->keys);
        return N3DS_OK;
    }
    unsigned secondary;
    switch (flags[3]) {
    case 0x00: secondary = 0x2C; break;
    case 0x01: secondary = 0x25; break;
    case 0x0A: secondary = 0x18; break;
    case 0x0B: secondary = 0x1B; break;
    default:
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "The NCCH uses crypto method 0x%02X, which Texel doesn't know.", flags[3]);
    }
    char missing[160] = "", name[24];
    if (!n3ds_keys_get(keys, "generatorConstant")) add_missing(missing, sizeof missing, "generatorConstant");
    if (!n3ds_keys_get(keys, "slot0x2CKeyX")) add_missing(missing, sizeof missing, "slot0x2CKeyX");
    snprintf(name, sizeof name, "slot0x%02XKeyX", secondary);
    if (!n3ds_keys_get(keys, name)) add_missing(missing, sizeof missing, name);
    if (*missing) return n3c_fail(error, N3DS_ERR_MISSING_KEY, "The keys file is missing: %s.", missing);

    uint8_t key_y[16];
    memcpy(key_y, h + H_SIGNATURE, 16);
    n3ds_status s = n3c_slot_key(keys, 0x2C, key_y, ncch->keys[N3C_KEY_PRIMARY], error);
    if (s) return s;
    if (flags[7] & 0x20) { // seed crypto
        const uint8_t *seed = NULL;
        for (size_t i = 0; seeds && i < seeds->count; ++i)
            if (n3c_le64(seeds->data + 0x20 * i) == program_id) { seed = seeds->data + 0x20 * i + 8; break; }
        if (!seed)
            return n3c_fail(error, N3DS_ERR_NEEDS_SEED, "Title %016llX needs its seed, and no seeddb.bin with it was found.",
                            (unsigned long long)program_id);
        uint8_t check[24], digest[32];
        memcpy(check, seed, 16);
        memcpy(check + 16, h + H_PROGRAM_ID, 8);
        n3c_sha256(check, sizeof check, digest);
        if (memcmp(digest, h + H_SEED_HASH, 4) != 0)
            return n3c_fail(error, N3DS_ERR_NEEDS_SEED, "The seed in seeddb.bin for title %016llX doesn't match the game.",
                            (unsigned long long)program_id);
        uint8_t both[32];
        memcpy(both, key_y, 16);
        memcpy(both + 16, seed, 16);
        n3c_sha256(both, sizeof both, digest);
        memcpy(key_y, digest, 16);
    }
    return n3c_slot_key(keys, secondary, key_y, ncch->keys[N3C_KEY_SECONDARY], error);
}

static int add_segment(n3c_ncch *ncch, size_t *capacity, uint64_t offset, uint64_t length, uint64_t ctr_offset,
                       uint8_t section, uint8_t key)
{
    if (!length) return 0;
    if (ncch->segment_count == *capacity) {
        size_t grown = *capacity ? *capacity * 2 : 16;
        n3c_segment *s = realloc(ncch->segments, grown * sizeof *s);
        if (!s) return -1;
        ncch->segments = s;
        *capacity = grown;
    }
    ncch->segments[ncch->segment_count++] = (n3c_segment){offset, length, ctr_offset, section, key};
    return 0;
}

static int segment_order(const void *a, const void *b)
{
    const n3c_segment *x = a, *y = b;
    return x->offset < y->offset ? -1 : x->offset > y->offset;
}

static bool is_name(const uint8_t name[8], const char *want)
{
    char padded[8] = {0};
    memcpy(padded, want, strlen(want));
    return memcmp(name, padded, 8) == 0;
}

n3ds_status n3c_ncch_plan(n3c_ncch *ncch, n3c_reader reader, void *context, bool exefs_encrypted, n3ds_error *error)
{
    const uint8_t *h = ncch->header;
    size_t capacity = 0;
    free(ncch->segments);
    ncch->segments = NULL;
    ncch->segment_count = 0;
    uint32_t mu = ncch->media_unit;
    if (n3c_le32(h + H_EXHEADER_SIZE) &&
        add_segment(ncch, &capacity, N3C_NCCH_HEADER, N3C_EXHEADER_CRYPT_SIZE, 0, 1, N3C_KEY_PRIMARY))
        goto oom;
    uint64_t exefs = (uint64_t)n3c_le32(h + H_EXEFS) * mu, exefs_size = (uint64_t)n3c_le32(h + H_EXEFS + 4) * mu;
    if (exefs_size) {
        if (exefs_size < 0x200) return n3c_fail(error, N3DS_ERR_CORRUPT, "The ExeFS is smaller than its header.");
        if (add_segment(ncch, &capacity, exefs, 0x200, 0, 2, N3C_KEY_PRIMARY)) goto oom;
        uint8_t table[0x200];
        n3ds_status s = reader(context, exefs, table, sizeof table, error);
        if (s) return s;
        if (exefs_encrypted && n3c_aes_ctr_xor(ncch->keys[N3C_KEY_PRIMARY], ncch->ctr[2], 0, table, sizeof table))
            return n3c_fail(error, N3DS_ERR_IO, "AES failed.");
        // A wrong primary key shows here first: when the hashed region is just this header, check it now.
        uint64_t hashed = (uint64_t)n3c_le32(h + H_EXEFS + 8) * mu;
        if (hashed == 0x200) {
            uint8_t digest[32];
            n3c_sha256(table, sizeof table, digest);
            if (memcmp(digest, h + H_EXEFS_HASH, 32) != 0)
                return n3c_fail(error, N3DS_ERR_CORRUPT,
                                "The ExeFS header doesn't match its hash: the keys file has a wrong key for this game (slot0x2CKeyX or generatorConstant), or the file is damaged.");
        }
        for (int i = 0; i < 10; ++i) {
            const uint8_t *e = table + 16 * i;
            uint64_t off = n3c_le32(e + 8), size = n3c_le32(e + 12);
            if (!size) continue;
            uint64_t padded = n3c_align(size, 0x200);
            if (0x200 + off + size > exefs_size || off % 16)
                return n3c_fail(error, N3DS_ERR_CORRUPT, "ExeFS file %d lies outside the ExeFS: wrong key or damaged file.", i);
            uint8_t key = is_name(e, "banner") || is_name(e, "icon") ? N3C_KEY_PRIMARY : N3C_KEY_SECONDARY;
            if (add_segment(ncch, &capacity, exefs + 0x200 + off, size, 0x200 + off, 2, key)) goto oom;
            uint64_t pad = padded - size;
            if (0x200 + off + padded > exefs_size) pad = exefs_size - (0x200 + off + size);
            if (add_segment(ncch, &capacity, exefs + 0x200 + off + size, pad, 0x200 + off + size, 2, N3C_KEY_PRIMARY))
                goto oom;
        }
    }
    uint64_t romfs = (uint64_t)n3c_le32(h + H_ROMFS) * mu, romfs_size = (uint64_t)n3c_le32(h + H_ROMFS + 4) * mu;
    if (romfs_size && add_segment(ncch, &capacity, romfs, romfs_size, 0, 3, N3C_KEY_SECONDARY)) goto oom;
    qsort(ncch->segments, ncch->segment_count, sizeof *ncch->segments, segment_order);
    for (size_t i = 0; i < ncch->segment_count; ++i) {
        const n3c_segment *s = &ncch->segments[i];
        if (s->offset + s->length > ncch->size || (i && ncch->segments[i - 1].offset + ncch->segments[i - 1].length > s->offset))
            return n3c_fail(error, N3DS_ERR_CORRUPT, "The NCCH's sections overlap: wrong key or damaged file.");
    }
    return N3DS_OK;
oom:
    return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory planning the decryption.");
}

uint64_t n3c_ncch_planned_bytes(const n3c_ncch *ncch)
{
    uint64_t total = 0;
    for (size_t i = 0; i < ncch->segment_count; ++i) total += ncch->segments[i].length;
    return total;
}

int n3c_ncch_apply(const n3c_ncch *ncch, uint64_t offset, uint8_t *data, size_t length)
{
    uint64_t end = offset + length;
    for (size_t i = 0; i < ncch->segment_count; ++i) {
        const n3c_segment *s = &ncch->segments[i];
        uint64_t a = s->offset > offset ? s->offset : offset;
        uint64_t b = s->offset + s->length < end ? s->offset + s->length : end;
        if (a >= b) continue;
        if (n3c_aes_ctr_xor(ncch->keys[s->key], ncch->ctr[s->section], s->ctr_offset + (a - s->offset), data + (a - offset),
                            (size_t)(b - a)))
            return -1;
    }
    return 0;
}

static n3ds_status hash_range(const n3c_ncch *ncch, n3c_reader reader, void *context, bool decrypt, uint64_t offset,
                              uint64_t length, uint8_t digest[32], n3ds_error *error)
{
    enum { PIECE = 1 << 20 };
    uint8_t *buffer = malloc(PIECE);
    if (!buffer) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory checking hashes.");
    n3c_sha sha;
    n3c_sha_init(&sha);
    n3ds_status s = N3DS_OK;
    for (uint64_t done = 0; done < length && !s;) {
        size_t n = length - done < PIECE ? (size_t)(length - done) : PIECE;
        s = reader(context, offset + done, buffer, n, error);
        if (!s && decrypt && n3c_ncch_apply(ncch, offset + done, buffer, n)) s = n3c_fail(error, N3DS_ERR_IO, "AES failed.");
        if (!s) n3c_sha_update(&sha, buffer, n);
        done += n;
    }
    n3c_sha_final(&sha, digest);
    free(buffer);
    return s;
}

n3ds_status n3c_ncch_verify(const n3c_ncch *ncch, n3c_reader reader, void *context, bool decrypt, const char *what,
                            n3ds_error *error)
{
    const uint8_t *h = ncch->header;
    uint32_t mu = ncch->media_unit;
    uint8_t digest[32];
    n3ds_status s;
    static const char *const advice =
        "The keys file may have a wrong key for this game, or the file is damaged.";
    if (n3c_le32(h + H_EXHEADER_SIZE)) {
        if ((s = hash_range(ncch, reader, context, decrypt, N3C_NCCH_HEADER, 0x400, digest, error))) return s;
        if (memcmp(digest, h + H_EXHEADER_HASH, 32) != 0)
            return n3c_fail(error, N3DS_ERR_CORRUPT, "%s: the ExHeader doesn't match its hash. %s", what, advice);
    }
    uint64_t exefs = (uint64_t)n3c_le32(h + H_EXEFS) * mu, exefs_size = (uint64_t)n3c_le32(h + H_EXEFS + 4) * mu;
    if (exefs_size) {
        uint64_t hashed = (uint64_t)n3c_le32(h + H_EXEFS + 8) * mu;
        if (hashed) {
            if ((s = hash_range(ncch, reader, context, decrypt, exefs, hashed, digest, error))) return s;
            if (memcmp(digest, h + H_EXEFS_HASH, 32) != 0)
                return n3c_fail(error, N3DS_ERR_CORRUPT, "%s: the ExeFS header doesn't match its hash. %s", what, advice);
        }
        uint8_t table[0x200];
        if ((s = reader(context, exefs, table, sizeof table, error))) return s;
        if (decrypt && n3c_ncch_apply(ncch, exefs, table, sizeof table)) return n3c_fail(error, N3DS_ERR_IO, "AES failed.");
        for (int i = 0; i < 10; ++i) {
            const uint8_t *e = table + 16 * i;
            uint64_t off = n3c_le32(e + 8), size = n3c_le32(e + 12);
            if (!size) continue;
            if (0x200 + off + size > exefs_size)
                return n3c_fail(error, N3DS_ERR_CORRUPT, "%s: ExeFS file %d lies outside the ExeFS.", what, i);
            if ((s = hash_range(ncch, reader, context, decrypt, exefs + 0x200 + off, size, digest, error))) return s;
            if (memcmp(digest, table + 0xC0 + 0x20 * (9 - i), 32) != 0) {
                char name[9] = {0};
                memcpy(name, e, 8);
                return n3c_fail(error, N3DS_ERR_CORRUPT, "%s: ExeFS file \"%s\" doesn't match its hash. %s", what, name, advice);
            }
        }
    }
    uint64_t romfs = (uint64_t)n3c_le32(h + H_ROMFS) * mu, romfs_size = (uint64_t)n3c_le32(h + H_ROMFS + 4) * mu;
    uint64_t romfs_hashed = (uint64_t)n3c_le32(h + H_ROMFS + 8) * mu;
    if (romfs_size && romfs_hashed) {
        if ((s = hash_range(ncch, reader, context, decrypt, romfs, romfs_hashed, digest, error))) return s;
        if (memcmp(digest, h + H_ROMFS_HASH, 32) != 0)
            return n3c_fail(error, N3DS_ERR_CORRUPT, "%s: the RomFS doesn't match its hash. %s", what, advice);
    }
    return N3DS_OK;
}

void n3c_ncch_mark_decrypted(uint8_t header[N3C_NCCH_HEADER])
{
    header[H_FLAGS + 3] = 0;
    header[H_FLAGS + 7] = (uint8_t)((header[H_FLAGS + 7] & ~(0x01 | 0x20 | 0x04)) | 0x04);
}
