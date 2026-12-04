// SPDX-License-Identifier: GPL-3.0-or-later
// Internal helpers shared by the vita-crypto sources and the host test.
#ifndef TEXEL_VC_INTERNAL_H
#define TEXEL_VC_INTERNAL_H

#include "vita_crypto.h"
#include <stdbool.h>

#define VC_PRINTF(a, b) __attribute__((format(printf, a, b)))

vita_status vc_fail(vita_error *error, vita_status code, const char *format, ...) VC_PRINTF(3, 4);

static inline uint16_t vc_le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static inline uint32_t vc_le32(const uint8_t *p) { return (uint32_t)vc_le16(p) | (uint32_t)vc_le16(p + 2) << 16; }
static inline uint64_t vc_le64(const uint8_t *p) { return (uint64_t)vc_le32(p) | (uint64_t)vc_le32(p + 4) << 32; }
static inline void vc_put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static inline void vc_put32(uint8_t *p, uint32_t v) { vc_put16(p, (uint16_t)v); vc_put16(p + 2, (uint16_t)(v >> 16)); }
static inline void vc_put64(uint8_t *p, uint64_t v) { vc_put32(p, (uint32_t)v); vc_put32(p + 4, (uint32_t)(v >> 32)); }
static inline bool vc_within(uint64_t limit, uint64_t offset, uint64_t size) { return offset <= limit && size <= limit - offset; }

// ---- crypto primitives (CommonCrypto underneath). Return 0 on success.
// AES key length is taken from `key_len` (16 or 32). Lengths must be multiples of 16.
int vc_aes_ecb(bool encrypt, const uint8_t *key, size_t key_len, const uint8_t *in, uint8_t *out, size_t len);
int vc_aes_cbc(bool encrypt, const uint8_t *key, size_t key_len, const uint8_t iv[16], const uint8_t *in, uint8_t *out,
               size_t len);
// AES-CTR with a 128-bit big-endian counter (OpenSSL semantics); any length.
int vc_aes_ctr(const uint8_t *key, size_t key_len, const uint8_t iv[16], const uint8_t *in, uint8_t *out, size_t len);
void vc_hmac_sha1(const uint8_t *key, size_t key_len, const void *data, size_t len, uint8_t out[20]);
void vc_hmac_sha256(const uint8_t *key, size_t key_len, const void *data, size_t len, uint8_t out[32]);
void vc_sha256(const void *data, size_t len, uint8_t out[32]);

// ---- keys
// Returns the key with exactly `name`, or NULL (and fills `error` with VITA_ERR_MISSING_KEY when given).
const uint8_t *vc_key(const vita_keys *keys, const char *name, size_t length, vita_error *error);

// ---- PFS (vc_pfs.c)
typedef struct vc_pfs_ctx {
    uint8_t aes_key[16];   // klicensee after the F00D keygen step
    uint8_t klicensee[16];
    uint8_t hmac_key0[20];
    uint8_t hmac_key1[20];
    uint8_t secret_iv[16];
    uint32_t files_salt;
} vc_pfs_ctx;

vita_status vc_pfs_init(vc_pfs_ctx *ctx, const vita_keys *keys, const uint8_t klicensee[16], uint32_t files_salt,
                        vita_error *error);
// 20-byte HMAC secret for one unicv.db table (icv_salt = page number; 0 for files.db).
void vc_pfs_secret(const vc_pfs_ctx *ctx, uint32_t icv_salt, uint8_t secret[20]);
// 16-byte tweak mask: from the table's dbseed when version > 1, otherwise from the salts.
void vc_pfs_tweak_mask(const vc_pfs_ctx *ctx, uint32_t icv_salt, const uint8_t *dbseed, uint8_t mask[16]);
// HMAC-SHA1 signature of one encrypted sector.
void vc_pfs_sector_signature(const uint8_t secret[20], uint32_t sector, const uint8_t *data, size_t len,
                             uint8_t out[20]);
// Decrypts (or, for tests, encrypts) one sector in place. `byte_offset` is the sector's offset in the file.
int vc_pfs_sector_crypt(bool encrypt, const uint8_t aes_key[16], const uint8_t mask[16], uint64_t byte_offset,
                        uint8_t *data, size_t len);

// files.db header ICV check. Returns VITA_OK or VITA_ERR_WRONG_LICENSE / VITA_ERR_CORRUPT.
vita_status vc_files_db_check_header(const vc_pfs_ctx *ctx, const uint8_t *files_db, size_t length, vita_error *error);

// Parsed sce_pfs metadata.
#define VC_PFS_TYPE_DIR 0x8000u
#define VC_PFS_TYPE_NENC 0x4000u
typedef struct vc_pfs_entry {
    char *path;     // relative path, '/' separated, as named in files.db
    uint16_t type;  // files.db file type (original value)
    uint32_t size;
} vc_pfs_entry;

typedef struct vc_pfs_table {
    uint32_t salt;        // unicv.db page number of the first signature page
    uint32_t version;     // SCEIFTBL version (1 or 2; 2 uses dbseed)
    uint32_t sectors;
    uint32_t sector_size;
    uint8_t dbseed[20];
    uint8_t *signatures;  // sectors * 20 bytes, in sector order
} vc_pfs_table;

typedef struct vc_pfs_image {
    uint32_t files_salt;
    uint16_t image_spec;
    vc_pfs_entry *entries;
    size_t entry_count;
    vc_pfs_table *tables;
    size_t table_count;
} vc_pfs_image;

// Reads <game>/sce_pfs/files.db and unicv.db; checks the header ICV with `ctx`
// (pass NULL to skip that check). Only unicv.db (game data / DLC) is supported.
vita_status vc_pfs_load(const char *game_dir, const vita_keys *keys, const uint8_t klicensee[16], vc_pfs_image *image,
                        vc_pfs_ctx *ctx, vita_error *error);
void vc_pfs_free(vc_pfs_image *image);
const vc_pfs_entry *vc_pfs_find(const vc_pfs_image *image, const char *path); // case-insensitive

// ---- game (vc_game.c), for tests: stop with VITA_ERR_CANCELLED right after the Nth
// in-place rename, before it is written to the journal (simulates a crash).
vita_status vc_decrypt_game(const char *game_dir, const vita_keys *keys, const char *license_path,
                            vita_progress_fn progress, void *context, int crash_after_renames, vita_error *error);

#endif
