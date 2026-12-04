// SPDX-License-Identifier: GPL-3.0-or-later
// Texel Vita game decryption: PFS (unicv.db game data) and NPDRM SELF -> plain
// SELF, using keys the player imports at runtime. No key material is compiled
// into this library. See KEYS.md for the keys file and NOTICE.md for sources.
#ifndef TEXEL_VITA_CRYPTO_H
#define TEXEL_VITA_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum vita_status {
    VITA_OK = 0,
    VITA_ERR_INVALID_ARGUMENT = 1,
    VITA_ERR_IO = 2,                  // read/write/rename failed (message has the path and errno text)
    VITA_ERR_NO_MEMORY = 3,
    VITA_ERR_KEYS_FILE = 4,           // malformed keys file (bad hex, wrong length)
    VITA_ERR_MISSING_KEY = 5,         // a key the game needs is not in the keys file (message names it)
    VITA_ERR_NO_LICENSE = 6,          // no RIF / work.bin to take the klicensee from
    VITA_ERR_WRONG_LICENSE = 7,       // license (or keys) do not match this game
    VITA_ERR_UNSUPPORTED_LICENSE = 8, // console-bound retail license: klicensee is not in clear
    VITA_ERR_UNSUPPORTED_FORMAT = 9,  // e.g. icv.db (save data) image, SELF type we cannot handle
    VITA_ERR_NO_SPACE = 10,           // not enough free space for the next temporary file
    VITA_ERR_CORRUPT = 11,            // checksum/HMAC mismatch, truncated or malformed file
    VITA_ERR_CANCELLED = 12           // progress callback asked to stop; rerun to resume
} vita_status;

typedef struct vita_error {
    vita_status code;
    char message[512];
} vita_error;

const char *vita_status_name(vita_status status);

// ---------------------------------------------------------------- keys file

typedef struct vita_keys vita_keys;

// Key groups, for vita_keys_missing().
enum {
    VITA_KEYSET_PFS = 1u << 0,       // PFS game data (unicv.db)
    VITA_KEYSET_SELF_APP = 1u << 1,  // NPDRM application SELFs (eboot.bin, game modules)
    VITA_KEYSET_SELF_USER = 1u << 2, // non-NPDRM user SELFs (optional)
    VITA_KEYSET_SEALEDKEY = 1u << 3, // sce_sys/sealedkey (optional; game data uses the RIF)
    VITA_KEYSET_GAME = VITA_KEYSET_PFS | VITA_KEYSET_SELF_APP
};

// Parses "name = hex" lines. '#' and ';' start comments; blank lines and
// unknown names are ignored; known names must have their exact length.
vita_status vita_keys_parse(const char *text, size_t length, vita_keys **out, vita_error *error);
vita_status vita_keys_load_file(const char *path, vita_keys **out, vita_error *error);
void vita_keys_free(vita_keys *keys);

// Writes the comma-separated names of keys in `sets` that are absent.
// Returns how many are missing. `buffer` may be NULL.
size_t vita_keys_missing(const vita_keys *keys, unsigned sets, char *buffer, size_t capacity);

// Returns the bytes of a loaded key, or NULL. Mainly for tests and diagnostics.
const uint8_t *vita_keys_get(const vita_keys *keys, const char *name, size_t *length);

// ---------------------------------------------------------------- licenses

typedef struct vita_license {
    char content_id[37];   // 36 characters + NUL
    uint8_t klicensee[16];
    int is_fake;           // 1 for a NoNpDrm-style license (klicensee in clear)
} vita_license;

// Reads a 512-byte RIF (work.bin / <content id>.rif). Real console-bound
// licenses return VITA_ERR_UNSUPPORTED_LICENSE.
vita_status vita_license_parse(const uint8_t *rif, size_t length, vita_license *out, vita_error *error);
vita_status vita_license_load_file(const char *path, vita_license *out, vita_error *error);

// Decrypts the klicensee in a 0x60-byte sce_sys/sealedkey (needs VITA_KEYSET_SEALEDKEY).
vita_status vita_sealedkey_decrypt(const uint8_t *sealedkey, size_t length, const vita_keys *keys,
                                   uint8_t klicensee[16], vita_error *error);

// ---------------------------------------------------------------- SELF

// 1 if the SELF still has encrypted segments, 0 if plain, -1 if not a Vita SELF.
int vita_self_is_encrypted(const uint8_t *data, size_t length);

// Decrypts an NPDRM/user SELF into the plain SELF Vita3K's "Decrypt All SELF"
// writes. `klicensee` is required for application (NPDRM) SELFs. On success
// *out is malloc'ed; free() it.
vita_status vita_self_decrypt(const uint8_t *data, size_t length, const vita_keys *keys,
                              const uint8_t *klicensee, uint8_t **out, size_t *out_length,
                              vita_error *error);

// File form: decrypts `path` into a temporary file next to it and renames it
// over `path`. A SELF that is already plain is left alone.
vita_status vita_self_decrypt_file_in_place(const char *path, const vita_keys *keys,
                                            const uint8_t *klicensee, vita_error *error);

// ---------------------------------------------------------------- whole game

// Return nonzero to cancel. `done` and `total` are bytes of work.
typedef int (*vita_progress_fn)(void *context, uint64_t done, uint64_t total);

// Decrypts an installed game folder in place:
//   1. PFS: every encrypted file listed in sce_pfs is decrypted to a temporary
//      file beside it and renamed over it, one at a time (needs free space for
//      the largest file only). A journal (.texel-vita-decrypt) makes the run
//      restartable: after a crash or cancel, call again with the same license.
//   2. SELF: eboot.bin and every *.suprx/*.skprx/*.self become plain SELFs.
//   3. sce_pfs is removed and the journal deleted.
// `license_path` may be NULL to use <game>/sce_sys/package/work.bin.
vita_status vita_decrypt_game(const char *game_dir, const vita_keys *keys, const char *license_path,
                              vita_progress_fn progress, void *context, vita_error *error);

#ifdef __cplusplus
}
#endif

#endif
