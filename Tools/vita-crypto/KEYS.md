# Vita keys file

Texel does not include any PlayStation Vita keys. To decrypt a protected game
on the phone, the player imports a plain-text keys file. The format works like
Switch `prod.keys`:

```
# comment (also ';')
pfs_keygen_key = 00112233445566778899AABBCCDDEEFF
self_app_key_rev0 = 0011... (64 hex digits)
```

- One `name = hex` per line. Names are not case-sensitive.
- Hex may be upper or lower case and may contain spaces.
- Blank lines, comments, and names the library does not know are ignored.
- A known name with the wrong number of digits or a non-hex character stops
  parsing with `VITA_ERR_KEYS_FILE`. The error gives the line number and the
  expected length.
- If a name appears twice, the last value wins.
- `vita_keys_missing(keys, sets, …)` lists the absent names for a set of keys,
  for example to show them in the import screen.
- During decryption, a missing key fails with `VITA_ERR_MISSING_KEY`. The
  message names the exact key.

The "Source name" column gives the name each key has in the project the
algorithm was ported from. This is only so the player can tell which value
goes where. Texel never needs or stores the values.

## PFS game data (`VITA_KEYSET_PFS`, required when the folder has `sce_pfs`)

| Name | Bytes | Use | Source name |
|---|---|---|---|
| `pfs_keygen_key` | 16 | Stands in for F00D's "keygen" step: the AES key is AES-128-ECB-decrypt(this, klicensee) | psvpfsparser `F00DNativeKeyEncryptor` `contract_key0` |
| `pfs_hmac_key0` | 20 | HMAC-SHA1 key that derives the per-file tweak mask (from dbseed or salts) | psvpfsparser `PfsKeys` `hmac_key0` |
| `pfs_hmac_key1` | 20 | HMAC-SHA1 key that derives the per-file integrity secret | psvpfsparser `PfsKeys` `hmac_key1` |
| `pfs_secret_iv` | 16 | CBC IV used when deriving the secret | psvpfsparser `PfsKeys` `iv0` |

## Application SELFs: eboot.bin and game modules (`VITA_KEYSET_SELF_APP`, required)

The license layer is selected by the SELF's key revision: revisions 0 and 1 use
`_0`, and revision 2 and above use `_1`.

| Name | Bytes | Use | Source |
|---|---|---|---|
| `npdrm_klic_key_0` | 16 | Decrypts the klicensee for key revisions 0 and 1 | Vita3K `register_keys` `KeyType::NPDRM`, rev 0 |
| `npdrm_klic_iv_0` | 16 | IV for the above, also used for the metadata layer | ″ |
| `npdrm_klic_key_1` | 16 | Same, for key revision 2 and above | Vita3K `KeyType::NPDRM`, rev 1 |
| `npdrm_klic_iv_1` | 16 | ″ | ″ |

The metadata keys (AES-256-CBC) are picked by the SELF's key revision and system
version. The ranges are those of Vita3K's `register_keys(…, 1)`, as used by
`decrypt_fself`:

| Name (key 32 bytes, iv 16 bytes) | Key revision | System version |
|---|---|---|
| `self_app_key_rev0_legacy` / `self_app_iv_rev0_legacy` | 0 | up to 0x16920000000 (firmware 1.692) |
| `self_app_key_rev0` / `self_app_iv_rev0` | 0 | 0x18000000000 (1.80) and later |
| `self_app_key_rev1` / `self_app_iv_rev1` | 1 | any |
| `self_app_key_rev2` / `self_app_iv_rev2` | 2 | any |
| `self_app_key_rev3` / `self_app_iv_rev3` | 3 | any |
| `self_app_key_rev4` / `self_app_iv_rev4` | 4 | any |
| `self_app_key_rev5` / `self_app_iv_rev5` | 5 | any |

## User SELFs without NPDRM (`VITA_KEYSET_SELF_USER`, optional)

These are only needed if a game ships a module of SELF type `0x0D` (user) that
is not an NPDRM application. Each key is 32 bytes and each iv 16 bytes.

| Name | Key revision | System version |
|---|---|---|
| `self_user_key_rev0_legacy` / `self_user_iv_rev0_legacy` | 0 | 0x10300000000 to 0x16920000000 |
| `self_user_key_rev0` / `self_user_iv_rev0` | 0 | 0x18000000000 and later |
| `self_user_key_rev1` … `self_user_key_rev5` (and the matching `_iv_`) | 1 to 5 | up to 0xFFF00000000 |

## sealedkey (`VITA_KEYSET_SEALEDKEY`, optional)

`vita_sealedkey_decrypt()` uses these keys to read `sce_sys/sealedkey`. Game
data takes its klicensee from the license, so game decryption does not need
them.

| Name | Bytes | Use | Source name |
|---|---|---|---|
| `sealedkey_hmac_key` | 16 | HMAC-SHA256 check of the first 0x30 bytes | psvpfsparser `sealedkey_retail_key` |
| `sealedkey_enc_key` | 16 | AES-128-CBC key for the sealed klicensee | psvpfsparser `PFS_EncKey` |

## Not keys

The klicensee is not in this file. It comes from the game's own NoNpDrm
license (`sce_sys/package/work.bin` or an attached `.rif`), where it is stored
in clear at offset 0x50. Console-bound retail licenses hold it encrypted for a
single console, so the library returns `VITA_ERR_UNSUPPORTED_LICENSE` for them.
