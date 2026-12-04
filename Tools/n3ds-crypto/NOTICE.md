# Sources and credits

n3ds-crypto is part of Texel and is licensed under GPL-3.0-or-later. It
contains no Nintendo 3DS keys: every key is looked up by name in the player's
own `aes_keys.txt` (Azahar's format). The fixed system key and the common
KeyYs that some of the projects below embed were left out on purpose; the
tests use made-up keys (`n3ds_fixture.c`).

| Part | Source | License | How it was used |
|---|---|---|---|
| NCCH keys, counters and encrypted ranges (`n3c_ncch.c`) | [GodMode9](https://github.com/d0k3/GodMode9) `arm9/source/game/ncch.c` (`GetNcchCtr`, `SetNcchKey`, `CryptNcch`) | GPL-2.0 | Ported to C: key slots per crypto method, seed KeyY, fixed key, the ExeFS split (icon and banner and file padding with the primary key, other files with the secondary key), the "decrypted" flags (`CryptNcch` with `NCCH_NOCRYPTO`). |
| .cia handling (`n3c_cia.c`) | GodMode9 `game/cia.c`, `game/tmd.c` (`GetTmdCtr`, `FixTmdHashes`), `game/ticketdb.c` (`CryptTitleKey`), `utils/gameutil.c` (`CryptCiaFile`, `CryptNcchNcsdBossFirmFile`) | GPL-2.0 | Section layout, content IV, title key IV, TMD updates after decryption. |
| NCSD partitions | GodMode9 `game/ncsd.c`, `game/ncsd.h` | GPL-2.0 | Header layout. |
| AES key scrambler and keys-file format (`n3c_common.c`) | [Azahar](https://github.com/azahar-emu/azahar) `src/core/hw/aes/key.cpp`, `arithmetic128.cpp` | GPL-2.0-or-later / GPL-3.0-or-later | `NormalKey = ROL128((ROL128(KeyX, 2) XOR KeyY) + C, 87)`, `name=hex` lines, `:AES` sections, `commonN` names. |
| NCCH header bits Azahar checks | Azahar `src/core/file_sys/ncch_container.h/.cpp` | GPL-2.0-or-later | The output must have `no_crypto` (flags[7] bit 2) set, the only check Azahar makes before refusing a game. |
| Formats | [3dbrew](https://www.3dbrew.org/): NCSD, NCCH, ExeFS, CIA, Ticket, Title metadata, Certificates, AES Registers | documentation | Field offsets, counter layouts, seed check hash, seeddb.bin. |
| Counters (cross-check) | [ctrtool](https://github.com/3DSGuy/Project_CTR) `ncch_get_counter` | MIT | Same counter layout as GodMode9 for NCCH versions 0, 1 and 2. |

Crypto comes from Apple's CommonCrypto (AES-ECB, AES-CBC, SHA-256), with
AES-CTR built here on AES-ECB with a full 128-bit counter.
