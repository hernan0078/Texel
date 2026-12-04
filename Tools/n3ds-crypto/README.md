# n3ds-crypto

A C library that decrypts encrypted Nintendo 3DS games on the iPhone with the
`aes_keys.txt` the player imports (Settings › System files › Nintendo 3DS).
Texel's 3DS engine (Azahar) refuses encrypted NCCH content ("Encrypted NCCH
are not supported"), so Play decrypts the game once and then starts it
(`Texel/Import/N3DSDecryption.swift`).

- **.3ds / .cci (NCSD) and .cxi / .app (NCCH):** decrypted in place, same
  size, every encrypted partition. Before any byte is written the ExHeader,
  ExeFS (header and every file) and RomFS superblock hashes are checked on the
  decrypted data in memory, so a wrong key changes nothing. A journal
  (`.<name>.texel-3ds-decrypt` next to the file) records each 2 MB chunk with
  a hash of every 4 KB page before it is written, so a cancelled, killed or
  power-cut run resumes without decrypting anything twice (CTR is its own
  inverse). At the end each NCCH is marked decrypted as GodMode9 does
  (NoCrypto set, crypto method 0, fixed-key and seed flags cleared) and the
  hashes are checked again on disk.
- **.cia:** title key from the ticket (`slot0x3DKeyX` + `commonN`, IV = title
  ID), each content with AES-CBC (IV = content index), each content's NCCH,
  TMD content hashes checked. Output is either the decrypted .cia (TMD
  "encrypted" flags cleared, content and content-info hashes updated) or only
  the game program as a .cxi. Azahar's loader has no .cia loader, so Texel
  uses the .cxi and points the library at it. The output is written to
  `<out>.texel-tmp` after a free-space check and renamed at the end.
- **Seed crypto:** the seed comes from a `seeddb.bin` (optional system file),
  checked against the NCCH's seed hash. Without it: `N3DS_ERR_NEEDS_SEED`.
- **Keys used:** `generatorConstant`, `slot0x2CKeyX`, and per crypto method
  `slot0x25KeyX` (7.x), `slot0x18KeyX` (New 3DS 9.3), `slot0x1BKeyX` (New 3DS
  9.6); for .cia also `slot0x3DKeyX` and `common0`..`common5`. A missing key
  is named in the error.

API: `n3ds_crypto.h`. Sources and licenses: `NOTICE.md`.

```c
n3ds_keys *keys; n3ds_error err;
if (n3ds_keys_load_file(aes_keys_path, &keys, &err) == N3DS_OK) {
    n3ds_status s = n3ds_decrypt_in_place(game_path, keys, seeddb_path_or_NULL, on_progress, ctx, &err);
    // .cia: n3ds_decrypt_cia(cia_path, cxi_path, N3DS_CIA_OUTPUT_CXI, keys, seeddb, on_progress, ctx, &err);
    n3ds_keys_free(keys);
}
```

## Build and test on the Mac

```sh
cd Tools/n3ds-crypto
clang -std=gnu11 -Wall -Wextra -g -O1 -fsanitize=address,undefined -o /tmp/test_n3ds_crypto \
  test_n3ds_crypto.c n3ds_fixture.c n3c_common.c n3c_ncch.c n3c_inplace.c n3c_cia.c
/tmp/test_n3ds_crypto /tmp/n3ds-crypto-test
```

The test uses only made-up keys (`n3ds_fixture.c`). It builds synthetic
cartridge images (partitions 0, 1 and 7), programs and .cia files, encrypts
them with the library's inverse path (`n3ds_encrypt_in_place`, plus AES-CBC
for .cia contents and the title key), decrypts them and compares every byte:

- the keys parser (sections, comments, CRLF, case, bad values) and the
  scrambler against a 128-bit integer version;
- AES-CTR against per-block ECB, across a 128-bit carry and at byte offsets;
- crypto methods 0x00, 0x01, 0x0A and 0x0B, NCCH versions 0, 1 and 2, seed
  crypto, .3ds and .cxi; decrypting twice changes nothing;
- a simulated crash at every chunk (before the write, after it, and a torn
  half-written chunk), a second crash during the repair, crashes before and
  after the header update, cancel and continue, a resume without a key, and a
  file changed under its journal;
- missing keys (named), wrong keys and a damaged RomFS (nothing written), a
  truncated file, a file that isn't a 3DS game, no seed, a wrong seed;
- .cia to .cia and to .cxi, replacing the .cia in place, missing and wrong
  common keys, cancel (no temporary left), a damaged content.

The Swift side has its own tests in `TexelSyncTests/N3DSDecryptionTests.swift`.

## Build for iOS

```sh
for f in n3c_common.c n3c_ncch.c n3c_inplace.c n3c_cia.c; do
  xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=18.0 -std=gnu11 -O2 -c $f -o /tmp/${f%.c}.o
done
```

## Limits

- A .cia restarts from the beginning after a cancel (the .cia itself is never
  changed until the .cxi is complete).
- System titles with fixed-key crypto (the fixed system key) and DSiWare are
  not supported; updates and DLC can't be turned into a startable .cxi.
- The NCCH and TMD RSA signatures are not checked (and are invalid after
  decryption, as with every decryption tool); Azahar doesn't check them.
