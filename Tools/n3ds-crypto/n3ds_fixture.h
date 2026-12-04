// SPDX-License-Identifier: GPL-3.0-or-later
// Synthetic 3DS games for tests, built with MADE-UP keys (never real ones).
#ifndef TEXEL_N3DS_FIXTURE_H
#define TEXEL_N3DS_FIXTURE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { N3DS_FIXTURE_CCI = 0, N3DS_FIXTURE_CXI = 1, N3DS_FIXTURE_CIA = 2 };

// Writes the made-up keys file text (every key the decryptor can use, plus
// :RSA/:ECC sections and comments) to `keys`. 8 KB is enough. Returns 0.
int n3ds_fixture_keys(char *keys, size_t capacity);

// Builds a synthetic game:
//   N3DS_FIXTURE_CCI: a cartridge image with partitions 0 (program), 1 (manual) and 7 (update data);
//   N3DS_FIXTURE_CXI: one program;
//   N3DS_FIXTURE_CIA: a .cia with a program (content 0) and a manual (content 1), contents AES-CBC encrypted.
// `plain_path` gets the expected result of decrypting it (for a .cia: the decrypted .cia; `cxi_path`, if not NULL,
// the decrypted program alone). `encrypted_path` gets the game encrypted with `method` (0x00, 0x01, 0x0A, 0x0B),
// NCCH version `version` (0, 1 or 2), and seed crypto when `seed` (16 bytes) is not NULL; `seeddb_path`, if not
// NULL, gets a seeddb.bin holding that seed. `title` names the game in its icon. `romfs_bytes` sizes the program's
// RomFS (0: 300 KB). Returns 0 on success.
// Sets the title ID the next fixtures use (default 0x0004000000ABC100).
void n3ds_fixture_set_program_id(uint64_t id);

int n3ds_fixture_make(int kind, const char *encrypted_path, const char *plain_path, const char *cxi_path,
                      uint8_t method, uint16_t version, const uint8_t *seed, const char *seeddb_path,
                      const char *title, size_t romfs_bytes);

#ifdef __cplusplus
}
#endif

#endif
