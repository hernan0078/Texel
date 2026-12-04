// SPDX-License-Identifier: GPL-3.0-or-later
// Synthetic 3DS games for tests, built with MADE-UP keys. Layouts follow
// 3dbrew (NCSD, NCCH, ExeFS, CIA, Ticket, Title metadata); the encrypted
// copies are made with the library's own inverse path (n3ds_encrypt_in_place)
// plus AES-CBC for .cia contents and the title key.
#include "n3ds_fixture.h"
#include "n3c_internal.h"

#include <stdlib.h>
#include <string.h>

#define MU 0x200u
// The title ID of the made-up game; tests may change it (an update or DLC .cia) with n3ds_fixture_set_program_id.
static uint64_t PROGRAM_ID = 0x0004000000ABC100ull;
void n3ds_fixture_set_program_id(uint64_t id) { PROGRAM_ID = id; }

// Every key name the decryptor reads. Values are SHA-256("texel made-up key: <name>")[0..16]: obviously not real.
static const char *const KEY_NAMES[] = {
    "generatorConstant", "slot0x2CKeyX", "slot0x25KeyX", "slot0x18KeyX", "slot0x1BKeyX", "slot0x3DKeyX",
    "common0", "common1", "common2", "common3", "common4", "common5",
};

static void made_up_key(const char *name, uint8_t out[16])
{
    char text[96];
    uint8_t digest[32];
    snprintf(text, sizeof text, "texel made-up key: %s", name);
    n3c_sha256(text, strlen(text), digest);
    memcpy(out, digest, 16);
}

int n3ds_fixture_keys(char *keys, size_t capacity)
{
    size_t used = 0;
#define EMIT(...) do { int w = snprintf(keys + used, capacity > used ? capacity - used : 0, __VA_ARGS__); if (w < 0 || (size_t)w >= capacity - used) return -1; used += (size_t)w; } while (0)
    EMIT("# Texel test keys: MADE UP, not real 3DS keys.\r\n:AES\r\n");
    for (size_t i = 0; i < sizeof KEY_NAMES / sizeof *KEY_NAMES; ++i) {
        uint8_t k[16];
        made_up_key(KEY_NAMES[i], k);
        EMIT("%s=", KEY_NAMES[i]);
        for (int b = 0; b < 16; ++b) EMIT("%02X", k[b]);
        EMIT("\r\n");
    }
    EMIT("nfcSecret0Phrase=0123456789\n\n:RSA\nslot0x99KeyX=00000000000000000000000000000000\n:ECC\nrootPublicXY=00\n");
#undef EMIT
    return 0;
}

typedef struct rng { uint64_t s; } rng;
static uint8_t next_byte(rng *r)
{
    r->s ^= r->s << 13;
    r->s ^= r->s >> 7;
    r->s ^= r->s << 17;
    return (uint8_t)(r->s >> 24);
}
static void fill(rng *r, uint8_t *p, size_t n) { for (size_t i = 0; i < n; ++i) p[i] = next_byte(r); }

// A decrypted NCCH: program (ExHeader, ExeFS, RomFS) or archive (RomFS only).
static uint8_t *build_ncch(bool program, uint16_t version, uint64_t partition_id, const char *title, size_t romfs_bytes,
                           uint64_t salt, size_t *out_size)
{
    rng r = {0x9E3779B97F4A7C15ull ^ salt};
    struct { const char *name; size_t size; } files[] = {{".code", 0x2345}, {"banner", 0x300}, {"icon", 0x36C0}, {"logo", 0x1F0}};
    size_t file_count = program ? 4 : 0;
    uint64_t exefs_units = 0;
    if (program) {
        uint64_t bytes = 0x200;
        for (size_t i = 0; i < file_count; ++i) bytes += n3c_align(files[i].size, MU);
        exefs_units = bytes / MU;
    }
    uint64_t romfs_units = n3c_align(romfs_bytes ? romfs_bytes : 300 * 1024, MU) / MU;
    uint64_t exefs_at = program ? (0x200 + 0x800) / MU : 0;
    uint64_t romfs_at = program ? n3c_align(exefs_at + exefs_units, 8) : 1; // RomFS aligned to 0x1000, as makerom does
    uint64_t units = romfs_at + romfs_units;
    size_t size = (size_t)(units * MU);
    uint8_t *n = calloc(1, size);
    if (!n) return NULL;
    uint8_t *h = n;
    fill(&r, h, 0x100); // "signature": its first 16 bytes are the KeyY
    memcpy(h + 0x100, "NCCH", 4);
    n3c_put_le32(h + 0x104, (uint32_t)units);
    n3c_put_le64(h + 0x108, partition_id);
    memcpy(h + 0x110, "01", 2);
    h[0x112] = (uint8_t)version;
    n3c_put_le64(h + 0x118, PROGRAM_ID);
    memcpy(h + 0x150, "CTR-P-TEXL", 10);
    uint8_t *flags = h + 0x188;
    flags[4] = 1;
    flags[5] = program ? 0x03 : 0x01;
    flags[7] = 0x04 | (program ? 0 : 0x02);
    if (program) {
        fill(&r, n + 0x200, 0x800);
        memcpy(n + 0x200, title, strlen(title) < 8 ? strlen(title) : 8);
        n3c_put_le32(h + 0x180, 0x400);
        n3c_sha256(n + 0x200, 0x400, h + 0x160);
        uint8_t *exefs = n + exefs_at * MU;
        uint32_t off = 0;
        for (size_t i = 0; i < file_count; ++i) {
            memcpy(exefs + 16 * i, files[i].name, strlen(files[i].name));
            n3c_put_le32(exefs + 16 * i + 8, off);
            n3c_put_le32(exefs + 16 * i + 12, (uint32_t)files[i].size);
            uint8_t *data = exefs + 0x200 + off;
            fill(&r, data, files[i].size);
            if (strcmp(files[i].name, "icon") == 0) {
                memset(data, 0, files[i].size);
                memcpy(data, "SMDH", 4);
                for (size_t c = 0; title[c] && c < 0x40; ++c) data[8 + 2 * c] = (uint8_t)title[c];
            }
            n3c_sha256(data, files[i].size, exefs + 0xC0 + 0x20 * (9 - i));
            off += (uint32_t)n3c_align(files[i].size, MU);
        }
        n3c_put_le32(h + 0x1A0, (uint32_t)exefs_at);
        n3c_put_le32(h + 0x1A4, (uint32_t)exefs_units);
        n3c_put_le32(h + 0x1A8, 1);
        n3c_sha256(exefs, MU, h + 0x1C0);
    }
    uint8_t *romfs = n + romfs_at * MU;
    fill(&r, romfs, (size_t)(romfs_units * MU));
    memcpy(romfs, "IVFC", 4);
    n3c_put_le32(h + 0x1B0, (uint32_t)romfs_at);
    n3c_put_le32(h + 0x1B4, (uint32_t)romfs_units);
    n3c_put_le32(h + 0x1B8, romfs_units >= 2 ? 2 : 1);
    n3c_sha256(romfs, (size_t)(romfs_units >= 2 ? 2 : 1) * MU, h + 0x1E0);
    *out_size = size;
    return n;
}

static int write_file(const char *path, const uint8_t *data, size_t size)
{
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    size_t w = fwrite(data, 1, size, f);
    return fclose(f) == 0 && w == size ? 0 : -1;
}

static uint8_t *read_file(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc(n > 0 ? (size_t)n : 1);
    if (data && fread(data, 1, (size_t)n, f) != (size_t)n) { free(data); data = NULL; }
    fclose(f);
    *size = (size_t)n;
    return data;
}

static n3ds_keys *fixture_keys(void)
{
    char text[8192];
    n3ds_keys *keys = NULL;
    if (n3ds_fixture_keys(text, sizeof text) || n3ds_keys_parse(text, strlen(text), &keys, NULL)) return NULL;
    return keys;
}

// Encrypts an NCCH or NCSD image held in memory, through a temporary file.
static int encrypt_image(const char *scratch, uint8_t *data, size_t size, uint8_t method, const uint8_t *seed)
{
    n3ds_keys *keys = fixture_keys();
    if (!keys || write_file(scratch, data, size)) { n3ds_keys_free(keys); return -1; }
    n3ds_error error;
    int bad = n3ds_encrypt_in_place(scratch, keys, method, seed, &error) != N3DS_OK;
    n3ds_keys_free(keys);
    size_t back_size = 0;
    uint8_t *back = bad ? NULL : read_file(scratch, &back_size);
    remove(scratch);
    if (!back || back_size != size) { free(back); return -1; }
    memcpy(data, back, size);
    free(back);
    return 0;
}

static int write_seeddb(const char *path, const uint8_t seed[16])
{
    uint8_t db[0x10 + 0x40] = {0};
    n3c_put_le32(db, 2);
    n3c_put_le64(db + 0x10, PROGRAM_ID ^ 0x100); // another title first
    memset(db + 0x18, 0x5A, 16);
    n3c_put_le64(db + 0x30, PROGRAM_ID);
    memcpy(db + 0x38, seed, 16);
    return write_file(path, db, sizeof db);
}

static uint8_t *build_ncsd(uint8_t *parts[3], size_t sizes[3], size_t *out_size)
{
    static const int slots[3] = {0, 1, 7};
    size_t total = 0x4000;
    for (int i = 0; i < 3; ++i) total += sizes[i];
    uint8_t *image = calloc(1, total);
    if (!image) return NULL;
    rng r = {42};
    fill(&r, image, 0x100);
    memcpy(image + 0x100, "NCSD", 4);
    n3c_put_le32(image + 0x104, (uint32_t)(total / MU));
    n3c_put_le64(image + 0x108, PROGRAM_ID);
    size_t at = 0x4000;
    for (int i = 0; i < 3; ++i) {
        n3c_put_le32(image + 0x120 + 8 * slots[i], (uint32_t)(at / MU));
        n3c_put_le32(image + 0x124 + 8 * slots[i], (uint32_t)(sizes[i] / MU));
        n3c_put_le64(image + 0x190 + 8 * slots[i], PROGRAM_ID | (uint64_t)slots[i] << 48);
        memcpy(image + at, parts[i], sizes[i]);
        at += sizes[i];
    }
    image[0x188 + 1] = 1;
    *out_size = total;
    return image;
}

// ---- CIA

#define CIA_CERT 0xA00
#define TICKET_SIZE 0x350
#define META_SIZE 0x3AC0

typedef struct cia_layout {
    size_t ticket, tmd, content, meta, total, tmd_size;
} cia_layout;

static void tmd_fix_hashes(uint8_t *tmd, unsigned count)
{
    uint8_t *body = tmd + 0x140;
    n3c_sha256(body + 0x9C4, (size_t)count * 0x30, body + 0xC4 + 4);
    n3c_sha256(body + 0xC4, 64 * 0x24, body + 0xA4);
}

// contents: NCCH images as they are inside the CIA after its AES-CBC layer (`inner`). Writes the CIA with the CBC layer
// when `title_key` is set, else in clear with the TMD saying so.
static uint8_t *build_cia(uint8_t *inner[2], size_t sizes[2], const uint8_t *title_key, const uint8_t encrypted_title_key[16],
                          unsigned common_index, size_t *out_size)
{
    cia_layout L;
    L.tmd_size = 0xB04 + 2 * 0x30;
    L.ticket = n3c_align(n3c_align(0x2020, 64) + CIA_CERT, 64);
    L.tmd = n3c_align(L.ticket + TICKET_SIZE, 64);
    L.content = n3c_align(L.tmd + L.tmd_size, 64);
    size_t content_size = sizes[0] + sizes[1];
    L.meta = n3c_align(L.content + content_size, 64);
    L.total = L.meta + META_SIZE;
    uint8_t *c = calloc(1, L.total);
    if (!c) return NULL;
    n3c_put_le32(c, 0x2020);
    n3c_put_le32(c + 0x08, CIA_CERT);
    n3c_put_le32(c + 0x0C, TICKET_SIZE);
    n3c_put_le32(c + 0x10, (uint32_t)L.tmd_size);
    n3c_put_le32(c + 0x14, META_SIZE);
    n3c_put_le64(c + 0x18, content_size);
    c[0x20] = 0xC0; // contents 0 and 1
    rng r = {7};
    fill(&r, c + n3c_align(0x2020, 64), CIA_CERT);
    // Ticket
    uint8_t *t = c + L.ticket;
    n3c_put_be32(t, 0x00010004);
    fill(&r, t + 4, 0x100);
    uint8_t *tb = t + 0x140;
    memcpy(tb, "Root-CA00000003-XS0000000c", 26);
    tb[0x3C + 0x40] = 1; // version
    memcpy(tb + 0x7F, encrypted_title_key, 16);
    n3c_put_be64(tb + 0x90, 0x0004000012345678ull);
    n3c_put_be64(tb + 0x9C, PROGRAM_ID);
    tb[0xB1] = (uint8_t)common_index;
    // TMD
    uint8_t *m = c + L.tmd;
    n3c_put_be32(m, 0x00010004);
    fill(&r, m + 4, 0x100);
    uint8_t *mb = m + 0x140;
    memcpy(mb, "Root-CA00000003-CP0000000b", 26);
    mb[0x40] = 1;
    n3c_put_be64(mb + 0x4C, PROGRAM_ID);
    n3c_put_be16(mb + 0x9E, 2);
    n3c_put_be16(mb + 0xC4 + 2, 2); // content info record 0: 2 chunks
    size_t at = L.content;
    for (unsigned i = 0; i < 2; ++i) {
        uint8_t *rec = mb + 0x9C4 + 0x30 * i;
        n3c_put_be32(rec, 0x100 + i);
        n3c_put_be16(rec + 4, (uint16_t)i);
        n3c_put_be16(rec + 6, title_key ? 1 : 0);
        n3c_put_be64(rec + 8, sizes[i]);
        n3c_sha256(inner[i], sizes[i], rec + 0x10);
        memcpy(c + at, inner[i], sizes[i]);
        if (title_key) {
            uint8_t iv[16] = {0};
            n3c_put_be16(iv, (uint16_t)i);
            if (n3c_aes_cbc(true, title_key, iv, c + at, c + at, sizes[i])) { free(c); return NULL; }
        }
        at += sizes[i];
    }
    tmd_fix_hashes(m, 2);
    fill(&r, c + L.meta, META_SIZE);
    *out_size = L.total;
    return c;
}

int n3ds_fixture_make(int kind, const char *encrypted_path, const char *plain_path, const char *cxi_path,
                      uint8_t method, uint16_t version, const uint8_t *seed, const char *seeddb_path,
                      const char *title, size_t romfs_bytes)
{
    if (!encrypted_path || !title) return -1;
    char scratch[1100];
    snprintf(scratch, sizeof scratch, "%s.fixture-tmp", encrypted_path);
    uint8_t *parts[3] = {0};
    size_t sizes[3] = {0};
    int result = -1;
    uint8_t *plain = NULL, *encrypted = NULL;
    size_t plain_size = 0, encrypted_size = 0;
    parts[0] = build_ncch(true, version, PROGRAM_ID, title, romfs_bytes, 1, &sizes[0]);
    parts[1] = build_ncch(false, version, PROGRAM_ID | 1ull << 48, title, 96 * 1024, 2, &sizes[1]);
    parts[2] = build_ncch(false, version, PROGRAM_ID | 7ull << 48, title, 64 * 1024, 3, &sizes[2]);
    if (!parts[0] || !parts[1] || !parts[2]) goto done;
    if (seed) { // a decrypted seed game keeps its seed check hash
        for (int i = 0; i < 3; ++i) {
            uint8_t check[24], digest[32];
            memcpy(check, seed, 16);
            memcpy(check + 16, parts[i] + 0x118, 8);
            n3c_sha256(check, sizeof check, digest);
            memcpy(parts[i] + 0x114, digest, 4);
        }
    }
    if (seeddb_path && seed && write_seeddb(seeddb_path, seed)) goto done;

    if (kind == N3DS_FIXTURE_CCI || kind == N3DS_FIXTURE_CXI) {
        if (kind == N3DS_FIXTURE_CCI) plain = build_ncsd(parts, sizes, &plain_size);
        else { plain = malloc(sizes[0]); if (plain) memcpy(plain, parts[0], sizes[0]); plain_size = sizes[0]; }
        if (!plain) goto done;
        encrypted = malloc(plain_size);
        if (!encrypted) goto done;
        memcpy(encrypted, plain, plain_size);
        encrypted_size = plain_size;
        if (encrypt_image(scratch, encrypted, encrypted_size, method, seed)) goto done;
        if (plain_path && write_file(plain_path, plain, plain_size)) goto done;
        if (cxi_path && write_file(cxi_path, parts[0], sizes[0])) goto done;
    } else if (kind == N3DS_FIXTURE_CIA) {
        uint8_t *inner[2] = {NULL, NULL};
        for (int i = 0; i < 2; ++i) {
            inner[i] = malloc(sizes[i]);
            if (!inner[i]) { free(inner[0]); goto done; }
            memcpy(inner[i], parts[i], sizes[i]);
            if (encrypt_image(scratch, inner[i], sizes[i], method, seed)) { free(inner[0]); free(inner[1]); goto done; }
        }
        n3ds_keys *keys = fixture_keys();
        uint8_t title_key[16], encrypted_key[16], common_key[16], iv[16] = {0};
        made_up_key("a title key", title_key);
        unsigned common_index = 1;
        n3c_scramble(n3ds_keys_get(keys, "slot0x3DKeyX"), n3ds_keys_get(keys, "common1"), n3ds_keys_get(keys, "generatorConstant"),
                     common_key);
        n3ds_keys_free(keys);
        n3c_put_be64(iv, PROGRAM_ID);
        n3c_aes_cbc(true, common_key, iv, title_key, encrypted_key, 16);
        encrypted = build_cia(inner, sizes, title_key, encrypted_key, common_index, &encrypted_size);
        free(inner[0]);
        free(inner[1]);
        // The expected result: contents in clear, TMD flags cleared, hashes of the clear contents.
        plain = build_cia(parts, sizes, NULL, encrypted_key, common_index, &plain_size);
        if (!encrypted || !plain) goto done;
        if (plain_path && write_file(plain_path, plain, plain_size)) goto done;
        if (cxi_path && write_file(cxi_path, parts[0], sizes[0])) goto done;
    } else {
        goto done;
    }
    if (write_file(encrypted_path, encrypted, encrypted_size)) goto done;
    result = 0;
done:
    for (int i = 0; i < 3; ++i) free(parts[i]);
    free(plain);
    free(encrypted);
    return result;
}
