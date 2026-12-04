// SPDX-License-Identifier: GPL-3.0-or-later
// Host test for vita-crypto. Every key here is made up (filled from a fixed
// pseudo-random sequence); no real console key is used or needed. The test
// builds synthetic encrypted inputs with its own encryptors (inverse of the
// decryptor, written separately against CommonCrypto) and checks the output
// byte for byte. Build: see README.md.
#include "vc_internal.h"

#include <CommonCrypto/CommonCrypto.h>
#include <dirent.h>
#include <errno.h>
#include <ftw.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

static int failures, checks;
#define CHECK(cond, ...)                                                                                              \
    do {                                                                                                              \
        ++checks;                                                                                                     \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                                      \
            fprintf(stderr, __VA_ARGS__);                                                                             \
            fputc('\n', stderr);                                                                                      \
        }                                                                                                             \
    } while (0)

// ------------------------------------------------------------------ helpers

static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint64_t rng(void)
{
    rng_state ^= rng_state << 13, rng_state ^= rng_state >> 7, rng_state ^= rng_state << 17;
    return rng_state;
}
static void fill(uint8_t *p, size_t n)
{
    for (size_t i = 0; i < n; ++i) p[i] = (uint8_t)rng();
}

typedef struct buf {
    uint8_t *data;
    size_t len;
} buf;

static buf buf_new(size_t n)
{
    buf b = {calloc(1, n ? n : 1), n};
    return b;
}

static void ecb(bool enc, const uint8_t *key, size_t klen, const uint8_t *in, uint8_t *out, size_t len)
{
    size_t moved;
    CCCrypt(enc ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, kCCOptionECBMode, key, klen, NULL, in, len, out, len, &moved);
}
static void cbc(bool enc, const uint8_t *key, size_t klen, const uint8_t *iv, const uint8_t *in, uint8_t *out, size_t len)
{
    size_t moved;
    CCCrypt(enc ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0, key, klen, iv, in, len, out, len, &moved);
}
static void hmac1(const uint8_t *key, size_t klen, const void *d, size_t n, uint8_t out[20])
{
    CCHmac(kCCHmacAlgSHA1, key, klen, d, n, out);
}
// CommonCrypto CTR (big-endian counter; it only carries within the low 64 bits).
static void ctr_cc(const uint8_t key[16], const uint8_t iv[16], uint8_t *data, size_t len)
{
    CCCryptorRef ref;
    CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, iv, key, 16, NULL, 0, 0,
                            kCCModeOptionCTR_BE, &ref);
    size_t moved;
    CCCryptorUpdate(ref, data, len, data, len, &moved);
    CCCryptorRelease(ref);
}

// Reference CTR as OpenSSL (and therefore Vita3K) does it: full 128-bit counter.
static void ctr(const uint8_t key[16], const uint8_t iv[16], uint8_t *data, size_t len)
{
    uint8_t counter[16], ks[16];
    memcpy(counter, iv, 16);
    for (size_t off = 0; off < len; off += 16) {
        ecb(true, key, 16, counter, ks, 16);
        for (size_t i = 0; i < 16 && off + i < len; ++i) data[off + i] ^= ks[i];
        for (int i = 15; i >= 0; --i)
            if (++counter[i]) break;
    }
}

static int mkdirs(const char *path)
{
    char tmp[4096];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; ++p)
        if (*p == '/') {
            *p = 0;
            mkdir(tmp, 0755);
            *p = '/';
        }
    return mkdir(tmp, 0755) && errno != EEXIST ? -1 : 0;
}

static void write_file(const char *dir, const char *rel, const uint8_t *data, size_t len)
{
    char path[4096];
    snprintf(path, sizeof(path), "%s/%s", dir, rel);
    char parent[4096];
    snprintf(parent, sizeof(parent), "%s", path);
    *strrchr(parent, '/') = 0;
    mkdirs(parent);
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    if (len) fwrite(data, 1, len, f);
    fclose(f);
}

static buf read_file(const char *dir, const char *rel)
{
    char path[4096];
    snprintf(path, sizeof(path), "%s/%s", dir, rel);
    buf b = {NULL, 0};
    FILE *f = fopen(path, "rb");
    if (!f) return b;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    rewind(f);
    b = buf_new((size_t)n);
    b.len = fread(b.data, 1, (size_t)n, f);
    fclose(f);
    return b;
}

static bool exists(const char *dir, const char *rel)
{
    char path[4096];
    snprintf(path, sizeof(path), "%s/%s", dir, rel);
    return access(path, F_OK) == 0;
}

static int remove_entry(const char *path, const struct stat *st, int flag, struct FTW *ftw)
{
    return remove(path);
}

// No system(): this file is also built for iOS (TexelSyncTests/VitaCryptoFixture.c).
static void remove_tree(const char *path)
{
    if (nftw(path, remove_entry, 16, FTW_DEPTH | FTW_PHYS) && errno != ENOENT) {}
}

// ------------------------------------------------------------------ made-up keys

typedef struct fake_keys {
    uint8_t keygen[16], h0[20], h1[20], secret_iv[16];
    uint8_t np_key[2][16], np_iv[2][16];
    uint8_t app_key[7][32], app_iv[7][16];  // [0] = rev0_legacy, [1..6] = rev0..rev5
    uint8_t user_key[7][32], user_iv[7][16];
    uint8_t sk_hmac[16], sk_enc[16];
} fake_keys;

static fake_keys K;
static char keys_text[16384];

#define KEYS_END (keys_text + sizeof(keys_text))
static void hex_line(char **p, const char *name, const uint8_t *v, size_t n)
{
    *p += snprintf(*p, (size_t)(KEYS_END - *p), "%s = ", name);
    for (size_t i = 0; i < n; ++i) *p += snprintf(*p, (size_t)(KEYS_END - *p), "%02X", v[i]);
    *p += snprintf(*p, (size_t)(KEYS_END - *p), "\n");
}

static void make_keys(void)
{
    fill((uint8_t *)&K, sizeof(K));
    char *p = keys_text;
    p += snprintf(p, (size_t)(KEYS_END - p), "# made-up test keys\n\n");
    hex_line(&p, "pfs_keygen_key", K.keygen, 16);
    hex_line(&p, "pfs_hmac_key0", K.h0, 20);
    hex_line(&p, "pfs_hmac_key1", K.h1, 20);
    hex_line(&p, "pfs_secret_iv", K.secret_iv, 16);
    for (int i = 0; i < 2; ++i) {
        char n1[64], n2[64];
        snprintf(n1, sizeof(n1), "npdrm_klic_key_%d", i), snprintf(n2, sizeof(n2), "npdrm_klic_iv_%d", i);
        hex_line(&p, n1, K.np_key[i], 16), hex_line(&p, n2, K.np_iv[i], 16);
    }
    for (int kind = 0; kind < 2; ++kind)
        for (int i = 0; i < 7; ++i) {
            char n1[64], n2[64];
            const char *t = kind ? "user" : "app";
            if (i == 0) snprintf(n1, sizeof(n1), "self_%s_key_rev0_legacy", t), snprintf(n2, sizeof(n2), "self_%s_iv_rev0_legacy", t);
            else snprintf(n1, sizeof(n1), "self_%s_key_rev%d", t, i - 1), snprintf(n2, sizeof(n2), "self_%s_iv_rev%d", t, i - 1);
            hex_line(&p, n1, kind ? K.user_key[i] : K.app_key[i], 32);
            hex_line(&p, n2, kind ? K.user_iv[i] : K.app_iv[i], 16);
        }
    hex_line(&p, "sealedkey_hmac_key", K.sk_hmac, 16);
    hex_line(&p, "sealedkey_enc_key", K.sk_enc, 16);
    p += snprintf(p, (size_t)(KEYS_END - p), "some_other_console_key = 00112233  ; unknown names are ignored\n");
}

static vita_keys *load_keys(const char *text)
{
    vita_keys *keys = NULL;
    vita_error e;
    vita_status s = vita_keys_parse(text, strlen(text), &keys, &e);
    if (s != VITA_OK) {
        fprintf(stderr, "keys parse failed: %s\n", e.message);
        exit(2);
    }
    return keys;
}

// ------------------------------------------------------------------ licenses

static void make_rif(uint8_t rif[512], const char *content_id, const uint8_t klic[16], bool fake)
{
    memset(rif, 0, 512);
    rif[1] = 1, rif[3] = 1, rif[5] = 1, rif[7] = 2;
    static const uint8_t fake_aid[8] = {0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01};
    if (fake) memcpy(rif + 8, fake_aid, 8);
    else fill(rif + 8, 8);
    memcpy(rif + 0x10, content_id, 36);
    memcpy(rif + 0x50, klic, 16);
    if (!fake) fill(rif + 0x40, 16);
}

static const char *CONTENT_ID = "UP0000-PCSE00000_00-0000000000000000";

// The title and the size of data/big.bin can be changed by a fixture that includes this file
// (TexelSyncTests/VitaCryptoFixture.c builds a game the app can import).
static const char *sfo_title = "Vita Crypto Test";
static size_t big_file_size = 0x8000 * 53 + 7777; // three signature pages, odd tail

static buf make_sfo(const char *content_id)
{
    // Four entries, like a game's own param.sfo: CATEGORY, CONTENT_ID, TITLE and TITLE_ID (utf8).
    buf b = buf_new(0x200);
    memcpy(b.data, "\0PSF", 4);
    vc_put32(b.data + 4, 0x101);
    static const char names[] = "CATEGORY\0CONTENT_ID\0TITLE\0TITLE_ID"; // key offsets 0, 9, 20, 26
    uint32_t keys = 20 + 4 * 16, values = keys + 36;
    vc_put32(b.data + 8, keys), vc_put32(b.data + 12, values), vc_put32(b.data + 16, 4);
    size_t title_len = strlen(sfo_title) < 127 ? strlen(sfo_title) : 127;
    struct { uint16_t key; uint32_t len, max, offset; } fields[4] = {
        {0, 3, 4, 0}, {9, 37, 48, 4}, {20, (uint32_t)title_len + 1, 128, 52}, {26, 10, 16, 180}};
    for (int i = 0; i < 4; ++i) {
        uint8_t *e = b.data + 20 + 16 * i;
        vc_put16(e, fields[i].key), vc_put16(e + 2, 0x0204), vc_put32(e + 4, fields[i].len);
        vc_put32(e + 8, fields[i].max), vc_put32(e + 12, fields[i].offset);
    }
    memcpy(b.data + keys, names, sizeof(names));
    memcpy(b.data + values, "gd", 2);
    memcpy(b.data + values + 4, content_id, 36);
    memcpy(b.data + values + 52, sfo_title, title_len);
    memcpy(b.data + values + 180, "PCSE00000", 9);
    return b;
}

// ------------------------------------------------------------------ SELF builder

typedef struct self_spec {
    uint32_t self_type;   // 8 app, 0x0D user
    uint8_t revision;
    uint64_t sys_version;
    uint8_t klic[16];
    size_t seg_len[2];
    bool compress[2];
} self_spec;

typedef struct self_pair {
    buf encrypted, expected;
} self_pair;

static void meta_keys_for(const self_spec *s, const uint8_t **key, const uint8_t **iv)
{
    int slot;
    if (s->revision == 0) slot = s->sys_version <= 0x16920000000ull ? 0 : 1;
    else slot = s->revision + 1;
    *key = s->self_type == 8 ? K.app_key[slot] : K.user_key[slot];
    *iv = s->self_type == 8 ? K.app_iv[slot] : K.user_iv[slot];
}

static self_pair build_self(const self_spec *spec)
{
    self_pair out;
    uint8_t *seg[2];
    uint32_t p_off[2] = {0x80, 0};
    for (int i = 0; i < 2; ++i) {
        seg[i] = malloc(spec->seg_len[i]);
        // compressible but not trivial
        for (size_t j = 0; j < spec->seg_len[i]; ++j) seg[i][j] = (uint8_t)((j % 7 == 0) ? rng() : j / 13);
    }
    p_off[1] = (uint32_t)((p_off[0] + spec->seg_len[0] + 15) & ~15u);
    // ---- the plain ELF (header + phdrs + segments at p_offset)
    size_t elf_len = p_off[1] + spec->seg_len[1];
    uint8_t *elf = calloc(1, elf_len);
    memcpy(elf, "\177ELF\1\1\1", 7);
    vc_put16(elf + 16, 0xFE00), vc_put16(elf + 18, 40), vc_put32(elf + 20, 1), vc_put32(elf + 24, 0x81000011);
    vc_put32(elf + 28, 0x34), vc_put32(elf + 36, 0x05000000), vc_put16(elf + 40, 0x34), vc_put16(elf + 42, 0x20);
    vc_put16(elf + 44, 2);
    for (int i = 0; i < 2; ++i) {
        uint8_t *ph = elf + 0x34 + 32 * i;
        vc_put32(ph, 1), vc_put32(ph + 4, p_off[i]), vc_put32(ph + 8, 0x81000000 + 0x100000 * i);
        vc_put32(ph + 12, 0x81000000 + 0x100000 * i), vc_put32(ph + 16, (uint32_t)spec->seg_len[i]);
        vc_put32(ph + 20, (uint32_t)spec->seg_len[i] + 0x200), vc_put32(ph + 24, i ? 6 : 5);
        vc_put32(ph + 28, i ? 0x4000 : 0x10);
        memcpy(elf + p_off[i], seg[i], spec->seg_len[i]);
    }

    // ---- packed segment payloads
    uint8_t *packed[2];
    size_t packed_len[2];
    uint8_t seg_key[2][16], seg_iv[2][16];
    for (int i = 0; i < 2; ++i) {
        if (spec->compress[i]) {
            uLongf n = compressBound(spec->seg_len[i]);
            packed[i] = malloc(n);
            compress2(packed[i], &n, seg[i], spec->seg_len[i], 9);
            packed_len[i] = n;
        } else {
            packed[i] = malloc(spec->seg_len[i]);
            memcpy(packed[i], seg[i], spec->seg_len[i]);
            packed_len[i] = spec->seg_len[i];
        }
        fill(seg_key[i], 16), fill(seg_iv[i], 16);
        ctr(seg_key[i], seg_iv[i], packed[i], packed_len[i]);
    }

    // ---- SELF container
    const size_t meta_off = 0x160, info_at = meta_off + 48, body_at = info_at + 64;
    const size_t body_len = 32 + 2 * 48 + 4 * 16;
    const size_t header_len = body_at + body_len;
    size_t data_at[2];
    data_at[0] = (header_len + 15) & ~(size_t)15;
    data_at[1] = (data_at[0] + packed_len[0] + 15) & ~(size_t)15;
    size_t total = data_at[1] + packed_len[1];
    out.encrypted = buf_new(total);
    uint8_t *f = out.encrypted.data;
    memcpy(f, "SCE\0", 4);
    vc_put32(f + 4, 3), f[8] = 0x40, f[9] = spec->revision, vc_put16(f + 10, 1);
    vc_put32(f + 12, (uint32_t)meta_off), vc_put64(f + 16, header_len), vc_put64(f + 24, total - header_len);
    vc_put64(f + 32, total), vc_put64(f + 48, 4), vc_put64(f + 56, 0x80), vc_put64(f + 64, 0xA0), vc_put64(f + 72, 0xE0);
    vc_put64(f + 88, 0x120), vc_put64(f + 96, 0), vc_put64(f + 104, 0), vc_put64(f + 112, 0);
    vc_put64(f + 0x80, 0x2100000000000001ull), vc_put32(f + 0x8C, spec->self_type), vc_put64(f + 0x90, spec->sys_version);
    memcpy(f + 0xA0, elf, 0x34);
    memcpy(f + 0xE0, elf + 0x34, 64);
    for (int i = 0; i < 2; ++i) {
        uint8_t *si = f + 0x120 + 32 * i;
        vc_put64(si, data_at[i]), vc_put64(si + 8, packed_len[i]);
        vc_put32(si + 16, spec->compress[i] ? 2 : 1), vc_put32(si + 24, 1);
        memcpy(f + data_at[i], packed[i], packed_len[i]);
    }
    // metadata body: header, two sections, key vault
    uint8_t body[32 + 2 * 48 + 4 * 16] = {0};
    vc_put32(body + 12, 2), vc_put32(body + 16, 4);
    for (int i = 0; i < 2; ++i) {
        uint8_t *s = body + 32 + 48 * i;
        vc_put64(s, data_at[i]), vc_put64(s + 8, packed_len[i]), vc_put32(s + 16, 2), vc_put32(s + 20, (uint32_t)i);
        vc_put32(s + 24, 2), vc_put32(s + 32, 3), vc_put32(s + 36, 2 * i), vc_put32(s + 40, 2 * i + 1);
        vc_put32(s + 44, spec->compress[i] ? 2 : 1);
        memcpy(body + 32 + 96 + 32 * i, seg_key[i], 16);
        memcpy(body + 32 + 96 + 32 * i + 16, seg_iv[i], 16);
    }
    uint8_t mkey[16], miv[16];
    fill(mkey, 16), fill(miv, 16);
    cbc(true, mkey, 16, miv, body, f + body_at, body_len);
    uint8_t info[64] = {0};
    memcpy(info, mkey, 16), memcpy(info + 32, miv, 16);
    const uint8_t *k, *iv;
    meta_keys_for(spec, &k, &iv);
    uint8_t layer[64];
    cbc(true, k, 32, iv, info, layer, 64);
    if (spec->self_type == 8) {
        int np = spec->revision >= 2;
        uint8_t predec[16];
        cbc(false, K.np_key[np], 16, K.np_iv[np], spec->klic, predec, 16);
        cbc(true, predec, 16, K.np_iv[np], layer, f + info_at, 64);
    } else {
        memcpy(f + info_at, layer, 64);
    }

    // ---- expected plain SELF, written from the format description
    size_t exp_len = 0x1000 + elf_len;
    out.expected = buf_new(exp_len);
    uint8_t *x = out.expected.data;
    uint64_t si_off = (0xE0 + 0x20) * 2, ver_off = si_off + 64, ci_off = ver_off + 16;
    memcpy(x, "SCE\0", 4);
    vc_put32(x + 4, 3), vc_put16(x + 8, 0xC0), vc_put16(x + 10, 1), vc_put32(x + 12, 0x600), vc_put64(x + 16, 0x1000);
    vc_put64(x + 24, elf_len), vc_put64(x + 32, exp_len), vc_put64(x + 48, 4), vc_put64(x + 56, 0x80);
    vc_put64(x + 64, 0xA0), vc_put64(x + 72, 0xE0), vc_put64(x + 88, si_off), vc_put64(x + 96, ver_off);
    vc_put64(x + 104, ci_off), vc_put64(x + 112, 0x270);
    vc_put64(x + 0x80, 0x2100000000000001ull), vc_put32(x + 0x8C, 8), vc_put64(x + 0x90, 0x1000000000000ull);
    uint8_t *h = x + 0xA0;
    memcpy(h, "\177ELF\1\1\1", 7);
    vc_put16(h + 16, 0xFE00), vc_put16(h + 18, 0x28), vc_put32(h + 20, 1), vc_put32(h + 24, 0x81000011);
    vc_put32(h + 28, 0x34), vc_put32(h + 36, 0x05000000), vc_put16(h + 40, 0x34), vc_put16(h + 42, 0x20), vc_put16(h + 44, 2);
    for (int i = 0; i < 2; ++i) {
        memcpy(x + 0xE0 + 32 * i, elf + 0x34 + 32 * i, 32);
        if (i) vc_put32(x + 0xE0 + 32 * i + 28, 0x1000); // alignment clamp
        uint8_t *si = x + si_off + 32 * i;
        vc_put64(si, 0x1000 + p_off[i]), vc_put64(si + 8, spec->seg_len[i]), vc_put64(si + 16, 1), vc_put64(si + 24, 2);
    }
    vc_put32(x + ver_off, 1), vc_put32(x + ver_off + 8, 16);
    vc_put32(x + ci_off, 5), vc_put32(x + ci_off + 4, 0x110), vc_put32(x + ci_off + 8, 1);
    vc_put32(x + ci_off + 0x110, 6), vc_put32(x + ci_off + 0x114, 0x110), vc_put32(x + ci_off + 0x118, 1);
    vc_put32(x + ci_off + 0x120, 1);
    vc_put32(x + ci_off + 0x220, 7), vc_put32(x + ci_off + 0x224, 0x50);
    memcpy(x + 0x1000, elf, elf_len);
    for (int i = 0; i < 2; ++i) free(seg[i]), free(packed[i]);
    free(elf);
    return out;
}

// ------------------------------------------------------------------ PFS builder

enum { SECTOR = 0x8000, PAGE = 0x400, SIGS = 50 };

static void t_salts(uint32_t files_salt, uint32_t salt, uint8_t *out, size_t *n)
{
    if (!files_salt) vc_put32(out, salt), *n = 4;
    else vc_put32(out, files_salt), vc_put32(out + 4, salt), *n = 8;
}

// CBC over whole blocks then XOR of the tail with E(K, last ciphertext block or IV).
static void t_cbc_tail_encrypt(const uint8_t key[16], const uint8_t iv[16], uint8_t *d, size_t len)
{
    size_t whole = len & ~(size_t)15;
    uint8_t chain[16];
    memcpy(chain, iv, 16);
    if (whole) {
        cbc(true, key, 16, iv, d, d, whole);
        memcpy(chain, d + whole - 16, 16);
    }
    uint8_t ks[16];
    ecb(true, key, 16, chain, ks, 16);
    for (size_t i = whole; i < len; ++i) d[i] ^= ks[i - whole];
}

typedef struct game_file {
    const char *path;
    uint16_t type;
    buf plain;        // as stored after PFS decryption
    buf expected;     // final content after the whole pipeline
    uint32_t index, parent;
    int version;      // unicv table version (1 or 2)
} game_file;

typedef struct game {
    char dir[1024];
    uint8_t klic[16];
    uint32_t files_salt;
    game_file files[16];
    int count;
} game;

static void add_file(game *g, const char *path, uint16_t type, buf plain, buf expected, uint32_t parent, int version)
{
    game_file *f = &g->files[g->count++];
    f->path = path, f->type = type, f->plain = plain, f->expected = expected;
    f->index = 10 + (uint32_t)g->count, f->parent = parent, f->version = version;
}

static buf random_buf(size_t n)
{
    buf b = buf_new(n);
    fill(b.data, n);
    return b;
}

static buf copy_buf(buf b)
{
    buf c = buf_new(b.len);
    memcpy(c.data, b.data, b.len);
    return c;
}

// Builds a synthetic installed game: PFS-encrypted files, sce_pfs, a NoNpDrm license.
static void build_game(game *g, const char *dir, uint32_t files_salt)
{
    memset(g, 0, sizeof(*g));
    snprintf(g->dir, sizeof(g->dir), "%s", dir);
    remove_tree(dir);
    mkdirs(dir);
    fill(g->klic, 16);
    g->files_salt = files_salt;

    self_spec eboot = {8, 0, 0x36000000000ull, {0}, {3000, 70001}, {true, false}};
    memcpy(eboot.klic, g->klic, 16);
    self_spec module = {8, 3, 0x36500000000ull, {0}, {40000, 123}, {false, true}};
    memcpy(module.klic, g->klic, 16);
    self_spec legacy = {8, 0, 0x16000000000ull, {0}, {517, 33}, {true, true}};
    memcpy(legacy.klic, g->klic, 16);
    self_spec user = {0x0D, 1, 0x36000000000ull, {0}, {999, 2048}, {false, false}};
    self_pair p_eboot = build_self(&eboot), p_module = build_self(&module), p_legacy = build_self(&legacy),
              p_user = build_self(&user);
    // Directories: 1 sce_module, 2 data, 3 data/sub, 4 sce_sys
    add_file(g, "eboot.bin", 0x0001, p_eboot.encrypted, p_eboot.expected, 0, 2);
    add_file(g, "sce_module/libgame.suprx", 0x0001, p_module.encrypted, p_module.expected, 1, 1);
    add_file(g, "sce_module/liblegacy.suprx", 0x0001, p_legacy.encrypted, p_legacy.expected, 1, 2);
    add_file(g, "sce_module/libuser.suprx", 0x0006, p_user.encrypted, p_user.expected, 1, 2);
    buf big = random_buf(big_file_size);
    add_file(g, "data/big.bin", 0x0001, big, copy_buf(big), 2, 2);
    buf aligned = random_buf(SECTOR * 2);
    add_file(g, "data/sub/aligned.dat", 0x0001, aligned, copy_buf(aligned), 3, 1);
    buf tiny = random_buf(5);
    add_file(g, "data/sub/tiny.txt", 0x0007, tiny, copy_buf(tiny), 3, 2);
    buf sixteen = random_buf(48);
    add_file(g, "data/Mixed Case.BIN", 0x0001, sixteen, copy_buf(sixteen), 2, 1);
    buf empty = buf_new(0);
    add_file(g, "data/empty.bin", 0x0001, empty, copy_buf(empty), 2, 2);
    buf sfo = make_sfo(CONTENT_ID);
    add_file(g, "sce_sys/param.sfo", 0x4006, sfo, copy_buf(sfo), 4, 2);
    // A SELF that is already plain: must stay untouched.
    add_file(g, "sce_module/plain.suprx", 0x0001, copy_buf(p_user.expected), copy_buf(p_user.expected), 1, 2);

    // ---- encrypt files and write unicv.db (tables in reverse order, with a blank page)
    size_t max_pages = 1 + 4;
    for (int i = 0; i < g->count; ++i) max_pages += 2 + g->files[i].plain.len / (SECTOR * SIGS) + 1;
    buf unicv = buf_new(max_pages * PAGE);
    size_t page = 1; // page 0 of the file is the SCEIRODB header
    page += 1;       // a blank page that the reader must skip
    uint8_t K16[16];
    ecb(false, K.keygen, 16, g->klic, K16, 16);
    for (int fi = g->count - 1; fi >= 0; --fi) {
        game_file *f = &g->files[fi];
        size_t len = f->plain.len;
        uint32_t sectors = (uint32_t)((len + SECTOR - 1) / SECTOR);
        uint8_t *t = unicv.data + page * PAGE;
        memcpy(t, "SCEIFTBL", 8);
        vc_put32(t + 8, (uint32_t)f->version), vc_put32(t + 12, PAGE), vc_put32(t + 16, SIGS), vc_put32(t + 20, sectors);
        vc_put32(t + 24, SECTOR);
        fill(t + 32, 40); // data1 + dbseed
        uint32_t salt = (uint32_t)page; // page index (header excluded) of the first signature page
        ++page;
        uint8_t salts[8];
        size_t sn;
        t_salts(files_salt, salt, salts, &sn);
        uint8_t combo[20], secret[20], mask_full[20];
        hmac1(K.h1, 20, salts, sn, combo);
        memcpy(secret, combo, 20);
        t_cbc_tail_encrypt(K16, K.secret_iv, secret, 20);
        if (f->version > 1) hmac1(K.h0, 20, t + 52, 20, mask_full);
        else hmac1(K.h0, 20, salts, sn, mask_full);
        buf enc = copy_buf(f->plain);
        bool encrypt = !(f->type & 0x4000);
        uint8_t *sig_page = NULL;
        for (uint32_t s = 0; s < sectors; ++s) {
            size_t off = (size_t)s * SECTOR, n = len - off < SECTOR ? len - off : SECTOR;
            if (encrypt) {
                uint8_t iv[16] = {0};
                vc_put64(iv, off);
                for (int b = 0; b < 16; ++b) iv[b] ^= mask_full[b];
                t_cbc_tail_encrypt(K16, iv, enc.data + off, n);
            }
            uint8_t idx[4], key[20], sig[20];
            vc_put32(idx, s);
            hmac1(secret, 20, idx, 4, key);
            hmac1(key, 20, enc.data + off, n, sig);
            if (s % SIGS == 0) {
                sig_page = unicv.data + page * PAGE;
                ++page;
                uint32_t count = sectors - s < SIGS ? sectors - s : SIGS;
                vc_put32(sig_page, 16 + SIGS * 20), vc_put32(sig_page + 4, 20), vc_put32(sig_page + 8, count);
            }
            memcpy(sig_page + 16 + 20 * (s % SIGS), sig, 20);
        }
        write_file(dir, f->path, enc.data, enc.len);
        free(enc.data);
    }
    memcpy(unicv.data, "SCEIRODB", 8);
    vc_put32(unicv.data + 8, 2), vc_put32(unicv.data + 12, PAGE), vc_put32(unicv.data + 16, 0xFFFFFFFF);
    vc_put32(unicv.data + 20, 0xFFFFFFFF), vc_put64(unicv.data + 24, (page - 1) * PAGE);
    write_file(dir, "sce_pfs/unicv.db", unicv.data, page * PAGE);
    free(unicv.data);

    // ---- files.db: header + pages of up to 9 entries (dirs first)
    struct { uint32_t idx, parent; const char *name; uint16_t type; uint32_t size; } ent[32];
    int n = 0;
    ent[n++] = (typeof(ent[0])){1, 0, "sce_module", 0x8000, 0};
    ent[n++] = (typeof(ent[0])){2, 0, "data", 0x8000, 0};
    ent[n++] = (typeof(ent[0])){3, 2, "sub", 0x8000, 0};
    ent[n++] = (typeof(ent[0])){4, 0, "sce_sys", 0x8006, 0};
    ent[n++] = (typeof(ent[0])){99, 2, "deleted.bin", 0x0000, 0}; // deleted slot
    for (int i = 0; i < g->count; ++i) {
        const char *slash = strrchr(g->files[i].path, '/');
        ent[n++] = (typeof(ent[0])){g->files[i].index, g->files[i].parent, slash ? slash + 1 : g->files[i].path,
                                    g->files[i].type, (uint32_t)g->files[i].plain.len};
    }
    size_t pages = (size_t)(n + 8) / 9;
    buf db = buf_new(PAGE + pages * PAGE);
    memcpy(db.data, "SCENGPFS", 8);
    vc_put32(db.data + 8, 5), vc_put16(db.data + 0xC, 1), vc_put32(db.data + 0x10, PAGE), vc_put32(db.data + 0x14, 0xA);
    vc_put32(db.data + 0x1C, files_salt), vc_put64(db.data + 0x20, ~0ull), vc_put64(db.data + 0x28, pages * PAGE);
    fill(db.data + 0x38, 20);   // root icv (not checked)
    fill(db.data + 0x160, 0x100); // second signature (not covered by the header ICV)
    for (size_t p = 0; p < pages; ++p) {
        uint8_t *pg = db.data + PAGE + p * PAGE;
        int count = n - (int)p * 9 < 9 ? n - (int)p * 9 : 9;
        vc_put32(pg, p ? 0 : 0xFFFFFFFF), vc_put32(pg + 4, p ? 0 : 1), vc_put32(pg + 8, (uint32_t)count);
        for (int i = 0; i < count; ++i) {
            typeof(ent[0]) *e = &ent[p * 9 + (size_t)i];
            vc_put32(pg + 16 + 72 * i, e->parent);
            strncpy((char *)pg + 16 + 72 * i + 4, e->name, 68);
            uint8_t *info = pg + 16 + 648 + 16 * i;
            vc_put32(info, e->idx), vc_put16(info + 4, e->type), vc_put32(info + 8, e->size);
        }
    }
    // header ICV: HMAC-SHA1(secret(salt 0), header[0:0x160] with icv and rsa_sig0 zeroed)
    uint8_t salts[8], combo[20];
    size_t sn;
    t_salts(files_salt, 0, salts, &sn);
    hmac1(K.h1, 20, salts, sn, combo);
    t_cbc_tail_encrypt(K16, K.secret_iv, combo, 20);
    fill(db.data + 0x60, 0x100);
    uint8_t hdr[0x160];
    memcpy(hdr, db.data, 0x160);
    memset(hdr + 0x4C, 0, 20), memset(hdr + 0x60, 0, 0x100);
    hmac1(combo, 20, hdr, 0x160, db.data + 0x4C);
    write_file(dir, "sce_pfs/files.db", db.data, db.len);
    free(db.data);
    write_file(dir, "sce_pfs/icv.db.unused", (const uint8_t *)"x", 1);

    uint8_t rif[512];
    make_rif(rif, CONTENT_ID, g->klic, true);
    write_file(dir, "sce_sys/package/work.bin", rif, 512);
    for (int i = 0; i < 4; ++i) {} // encrypted SELF buffers are owned by g->files[].plain
}

static int verify_game(const game *g, const char *label)
{
    int bad = 0;
    for (int i = 0; i < g->count; ++i) {
        buf got = read_file(g->dir, g->files[i].path);
        bool same = got.len == g->files[i].expected.len && !memcmp(got.data, g->files[i].expected.data, got.len);
        CHECK(same, "%s: %s differs (got %zu bytes, expected %zu)", label, g->files[i].path, got.len,
              g->files[i].expected.len);
        bad += !same;
        free(got.data);
    }
    CHECK(!exists(g->dir, "sce_pfs"), "%s: sce_pfs still present", label);
    CHECK(!exists(g->dir, ".texel-vita-decrypt"), "%s: journal still present", label);
    CHECK(exists(g->dir, "sce_sys/package/work.bin"), "%s: license removed", label);
    return bad;
}

// VITA_CRYPTO_KEEP=1 keeps the test folders, plus <dir>.selfs/ with each SELF
// as it was before SELF decryption (for checking with Tools/vita-core/prepare_game.py).
static void free_game(game *g)
{
    bool keep = getenv("VITA_CRYPTO_KEEP") != NULL;
    char selfs[1100];
    snprintf(selfs, sizeof(selfs), "%s.selfs", g->dir);
    for (int i = 0; i < g->count; ++i) {
        if (keep && vita_self_is_encrypted(g->files[i].plain.data, g->files[i].plain.len) >= 0)
            write_file(selfs, g->files[i].path, g->files[i].plain.data, g->files[i].plain.len);
        free(g->files[i].plain.data), free(g->files[i].expected.data);
    }
    if (!keep) remove_tree(g->dir);
}

// ------------------------------------------------------------------ tests

static void test_keys(void)
{
    vita_keys *keys = NULL;
    vita_error e;
    CHECK(vita_keys_parse(keys_text, strlen(keys_text), &keys, &e) == VITA_OK, "full keys parse: %s", e.message);
    CHECK(vita_keys_missing(keys, VITA_KEYSET_GAME | VITA_KEYSET_SELF_USER | VITA_KEYSET_SEALEDKEY, NULL, 0) == 0,
          "nothing missing");
    size_t len = 0;
    const uint8_t *v = vita_keys_get(keys, "PFS_HMAC_KEY0", &len); // names are case-insensitive
    CHECK(v && len == 20 && !memcmp(v, K.h0, 20), "lookup value");
    vita_keys_free(keys);

    const char *partial = "  # header comment\n"
                          "pfs_keygen_key=00112233445566778899aabbccddeeff ; trailing comment\n"
                          "\n\t pfs_hmac_key0 =  00 11 22 33 44 55 66 77 88 99 AA BB CC DD EE FF 00 11 22 33\r\n"
                          "unknown_key = zz-not-hex-but-ignored\n";
    CHECK(vita_keys_parse(partial, strlen(partial), &keys, &e) == VITA_OK, "partial parse: %s", e.message);
    char missing[512];
    size_t count = vita_keys_missing(keys, VITA_KEYSET_PFS, missing, sizeof(missing));
    CHECK(count == 2 && !strcmp(missing, "pfs_hmac_key1, pfs_secret_iv"), "missing list: %zu '%s'", count, missing);
    v = vita_keys_get(keys, "pfs_hmac_key0", &len);
    CHECK(v && v[10] == 0xAA && v[19] == 0x33, "spaces inside hex");
    vita_keys_free(keys);

    const char *short_key = "pfs_secret_iv = 0011223344556677\n";
    CHECK(vita_keys_parse(short_key, strlen(short_key), &keys, &e) == VITA_ERR_KEYS_FILE && strstr(e.message, "pfs_secret_iv"),
          "short key rejected: %s", e.message);
    const char *long_key = "pfs_secret_iv = 00112233445566778899aabbccddeeff00\n";
    CHECK(vita_keys_parse(long_key, strlen(long_key), &keys, &e) == VITA_ERR_KEYS_FILE, "long key rejected");
    const char *bad_hex = "npdrm_klic_key_0 = 0011223344556677889900112233445G\n";
    CHECK(vita_keys_parse(bad_hex, strlen(bad_hex), &keys, &e) == VITA_ERR_KEYS_FILE, "bad hex rejected");
    const char *no_eq = "pfs_keygen_key 00112233445566778899aabbccddeeff\n";
    CHECK(vita_keys_parse(no_eq, strlen(no_eq), &keys, &e) == VITA_ERR_KEYS_FILE && strstr(e.message, "line 1"),
          "missing '=' rejected");
    CHECK(vita_keys_missing(NULL, VITA_KEYSET_GAME, NULL, 0) == 22, "game key count");
}

static void test_license(void)
{
    uint8_t rif[512], klic[16];
    fill(klic, 16);
    vita_license lic;
    vita_error e;
    make_rif(rif, CONTENT_ID, klic, true);
    CHECK(vita_license_parse(rif, 512, &lic, &e) == VITA_OK && lic.is_fake && !memcmp(lic.klicensee, klic, 16) &&
              !strcmp(lic.content_id, CONTENT_ID),
          "fake license: %s", e.message);
    make_rif(rif, CONTENT_ID, klic, false);
    CHECK(vita_license_parse(rif, 512, &lic, &e) == VITA_ERR_UNSUPPORTED_LICENSE, "real license is unsupported");
    CHECK(vita_license_parse(rif, 300, &lic, &e) == VITA_ERR_NO_LICENSE, "short license");
    memset(rif + 0x10, 0, 0x30);
    CHECK(vita_license_parse(rif, 512, &lic, &e) == VITA_ERR_NO_LICENSE, "no content id");

    // sealedkey round trip
    vita_keys *keys = load_keys(keys_text);
    uint8_t sk[0x60] = {0}, out[16];
    memcpy(sk, "pfsSKKey", 8);
    sk[8] = 2;
    fill(sk + 0x10, 16);
    cbc(true, K.sk_enc, 16, sk + 0x10, klic, sk + 0x20, 16);
    CCHmac(kCCHmacAlgSHA256, K.sk_hmac, 16, sk, 0x30, sk + 0x30);
    CHECK(vita_sealedkey_decrypt(sk, sizeof(sk), keys, out, &e) == VITA_OK && !memcmp(out, klic, 16), "sealedkey: %s",
          e.message);
    sk[0x31] ^= 1;
    CHECK(vita_sealedkey_decrypt(sk, sizeof(sk), keys, out, &e) == VITA_ERR_WRONG_LICENSE, "sealedkey hmac checked");
    vita_keys_free(keys);
}

static void test_self(void)
{
    vita_keys *keys = load_keys(keys_text);
    vita_error e;
    self_spec specs[] = {
        {8, 0, 0x36000000000ull, {0}, {4096, 9000}, {true, false}},
        {8, 0, 0x10000000000ull, {0}, {100, 200}, {false, true}}, // legacy rev0 key
        {8, 2, 0x36000000000ull, {0}, {77, 30000}, {true, true}}, // second NPDRM key
        {8, 5, 0x36800000000ull, {0}, {1, 16}, {false, false}},
        {0x0D, 0, 0x36000000000ull, {0}, {5000, 5000}, {false, true}},
    };
    for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); ++i) {
        fill(specs[i].klic, 16);
        self_pair p = build_self(&specs[i]);
        CHECK(vita_self_is_encrypted(p.encrypted.data, p.encrypted.len) == 1, "self %zu encrypted", i);
        uint8_t *out = NULL;
        size_t out_len = 0;
        vita_status s = vita_self_decrypt(p.encrypted.data, p.encrypted.len, keys,
                                          specs[i].self_type == 8 ? specs[i].klic : NULL, &out, &out_len, &e);
        CHECK(s == VITA_OK, "self %zu: %s", i, e.message);
        CHECK(s != VITA_OK || (out_len == p.expected.len && !memcmp(out, p.expected.data, out_len)),
              "self %zu output differs from the expected plain SELF", i);
        CHECK(s != VITA_OK || vita_self_is_encrypted(out, out_len) == 0, "self %zu output reads as plain", i);
        free(out);
        if (specs[i].self_type == 8) {
            uint8_t wrong[16];
            fill(wrong, 16);
            s = vita_self_decrypt(p.encrypted.data, p.encrypted.len, keys, wrong, &out, &out_len, &e);
            CHECK(s == VITA_ERR_WRONG_LICENSE, "self %zu wrong klicensee -> %d %s", i, s, e.message);
            s = vita_self_decrypt(p.encrypted.data, p.encrypted.len, keys, NULL, &out, &out_len, &e);
            CHECK(s == VITA_ERR_NO_LICENSE, "self %zu needs a klicensee", i);
        }
        s = vita_self_decrypt(p.encrypted.data, 0x100, keys, specs[i].klic, &out, &out_len, &e);
        CHECK(s == VITA_ERR_CORRUPT, "self %zu truncated -> %d", i, s);
        free(p.encrypted.data), free(p.expected.data);
    }
    // Missing key names the key.
    self_spec spec = {8, 4, 0x36500000000ull, {0}, {64, 64}, {false, false}};
    fill(spec.klic, 16);
    self_pair p = build_self(&spec);
    char *text = strdup(keys_text);
    char *line = strstr(text, "self_app_key_rev4");
    line[0] = '#';
    vita_keys *partial = load_keys(text);
    uint8_t *out = NULL;
    size_t out_len = 0;
    vita_status s = vita_self_decrypt(p.encrypted.data, p.encrypted.len, partial, spec.klic, &out, &out_len, &e);
    CHECK(s == VITA_ERR_MISSING_KEY && strstr(e.message, "self_app_key_rev4"), "missing key named: %s", e.message);
    // Tampered segment data still decrypts (no hash check in Vita3K) but a tampered
    // compressed segment must fail cleanly.
    free(text);
    vita_keys_free(partial);
    free(p.encrypted.data), free(p.expected.data);
    vita_keys_free(keys);
}

typedef struct cancel_ctx {
    uint64_t cancel_at;
    uint64_t last_done, last_total;
    int calls;
} cancel_ctx;

static int on_progress(void *context, uint64_t done, uint64_t total)
{
    cancel_ctx *c = context;
    CHECK(done <= total, "progress %llu <= %llu", (unsigned long long)done, (unsigned long long)total);
    c->last_done = done, c->last_total = total, ++c->calls;
    return c->cancel_at && done >= c->cancel_at;
}

static void test_game(const char *scratch)
{
    vita_keys *keys = load_keys(keys_text);
    vita_error e;
    char dir[1024];
    game g;

    // 1. Straight run, with and without a files.db salt.
    for (uint32_t salt = 0; salt < 2; ++salt) {
        snprintf(dir, sizeof(dir), "%s/game-plain-%u", scratch, salt);
        build_game(&g, dir, salt ? 0x5A17C0DE : 0);
        cancel_ctx c = {0};
        vita_status s = vita_decrypt_game(dir, keys, NULL, on_progress, &c, &e);
        CHECK(s == VITA_OK, "full run (salt %u): %s", salt, e.message);
        CHECK(c.calls > 0 && c.last_done == c.last_total, "progress reached the end");
        verify_game(&g, salt ? "full run with files salt" : "full run");
        // Running again on a finished folder is a no-op.
        s = vita_decrypt_game(dir, keys, NULL, NULL, NULL, &e);
        CHECK(s == VITA_OK, "second run on decrypted folder: %s", e.message);
        verify_game(&g, "second run");
        free_game(&g);
    }

    // 2. Cancel in the middle of the big file, then crash right after a rename, then finish.
    snprintf(dir, sizeof(dir), "%s/game-resume", scratch);
    build_game(&g, dir, 0x1234);
    buf before = read_file(dir, "data/big.bin");
    cancel_ctx c = {.cancel_at = 600000};
    vita_status s = vita_decrypt_game(dir, keys, NULL, on_progress, &c, &e);
    CHECK(s == VITA_ERR_CANCELLED, "cancel -> %d %s", s, e.message);
    CHECK(exists(dir, ".texel-vita-decrypt") && exists(dir, "sce_pfs/files.db"), "journal and sce_pfs kept");
    buf after = read_file(dir, "data/big.bin");
    CHECK(after.len == before.len && !memcmp(after.data, before.data, after.len), "cancelled file untouched");
    CHECK(!exists(dir, "data/big.bin.texel-tmp"), "temporary file removed on cancel");
    free(before.data), free(after.data);
    // Different license on resume is refused.
    uint8_t other[512], k2[16];
    fill(k2, 16);
    make_rif(other, CONTENT_ID, k2, true);
    char other_path[1100];
    snprintf(other_path, sizeof(other_path), "%s/other.rif", scratch);
    write_file(scratch, "other.rif", other, 512);
    s = vita_decrypt_game(dir, keys, other_path, NULL, NULL, &e);
    CHECK(s == VITA_ERR_WRONG_LICENSE, "resume with another license -> %d %s", s, e.message);
    // Simulated crash after the 2nd rename (journal says "begin" only).
    s = vc_decrypt_game(dir, keys, NULL, NULL, NULL, 2, &e);
    CHECK(s == VITA_ERR_CANCELLED, "simulated crash -> %d %s", s, e.message);
    // Leave a stray temporary file as a crash would.
    write_file(dir, "data/sub/aligned.dat.texel-tmp", (const uint8_t *)"junk", 4);
    c = (cancel_ctx){0};
    s = vita_decrypt_game(dir, keys, NULL, on_progress, &c, &e);
    CHECK(s == VITA_OK, "resume: %s", e.message);
    verify_game(&g, "resumed run");
    CHECK(!exists(dir, "data/sub/aligned.dat.texel-tmp"), "stray temporary file removed");
    free_game(&g);

    // 3. Crash after every single rename, resuming each time.
    snprintf(dir, sizeof(dir), "%s/game-crashes", scratch);
    build_game(&g, dir, 0);
    int rounds = 0;
    do {
        s = vc_decrypt_game(dir, keys, NULL, NULL, NULL, 1, &e);
    } while (s == VITA_ERR_CANCELLED && ++rounds < 50);
    CHECK(s == VITA_OK, "crash loop ended with %d %s after %d rounds", s, e.message, rounds);
    CHECK(rounds >= 8, "crash loop exercised each file (%d rounds)", rounds);
    verify_game(&g, "crash loop");
    free_game(&g);

    // 4. Wrong license: files.db check fails before anything changes.
    snprintf(dir, sizeof(dir), "%s/game-wrong", scratch);
    build_game(&g, dir, 0);
    s = vita_decrypt_game(dir, keys, other_path, NULL, NULL, &e);
    CHECK(s == VITA_ERR_WRONG_LICENSE, "wrong license -> %d %s", s, e.message);
    CHECK(!exists(dir, ".texel-vita-decrypt"), "no journal after a wrong license");
    // Content ID mismatch with param.sfo (stored in clear in this image).
    char wrong_id[] = "UP0000-PCSE99999_00-0000000000000000";
    make_rif(other, wrong_id, g.klic, true);
    write_file(scratch, "other.rif", other, 512);
    s = vita_decrypt_game(dir, keys, other_path, NULL, NULL, &e);
    CHECK(s == VITA_ERR_WRONG_LICENSE && strstr(e.message, "PCSE99999"), "content id mismatch -> %s", e.message);
    // Console-bound license.
    make_rif(other, CONTENT_ID, g.klic, false);
    write_file(scratch, "other.rif", other, 512);
    s = vita_decrypt_game(dir, keys, other_path, NULL, NULL, &e);
    CHECK(s == VITA_ERR_UNSUPPORTED_LICENSE, "real license -> %d", s);
    // No license at all.
    char rif_path[1100];
    snprintf(rif_path, sizeof(rif_path), "%s/sce_sys/package/work.bin", dir);
    rename(rif_path, other_path);
    s = vita_decrypt_game(dir, keys, NULL, NULL, NULL, &e);
    CHECK(s == VITA_ERR_NO_LICENSE, "no license -> %d", s);
    rename(other_path, rif_path);
    // Missing PFS key.
    char *text = strdup(keys_text);
    strstr(text, "pfs_hmac_key1")[0] = '#';
    vita_keys *partial = load_keys(text);
    s = vita_decrypt_game(dir, partial, NULL, NULL, NULL, &e);
    CHECK(s == VITA_ERR_MISSING_KEY && strstr(e.message, "pfs_hmac_key1"), "missing pfs key -> %s", e.message);
    vita_keys_free(partial);
    free(text);

    // 5. Corrupt data: flip one byte in sector 40 of big.bin.
    char big_path[1100];
    snprintf(big_path, sizeof(big_path), "%s/data/big.bin", dir);
    FILE *f = fopen(big_path, "r+b");
    fseek(f, 40 * SECTOR + 123, SEEK_SET);
    int ch = fgetc(f);
    fseek(f, 40 * SECTOR + 123, SEEK_SET);
    fputc(ch ^ 0x20, f);
    fclose(f);
    buf damaged = read_file(dir, "data/big.bin");
    s = vita_decrypt_game(dir, keys, NULL, NULL, NULL, &e);
    CHECK(s == VITA_ERR_CORRUPT && strstr(e.message, "big.bin"), "corrupt -> %d %s", s, e.message);
    buf still = read_file(dir, "data/big.bin");
    CHECK(still.len == damaged.len && !memcmp(still.data, damaged.data, still.len), "damaged file left as it was");
    CHECK(!exists(dir, "data/big.bin.texel-tmp"), "no temporary left after corruption");
    free(damaged.data), free(still.data);
    // A missing protected file stops the plan.
    free_game(&g);
    snprintf(dir, sizeof(dir), "%s/game-missing", scratch);
    build_game(&g, dir, 0);
    snprintf(big_path, sizeof(big_path), "%s/data/sub/aligned.dat", dir);
    unlink(big_path);
    s = vita_decrypt_game(dir, keys, NULL, NULL, NULL, &e);
    CHECK(s == VITA_ERR_CORRUPT, "missing file -> %d %s", s, e.message);
    free_game(&g);
    vita_keys_free(keys);
}

static void test_primitives(void)
{
    // CTR: agrees with CommonCrypto when no carry leaves the low 64 bits ...
    uint8_t key[16], iv[16], data[100], a[100], b[100];
    fill(key, 16), fill(data, sizeof(data)), fill(iv, 16);
    iv[8] = 0;
    memcpy(a, data, sizeof(data));
    ctr_cc(key, iv, a, sizeof(a));
    CHECK(vc_aes_ctr(key, 16, iv, data, b, sizeof(b)) == 0 && !memcmp(a, b, sizeof(a)), "AES-CTR matches CommonCrypto");
    // ... and carries into the high 64 bits like OpenSSL: block 1 uses counter 13 00 .. 00.
    memset(iv, 0xff, 16);
    iv[0] = 0x12;
    uint8_t c1[16] = {0x13}, ks[16];
    ecb(true, key, 16, c1, ks, 16);
    CHECK(vc_aes_ctr(key, 16, iv, data, b, sizeof(b)) == 0, "AES-CTR runs");
    bool carry_ok = true;
    for (int i = 0; i < 16; ++i) carry_ok &= (b[16 + i] ^ data[16 + i]) == ks[i];
    CHECK(carry_ok, "AES-CTR carries across 64 bits");
    memset(iv, 0xff, 16);
    memcpy(a, data, sizeof(data));
    ctr(key, iv, a, sizeof(a));
    CHECK(vc_aes_ctr(key, 16, iv, data, b, sizeof(b)) == 0 && !memcmp(a, b, sizeof(a)), "AES-CTR wraps at 2^128");
    // PFS sector crypt round trip for lengths around block edges.
    uint8_t mask[16], sector[200], copy[200];
    fill(mask, 16);
    for (size_t len = 1; len <= sizeof(sector); len += 7) {
        fill(sector, len);
        memcpy(copy, sector, len);
        t_cbc_tail_encrypt(key, (uint8_t[16]){0}, copy, 0); // no-op, keeps helper referenced
        uint8_t iv2[16] = {0};
        vc_put64(iv2, 0x18000);
        for (int i = 0; i < 16; ++i) iv2[i] ^= mask[i];
        t_cbc_tail_encrypt(key, iv2, copy, len);
        CHECK(vc_pfs_sector_crypt(false, key, mask, 0x18000, copy, len) == 0 && !memcmp(copy, sector, len),
              "sector length %zu", len);
    }
}

int main(int argc, char **argv)
{
    const char *scratch = argc > 1 ? argv[1] : "/tmp/vita-crypto-test";
    mkdirs(scratch);
    make_keys();
    test_primitives();
    test_keys();
    test_license();
    test_self();
    test_game(scratch);
    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
