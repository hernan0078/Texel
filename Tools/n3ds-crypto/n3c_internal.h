// SPDX-License-Identifier: GPL-3.0-or-later
// Internal helpers shared by the n3ds-crypto sources, the test fixture and the host test.
#ifndef TEXEL_N3C_INTERNAL_H
#define TEXEL_N3C_INTERNAL_H

#include "n3ds_crypto.h"
#include <stdbool.h>
#include <stdio.h>

#define N3C_PRINTF(a, b) __attribute__((format(printf, a, b)))

n3ds_status n3c_fail(n3ds_error *error, n3ds_status code, const char *format, ...) N3C_PRINTF(3, 4);

static inline uint16_t n3c_le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static inline uint32_t n3c_le32(const uint8_t *p) { return (uint32_t)n3c_le16(p) | (uint32_t)n3c_le16(p + 2) << 16; }
static inline uint64_t n3c_le64(const uint8_t *p) { return (uint64_t)n3c_le32(p) | (uint64_t)n3c_le32(p + 4) << 32; }
static inline uint16_t n3c_be16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t n3c_be32(const uint8_t *p) { return (uint32_t)n3c_be16(p) << 16 | n3c_be16(p + 2); }
static inline uint64_t n3c_be64(const uint8_t *p) { return (uint64_t)n3c_be32(p) << 32 | n3c_be32(p + 4); }
static inline void n3c_put_le32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; ++i) p[i] = (uint8_t)(v >> 8 * i); }
static inline void n3c_put_le64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; ++i) p[i] = (uint8_t)(v >> 8 * i); }
static inline void n3c_put_be16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static inline void n3c_put_be32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; ++i) p[i] = (uint8_t)(v >> 8 * (3 - i)); }
static inline void n3c_put_be64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; ++i) p[i] = (uint8_t)(v >> 8 * (7 - i)); }
static inline uint64_t n3c_align(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }

// ---- crypto primitives (CommonCrypto underneath). Return 0 on success.
int n3c_aes_cbc(bool encrypt, const uint8_t key[16], const uint8_t iv[16], const uint8_t *in, uint8_t *out, size_t len);
// XORs `len` bytes at `data` with the AES-CTR keystream of `key` and the 128-bit big-endian counter `ctr`,
// starting `stream_offset` bytes into that stream (any byte offset; the counter carries across all 128 bits).
int n3c_aes_ctr_xor(const uint8_t key[16], const uint8_t ctr[16], uint64_t stream_offset, uint8_t *data, size_t len);
void n3c_sha256(const void *data, size_t len, uint8_t out[32]);
typedef struct n3c_sha { uint8_t state[128]; } n3c_sha; // opaque CC_SHA256_CTX storage
void n3c_sha_init(n3c_sha *sha);
void n3c_sha_update(n3c_sha *sha, const void *data, size_t len);
void n3c_sha_final(n3c_sha *sha, uint8_t out[32]);

// ---- keys: NormalKey = ROL128((ROL128(KeyX, 2) XOR KeyY) + C, 87), C = generatorConstant.
void n3c_scramble(const uint8_t key_x[16], const uint8_t key_y[16], const uint8_t constant[16], uint8_t normal[16]);
// The normal key for keyslot `slot` with `key_y`; fails with N3DS_ERR_MISSING_KEY naming what's absent.
n3ds_status n3c_slot_key(const n3ds_keys *keys, unsigned slot, const uint8_t key_y[16], uint8_t normal[16],
                         n3ds_error *error);
// The decrypted title key of a ticket (common key index, encrypted title key, title ID as stored).
n3ds_status n3c_title_key(const n3ds_keys *keys, unsigned common_index, const uint8_t encrypted[16],
                          const uint8_t title_id[8], uint8_t out[16], n3ds_error *error);

// ---- seeds (seeddb.bin)
typedef struct n3c_seeddb {
    uint8_t *data; // 0x20-byte entries: title ID (LE), seed, padding
    size_t count;
} n3c_seeddb;
n3ds_status n3c_seeddb_load(const char *path, n3c_seeddb *db, n3ds_error *error); // path may be NULL (empty db)
void n3c_seeddb_free(n3c_seeddb *db);

// ---- file I/O
n3ds_status n3c_pread(int fd, uint64_t offset, void *buffer, size_t length, const char *path, n3ds_error *error);
n3ds_status n3c_pwrite(int fd, uint64_t offset, const void *buffer, size_t length, const char *path, n3ds_error *error);
n3ds_status n3c_check_space(const char *path, uint64_t needed, n3ds_error *error);

// ---- NCCH (n3c_ncch.c)
#define N3C_NCCH_HEADER 0x200
#define N3C_EXHEADER_CRYPT_SIZE 0x800 // the header says 0x400; the access descriptor follows and is encrypted too

enum { N3C_KEY_PRIMARY = 0, N3C_KEY_SECONDARY = 1 };

typedef struct n3c_segment {
    uint64_t offset;     // from the start of the NCCH
    uint64_t length;
    uint64_t ctr_offset; // byte offset into the section's CTR stream
    uint8_t section;     // 1 ExHeader, 2 ExeFS, 3 RomFS
    uint8_t key;         // N3C_KEY_PRIMARY / N3C_KEY_SECONDARY
} n3c_segment;

typedef struct n3c_ncch {
    uint8_t header[N3C_NCCH_HEADER];
    uint64_t size;        // bytes
    uint32_t media_unit;  // 0x200 << flags[6]
    bool encrypted;
    uint8_t keys[2][16];  // primary, secondary (set by n3c_ncch_setup_keys)
    uint8_t ctr[4][16];   // per section 1..3
    n3c_segment *segments;
    size_t segment_count;
} n3c_ncch;

// Reads plain bytes of the NCCH's outer layer (the file itself, or a CIA content after its AES-CBC layer).
typedef n3ds_status (*n3c_reader)(void *context, uint64_t offset, uint8_t *buffer, size_t length, n3ds_error *error);

// Parses and validates an NCCH header (`size_limit`: bytes available for it).
n3ds_status n3c_ncch_parse(const uint8_t header[N3C_NCCH_HEADER], uint64_t size_limit, n3c_ncch *ncch,
                           n3ds_error *error);
// Derives the primary and secondary keys from the header's crypto flags (seed from `seeds`).
n3ds_status n3c_ncch_setup_keys(n3c_ncch *ncch, const n3ds_keys *keys, const n3c_seeddb *seeds, n3ds_error *error);
// Builds the list of encrypted ranges. When `exefs_encrypted`, the ExeFS header is read through `reader` and
// decrypted with the primary key; otherwise it is read as is.
n3ds_status n3c_ncch_plan(n3c_ncch *ncch, n3c_reader reader, void *context, bool exefs_encrypted, n3ds_error *error);
void n3c_ncch_free(n3c_ncch *ncch);
// XORs the keystream of every planned segment overlapping [offset, offset + length) into `data`.
int n3c_ncch_apply(const n3c_ncch *ncch, uint64_t offset, uint8_t *data, size_t length);
// Checks the ExHeader, ExeFS (superblock and each file) and RomFS superblock hashes, reading through `reader`;
// with `decrypt`, the planned keystreams are applied to what is read first.
n3ds_status n3c_ncch_verify(const n3c_ncch *ncch, n3c_reader reader, void *context, bool decrypt, const char *what,
                            n3ds_error *error);
// Sets the header's flags to "decrypted" the way GodMode9 does.
void n3c_ncch_mark_decrypted(uint8_t header[N3C_NCCH_HEADER]);
uint64_t n3c_ncch_planned_bytes(const n3c_ncch *ncch);

// ---- in place (n3c_inplace.c), for tests: simulate a crash after `crash_after` chunks.
// mode 0: after the journal names the chunk, before its data is written;
// mode 1: after the chunk's data is written, before the journal moves on;
// mode 2: only the first half of the chunk's pages (4 KB) are written (a torn write);
// mode 3: after the last chunk, before the headers are marked; mode 4: after the headers, before the journal goes.
n3ds_status n3c_decrypt_in_place(const char *path, const n3ds_keys *keys, const char *seeddb_path,
                                 n3ds_progress_fn progress, void *context, long crash_after, int crash_mode,
                                 size_t chunk_size, n3ds_error *error);
// The journal path for a game file (caller frees).
char *n3c_journal_path(const char *path);

#endif
