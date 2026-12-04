// SPDX-License-Identifier: GPL-3.0-or-later
// Texel 3DS game decryption: cartridge images (.3ds/.cci), programs (.cxi/.app)
// and installable archives (.cia), with the AES keys file the player imports
// (Azahar's aes_keys.txt). No key material is compiled into this library.
// See README.md for the formats and NOTICE.md for sources.
#ifndef TEXEL_N3DS_CRYPTO_H
#define TEXEL_N3DS_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum n3ds_status {
    N3DS_OK = 0,
    N3DS_ERR_INVALID_ARGUMENT = 1,
    N3DS_ERR_IO = 2,                 // read/write/rename failed (message has the path and errno text)
    N3DS_ERR_NO_MEMORY = 3,
    N3DS_ERR_KEYS_FILE = 4,          // keys file can't be read
    N3DS_ERR_MISSING_KEY = 5,        // a key this game needs is not in the keys file (message names it)
    N3DS_ERR_NEEDS_SEED = 6,         // seed crypto: no (or a wrong) seed for this title in seeddb.bin
    N3DS_ERR_UNSUPPORTED_FORMAT = 7, // not a 3DS game file, or a kind Texel can't decrypt or run
    N3DS_ERR_NO_SPACE = 8,           // not enough free space ("needs N MB free" in the message)
    N3DS_ERR_CORRUPT = 9,            // hash mismatch (wrong key or damaged file), truncated or malformed file
    N3DS_ERR_CANCELLED = 10          // progress callback asked to stop; call again to continue
} n3ds_status;

typedef struct n3ds_error {
    n3ds_status code;
    char message[512];
} n3ds_error;

const char *n3ds_status_name(n3ds_status status);

// ---------------------------------------------------------------- keys file

typedef struct n3ds_keys n3ds_keys;

// Parses Azahar's aes_keys.txt: "name=hex" lines, ':AES' / ':RSA' / ':ECC'
// section headers (only lines outside a section or under :AES are read) and
// '#' comments. 16-byte values are kept by name (case-insensitive); anything
// else is ignored, so a file Azahar accepts always parses.
n3ds_status n3ds_keys_parse(const char *text, size_t length, n3ds_keys **out, n3ds_error *error);
n3ds_status n3ds_keys_load_file(const char *path, n3ds_keys **out, n3ds_error *error);
void n3ds_keys_free(n3ds_keys *keys);

// The 16-byte key called `name`, or NULL.
const uint8_t *n3ds_keys_get(const n3ds_keys *keys, const char *name);

// Writes the comma-separated names of the keys every encrypted game needs
// (generatorConstant, slot0x2CKeyX) and that `keys` lacks. With `all`, also
// the newer-game and .cia keys (slot0x25KeyX, slot0x18KeyX, slot0x1BKeyX,
// slot0x3DKeyX, common0, common1). Returns how many are missing.
size_t n3ds_keys_missing(const n3ds_keys *keys, int all, char *buffer, size_t capacity);

// Number of 16-byte keys read (0 means the text named none).
size_t n3ds_keys_count(const n3ds_keys *keys);

// ---------------------------------------------------------------- inspecting

typedef enum n3ds_format {
    N3DS_FORMAT_UNKNOWN = 0,
    N3DS_FORMAT_NCSD = 1, // cartridge image (.3ds, .cci)
    N3DS_FORMAT_NCCH = 2, // one program or archive (.cxi, .cfa, .app)
    N3DS_FORMAT_CIA = 3   // installable archive (.cia)
} n3ds_format;

typedef struct n3ds_file_info {
    n3ds_format format;
    int encrypted;        // 1 if any NCCH (or CIA content) is still encrypted
    int uses_seed;        // 1 if a readable encrypted NCCH uses seed crypto (CIA contents: only once decrypted)
    int partly_decrypted; // 1 if an in-place run stopped part way (its journal is next to the file)
    uint64_t title_id;    // program ID of the first NCCH, or the CIA's title ID
} n3ds_file_info;

n3ds_status n3ds_inspect(const char *path, n3ds_file_info *info, n3ds_error *error);

// ---------------------------------------------------------------- decrypting

// Return nonzero to cancel. `done` and `total` are bytes of work.
typedef int (*n3ds_progress_fn)(void *context, uint64_t done, uint64_t total);

// Decrypts a cartridge image (NCSD) or a lone NCCH in place: same size, every
// encrypted partition, chunk by chunk. Before anything is written, the
// ExHeader, ExeFS and RomFS hashes are checked on the decrypted data in memory,
// so a wrong key changes nothing. A journal (".<name>.texel-3ds-decrypt" next to
// the file) lets a cancelled, killed or power-cut run continue where it stopped
// without decrypting any byte twice. At the end each NCCH is marked decrypted
// as GodMode9 does (NoCrypto set, crypto method 0, fixed-key and seed flags
// cleared) and the hashes are checked again on disk. `seeddb_path` (may be
// NULL) is a seeddb.bin for games that use seed crypto. A file that is already
// decrypted returns N3DS_OK without changes.
n3ds_status n3ds_decrypt_in_place(const char *path, const n3ds_keys *keys, const char *seeddb_path,
                                  n3ds_progress_fn progress, void *context, n3ds_error *error);

typedef enum n3ds_cia_output {
    N3DS_CIA_OUTPUT_CIA = 0, // the whole .cia, decrypted: contents in clear, TMD "encrypted" flags cleared,
                             // content hashes and content-info hashes updated (as GodMode9's "decrypt" does)
    N3DS_CIA_OUTPUT_CXI = 1  // only the game program (content 0) as a decrypted .cxi, which Azahar's loader
                             // starts directly (it has no loader for .cia files)
} n3ds_cia_output;

// Decrypts a .cia: the title key from the ticket (slot0x3DKeyX + commonN),
// each content with AES-CBC (IV = content index), then each content's NCCH.
// The TMD hash of every content is checked. Output goes to "<out_path>.texel-tmp"
// and is renamed to `out_path` at the end (`out_path` may equal `cia_path` to
// replace it). Free space for the output is checked first. A cancelled run
// deletes its temporary file; the next run starts again (the .cia is untouched).
n3ds_status n3ds_decrypt_cia(const char *cia_path, const char *out_path, n3ds_cia_output output,
                             const n3ds_keys *keys, const char *seeddb_path,
                             n3ds_progress_fn progress, void *context, n3ds_error *error);

// ---------------------------------------------------------------- tests

// The inverse of n3ds_decrypt_in_place, for tests and round-trip checks: every
// decrypted NCCH in the file is encrypted in place with crypto method `method`
// (0x00, 0x01, 0x0A or 0x0B) and, when `seed` is not NULL, seed crypto with
// that 16-byte seed (the header's seed check hash is set to match).
n3ds_status n3ds_encrypt_in_place(const char *path, const n3ds_keys *keys, uint8_t method, const uint8_t *seed,
                                  n3ds_error *error);

#ifdef __cplusplus
}
#endif

#endif
