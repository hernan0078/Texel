# vita-crypto

A C library that decrypts an installed PlayStation Vita game on the device.
It uses the game's NoNpDrm license and a keys file the player imports. Without
it, protected games need Vita3K on a computer ("Other → Decrypt All SELF").

- **PFS:** decrypts the game data listed in `sce_pfs/files.db` and
  `unicv.db`, in place and one file at a time. Each file goes to `<file>.texel-tmp`
  and is then renamed over the original, so free space is only needed for the
  largest file. A journal (`.texel-vita-decrypt`) makes the run restartable after
  a cancel or crash. Afterwards `sce_pfs` is removed.
- **SELF:** `eboot.bin`, `*.suprx`, `*.skprx` and `*.self` become the plain
  SELFs Vita3K's "Decrypt All SELF" writes. Texel's Vita engine
  (`Tools/vita-core/guest_image.c`) loads these, and they pass
  `prepare_game.py`'s layout check.
- **Crypto:** CommonCrypto only, plus the system zlib for compressed segments.
  Plain C with no generated code.

API: `vita_crypto.h`. Keys file: `KEYS.md`. Sources and licenses: `NOTICE.md`.

```c
vita_keys *keys; vita_error err;
if (vita_keys_load_file(keys_path, &keys, &err) == VITA_OK) {
    char missing[1024];
    if (vita_keys_missing(keys, VITA_KEYSET_GAME, missing, sizeof missing)) { /* show `missing` */ }
    vita_status s = vita_decrypt_game(game_dir, keys, NULL /* sce_sys/package/work.bin */, on_progress, ctx, &err);
    vita_keys_free(keys);
}
```

## Build and test on the Mac

```sh
cd Tools/vita-crypto
clang -std=gnu11 -Wall -Wextra -Wno-unused-parameter -g -O1 -fsanitize=address,undefined \
  -o /tmp/test_vita_crypto test_vita_crypto.c vc_common.c vc_self.c vc_pfs.c vc_game.c -lz
/tmp/test_vita_crypto /tmp/vita-crypto-test
```

The test uses only made-up keys. It builds synthetic encrypted games and SELFs
with its own encryptors, runs the decryptor and compares every byte. It covers
the following:

- the keys parser (comments, case, spacing, short, long and non-hex values,
  missing names);
- fake and real licenses, and sealedkey;
- NPDRM SELFs for each key range and both license-key generations, user SELFs,
  compressed and plain segments, a wrong klicensee, a missing key and a
  truncated file;
- PFS with and without a files.db salt, table versions 1 and 2, multi-page
  signature tables, odd tails, empty and in-clear files, case-insensitive
  matching and a blank unicv.db page;
- cancel and resume, a crash between a rename and the journal entry (after
  every file), stray temporary files, resuming with another license, a wrong
  license, a content ID mismatch, a corrupt sector and a missing file.

Set `VITA_CRYPTO_KEEP=1` to keep the test folders. Each folder then also gets
`<folder>.selfs/` with the SELFs as they were before SELF decryption, to check
against `Tools/vita-core/prepare_game.py`.

## Build for iOS

```sh
for f in vc_common.c vc_self.c vc_pfs.c vc_game.c; do
  xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -std=gnu11 -O2 -c $f -o /tmp/${f%.c}.o
done
```

## Limits

- Only game data and DLC (`unicv.db`, image types 1 and 4) are handled. Save
  data and add-on roots (`icv.db`) return `VITA_ERR_UNSUPPORTED_FORMAT`.
- Real console-bound licenses return `VITA_ERR_UNSUPPORTED_LICENSE`.
- The files.db B-tree page hashes are not checked. The header ICV and every
  data sector's HMAC are.
- So far everything has been checked against synthetic data built from the
  formats. Real games still need to be tried with the owner's own keys.
