# Sources and credits

vita-crypto is part of Texel and is licensed under GPL-3.0-or-later. It
contains no PlayStation Vita keys. Every key constant from the projects below
was replaced by a named lookup in the player's keys file (see KEYS.md).

| Part | Source | License | How it was used |
|---|---|---|---|
| SELF to plain SELF (`vc_self.c`) | [Vita3K](https://github.com/Vita3K/Vita3K) `vita3k/packages/src/sce_utils.cpp` (`get_segments`, `decrypt_fself`, `register_keys` key selection) and `include/packages/sce_types.h` | GPL-2.0-or-later | Ported to C. The output layout matches Vita3K's "Decrypt All SELF", including its `section_info_offset` formula. |
| SELF format research | TeamMolecule [sceutils](https://github.com/TeamMolecule/sceutils), which Vita3K credits | (credited by Vita3K) | Indirectly, through Vita3K |
| Plain SELF header layout | vitasdk [vita-toolchain](https://github.com/vitasdk/vita-toolchain) `src/self.h` and `vita-make-fself.c` | MIT | Structure layout |
| RIF layout | Vita3K `packages/license.h` | GPL-2.0-or-later | Field offsets |
| NoNpDrm "fake license" account ID | NoNpDrm and [pkg2zip](https://github.com/mmozeiko/pkg2zip) (its zRIF dictionary ends with this ID) | pkg2zip: Unlicense | Detecting licenses whose klicensee is stored in clear |
| PFS (`vc_pfs.c`, `vc_game.c`) | PFS, files.db and unicv.db as described on the [Vita developer wiki](https://wiki.henkaku.xyz/vita/PFS) and as handled by psvpfsparser ([Vita3K/psvpfsparser](https://github.com/Vita3K/psvpfsparser), originally by motoharu-gosuto), which Vita3K uses for installs | psvpfsparser has **no license** | Written independently from the file formats and algorithms. No psvpfsparser code was copied. The table-to-file matching (by the first sector's signature) uses the same approach. |

Crypto comes from Apple's CommonCrypto (AES-ECB/CBC, HMAC-SHA1/SHA256,
SHA-256), with AES-CTR built here on top of AES-ECB. Compressed SELF segments
are inflated with the system zlib.
