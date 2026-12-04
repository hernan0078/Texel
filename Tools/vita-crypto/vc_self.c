// SPDX-License-Identifier: GPL-3.0-or-later
// NPDRM / user SELF -> plain SELF, matching Vita3K's "Decrypt All SELF".
//
// Ported to C from Vita3K (vita3k/packages/src/sce_utils.cpp: get_segments,
// decrypt_fself; include/packages/sce_types.h), GPL-2.0-or-later, which credits
// TeamMolecule's sceutils. The output wrapper follows vitasdk's
// vita-make-fself (MIT) as Vita3K uses it. Every key constant of the original
// became a lookup into the player's keys file (see KEYS.md).
#include "vc_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

enum {
    SCE_HEADER_SIZE = 32,
    SELF_HEADER_SIZE = 88,
    APPINFO_SIZE = 32,
    ELF_HEADER_SIZE = 52,
    PHDR_SIZE = 32,
    SEGMENT_INFO_SIZE = 32,
    METADATA_INFO_SIZE = 64,
    METADATA_HEADER_SIZE = 32,
    METADATA_SECTION_SIZE = 48,
    FSELF_HEADER_LEN = 0x1000,
    SELF_TYPE_KERNEL = 0x07, SELF_TYPE_APP = 0x08, SELF_TYPE_BOOT = 0x09, SELF_TYPE_SECURE = 0x0B, SELF_TYPE_USER = 0x0D,
};

// Which metadata key applies, as in Vita3K's register_keys(…, 1) table for
// application and user SELFs: first entry whose revision matches and whose
// system-version range contains the SELF's version.
typedef struct key_range {
    uint8_t self_type;
    uint8_t revision;
    uint64_t min_version, max_version;
    const char *key, *iv;
} key_range;

static const key_range METADATA_KEYS[] = {
    {SELF_TYPE_APP, 0, 0, UINT64_C(0x16920000000), "self_app_key_rev0_legacy", "self_app_iv_rev0_legacy"},
    {SELF_TYPE_APP, 0, UINT64_C(0x18000000000), UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev0", "self_app_iv_rev0"},
    {SELF_TYPE_APP, 1, 0, UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev1", "self_app_iv_rev1"},
    {SELF_TYPE_APP, 2, 0, UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev2", "self_app_iv_rev2"},
    {SELF_TYPE_APP, 3, 0, UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev3", "self_app_iv_rev3"},
    {SELF_TYPE_APP, 4, 0, UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev4", "self_app_iv_rev4"},
    {SELF_TYPE_APP, 5, 0, UINT64_C(0xFFFFFFFFFFFFFFFF), "self_app_key_rev5", "self_app_iv_rev5"},
    {SELF_TYPE_USER, 0, UINT64_C(0x10300000000), UINT64_C(0x16920000000), "self_user_key_rev0_legacy", "self_user_iv_rev0_legacy"},
    {SELF_TYPE_USER, 0, UINT64_C(0x18000000000), UINT64_C(0xFFFFFFFFFFFFFFFF), "self_user_key_rev0", "self_user_iv_rev0"},
    {SELF_TYPE_USER, 1, 0, UINT64_C(0xFFF00000000), "self_user_key_rev1", "self_user_iv_rev1"},
    {SELF_TYPE_USER, 2, 0, UINT64_C(0xFFF00000000), "self_user_key_rev2", "self_user_iv_rev2"},
    {SELF_TYPE_USER, 3, 0, UINT64_C(0xFFF00000000), "self_user_key_rev3", "self_user_iv_rev3"},
    {SELF_TYPE_USER, 4, 0, UINT64_C(0xFFF00000000), "self_user_key_rev4", "self_user_iv_rev4"},
    {SELF_TYPE_USER, 5, 0, UINT64_C(0xFFF00000000), "self_user_key_rev5", "self_user_iv_rev5"},
};

typedef struct segment_key {
    uint32_t index;   // program header index
    uint8_t key[16], iv[16];
} segment_key;

int vita_self_is_encrypted(const uint8_t *data, size_t length)
{
    if (!data || length < 0x80 || memcmp(data, "SCE\0", 4) || vc_le32(data + 4) != 3) return -1;
    uint64_t infos = vc_le64(data + 88);
    if (!vc_within(length, infos, SEGMENT_INFO_SIZE)) return -1;
    // Vita3K's test: the first segment's encryption field is not "plain" (2).
    return vc_le64(data + infos + 24) != 2;
}

static const key_range *find_metadata_key(uint32_t self_type, uint8_t revision, uint64_t version)
{
    for (size_t i = 0; i < sizeof(METADATA_KEYS) / sizeof(METADATA_KEYS[0]); ++i) {
        const key_range *k = &METADATA_KEYS[i];
        if (k->self_type == self_type && k->revision == revision && version >= k->min_version && version <= k->max_version)
            return k;
    }
    return NULL;
}

// Decrypts the metadata block and returns the per-segment AES-CTR keys.
static vita_status read_segment_keys(const uint8_t *in, size_t length, const vita_keys *keys, const uint8_t *klic,
                                     segment_key **out, size_t *count, vita_error *error)
{
    *out = NULL;
    *count = 0;
    uint8_t revision = in[9];
    uint32_t metadata_offset = vc_le32(in + 12);
    uint64_t header_length = vc_le64(in + 16);
    uint64_t appinfo = vc_le64(in + 56);
    uint32_t self_type = vc_le32(in + appinfo + 12);
    uint64_t version = vc_le64(in + appinfo + 16);
    if (header_length < metadata_offset ||
        header_length - metadata_offset < 48 + METADATA_INFO_SIZE + METADATA_HEADER_SIZE || header_length > length)
        return vc_fail(error, VITA_ERR_CORRUPT, "Invalid SELF metadata size.");

    const key_range *range = find_metadata_key(self_type, revision, version);
    if (!range) {
        if (self_type != SELF_TYPE_APP && self_type != SELF_TYPE_USER)
            return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "SELF type 0x%x is not a game executable.", self_type);
        return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT,
                       "No SELF key exists for key revision %u and system version 0x%llx.", revision,
                       (unsigned long long)version);
    }
    const uint8_t *meta_key = vc_key(keys, range->key, 32, error);
    const uint8_t *meta_iv = vc_key(keys, range->iv, 16, error);
    if (!meta_key || !meta_iv) return VITA_ERR_MISSING_KEY;

    const uint8_t *meta = in + metadata_offset + 48;
    size_t meta_len = (size_t)(header_length - metadata_offset - 48);
    uint8_t info[METADATA_INFO_SIZE];
    if (self_type == SELF_TYPE_APP) {
        static const uint8_t zero[16];
        if (!klic || !memcmp(klic, zero, 16))
            return vc_fail(error, VITA_ERR_NO_LICENSE, "This executable needs the game's license key (klicensee).");
        int np = revision >= 2 ? 1 : 0;
        const uint8_t *np_key = vc_key(keys, np ? "npdrm_klic_key_1" : "npdrm_klic_key_0", 16, error);
        const uint8_t *np_iv = vc_key(keys, np ? "npdrm_klic_iv_1" : "npdrm_klic_iv_0", 16, error);
        if (!np_key || !np_iv) return VITA_ERR_MISSING_KEY;
        uint8_t predec[16];
        if (vc_aes_cbc(false, np_key, 16, np_iv, klic, predec, 16) ||
            vc_aes_cbc(false, predec, 16, np_iv, meta, info, METADATA_INFO_SIZE))
            return vc_fail(error, VITA_ERR_CORRUPT, "Could not decrypt the SELF license layer.");
    } else {
        memcpy(info, meta, METADATA_INFO_SIZE);
    }
    uint8_t plain[METADATA_INFO_SIZE];
    if (vc_aes_cbc(false, meta_key, 32, meta_iv, info, plain, METADATA_INFO_SIZE))
        return vc_fail(error, VITA_ERR_CORRUPT, "Could not decrypt the SELF metadata.");
    for (int i = 16; i < 32; ++i)
        if (plain[i] || plain[i + 32])
            return vc_fail(error, self_type == SELF_TYPE_APP ? VITA_ERR_WRONG_LICENSE : VITA_ERR_CORRUPT,
                           self_type == SELF_TYPE_APP
                               ? "The executable did not decrypt: the license or the SELF keys do not match this game."
                               : "The executable did not decrypt: the SELF keys do not match it.");

    size_t body_len = meta_len - METADATA_INFO_SIZE;
    uint8_t *body = calloc(1, body_len);
    if (!body) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory decrypting SELF metadata.");
    size_t aligned = body_len & ~(size_t)15;
    if (vc_aes_cbc(false, plain, 16, plain + 32, meta + METADATA_INFO_SIZE, body, aligned)) {
        free(body);
        return vc_fail(error, VITA_ERR_CORRUPT, "Could not decrypt the SELF metadata body.");
    }
    uint32_t sections = vc_le32(body + 12), key_count = vc_le32(body + 16), opt_size = vc_le32(body + 20);
    uint64_t start = METADATA_HEADER_SIZE + (uint64_t)sections * METADATA_SECTION_SIZE;
    uint64_t vault = (uint64_t)key_count * 16;
    if (start > body_len || vault > body_len - start || opt_size > body_len - start - vault) {
        free(body);
        return vc_fail(error, VITA_ERR_CORRUPT, "Invalid SELF metadata section, key or optional header size.");
    }
    segment_key *list = calloc(sections ? sections : 1, sizeof(*list));
    if (!list) {
        free(body);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory decrypting SELF metadata.");
    }
    size_t n = 0;
    for (uint32_t i = 0; i < sections; ++i) {
        const uint8_t *s = body + METADATA_HEADER_SIZE + (size_t)i * METADATA_SECTION_SIZE;
        if (vc_le32(s + 32) != 3) continue; // AES-128-CTR sections only
        int32_t key_idx = (int32_t)vc_le32(s + 36), iv_idx = (int32_t)vc_le32(s + 40);
        if (key_idx < 0 || iv_idx < 0 || (uint32_t)key_idx >= key_count || (uint32_t)iv_idx >= key_count) {
            free(list);
            free(body);
            return vc_fail(error, VITA_ERR_CORRUPT, "Invalid SELF segment key index.");
        }
        list[n].index = vc_le32(s + 20);
        memcpy(list[n].key, body + start + 16 * (uint64_t)key_idx, 16);
        memcpy(list[n].iv, body + start + 16 * (uint64_t)iv_idx, 16);
        ++n;
    }
    memset(body, 0, body_len);
    free(body);
    *out = list;
    *count = n;
    return VITA_OK;
}

static vita_status inflate_all(const uint8_t *in, size_t in_len, uint8_t *out, size_t out_len, vita_error *error)
{
    z_stream z;
    memset(&z, 0, sizeof(z));
    if (inflateInit(&z) != Z_OK) return vc_fail(error, VITA_ERR_NO_MEMORY, "zlib could not start.");
    z.next_in = (Bytef *)in;
    z.avail_in = (uInt)in_len;
    z.next_out = out;
    z.avail_out = (uInt)out_len;
    int r = inflate(&z, Z_FINISH);
    size_t produced = z.total_out;
    inflateEnd(&z);
    if (r != Z_STREAM_END || produced != out_len)
        return vc_fail(error, VITA_ERR_CORRUPT, "A compressed SELF segment did not decompress to its declared size.");
    return VITA_OK;
}

vita_status vita_self_decrypt(const uint8_t *in, size_t length, const vita_keys *keys, const uint8_t *klic,
                              uint8_t **out, size_t *out_length, vita_error *error)
{
    if (!in || !out || !out_length) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No SELF given.");
    *out = NULL;
    *out_length = 0;
    int encrypted_flag = vita_self_is_encrypted(in, length);
    if (encrypted_flag < 0 || length < SCE_HEADER_SIZE + SELF_HEADER_SIZE)
        return vc_fail(error, VITA_ERR_CORRUPT, "Not a Vita SELF (or truncated).");
    if (in[8] != 0x40 || vc_le16(in + 10) != 1)
        return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "Not a Vita SELF executable.");
    uint64_t appinfo = vc_le64(in + 56), elf_offset = vc_le64(in + 64), phdr_offset = vc_le64(in + 72);
    uint64_t info_offset = vc_le64(in + 88);
    if (!vc_within(length, appinfo, APPINFO_SIZE) || !vc_within(length, elf_offset, ELF_HEADER_SIZE))
        return vc_fail(error, VITA_ERR_CORRUPT, "Truncated SELF header.");
    if (!encrypted_flag) {
        uint8_t *copy = malloc(length ? length : 1);
        if (!copy) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory.");
        memcpy(copy, in, length);
        *out = copy;
        *out_length = length;
        return VITA_OK;
    }
    const uint8_t *eh = in + elf_offset;
    if (memcmp(eh, "\177ELF\1\1", 6) || vc_le16(eh + 18) != 40)
        return vc_fail(error, VITA_ERR_CORRUPT, "The SELF does not hold an ARM ELF.");
    uint16_t phnum = vc_le16(eh + 44);
    uint32_t orig_phoff = vc_le32(eh + 28);
    if (!phnum || phnum > 64 || vc_le16(eh + 42) != PHDR_SIZE || !vc_within(length, phdr_offset, (uint64_t)phnum * PHDR_SIZE) ||
        !vc_within(length, info_offset, (uint64_t)phnum * SEGMENT_INFO_SIZE))
        return vc_fail(error, VITA_ERR_CORRUPT, "Invalid SELF program headers.");

    bool encrypted = false;
    for (uint16_t i = 0; i < phnum; ++i)
        if (vc_le32(in + info_offset + SEGMENT_INFO_SIZE * i + 24) == 1) encrypted = true;

    segment_key *seg_keys = NULL;
    size_t seg_count = 0;
    if (encrypted) {
        vita_status s = read_segment_keys(in, length, keys, klic, &seg_keys, &seg_count, error);
        if (s != VITA_OK) return s;
    }

    // Size the ELF: header + program headers, then each segment at its p_offset.
    uint64_t elf_size = ELF_HEADER_SIZE + (uint64_t)phnum * PHDR_SIZE;
    for (uint16_t i = 0; i < phnum; ++i) {
        const uint8_t *ph = in + phdr_offset + PHDR_SIZE * i;
        uint64_t end = (uint64_t)vc_le32(ph + 4) + vc_le32(ph + 16);
        if (vc_le32(ph + 16) && end > elf_size) elf_size = end;
    }
    if (elf_size > UINT64_C(0x40000000)) {
        free(seg_keys);
        return vc_fail(error, VITA_ERR_CORRUPT, "SELF segments are too large.");
    }
    uint8_t *elf = calloc(1, (size_t)elf_size);
    if (!elf) {
        free(seg_keys);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory decrypting a SELF.");
    }
    memcpy(elf, eh, ELF_HEADER_SIZE);
    memcpy(elf + ELF_HEADER_SIZE, in + phdr_offset, (size_t)phnum * PHDR_SIZE);
    uint64_t at = ELF_HEADER_SIZE + (uint64_t)phnum * PHDR_SIZE; // Vita3K's running ELF length
    vita_status status = VITA_OK;
    uint8_t *work = NULL;
    for (uint16_t i = 0; i < phnum && status == VITA_OK; ++i) {
        if (encrypted && i >= seg_count) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "Missing encrypted SELF segment metadata for segment %u.", i);
            break;
        }
        uint32_t idx = seg_count ? seg_keys[i].index : i;
        if (idx >= phnum) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "SELF metadata names segment %u of %u.", idx, phnum);
            break;
        }
        const uint8_t *ph = in + phdr_offset + PHDR_SIZE * idx;
        uint32_t p_offset = vc_le32(ph + 4), p_filesz = vc_le32(ph + 16);
        if (!p_filesz) continue;
        const uint8_t *info = in + info_offset + SEGMENT_INFO_SIZE * idx;
        uint64_t pos = vc_le64(info), size = vc_le64(info + 8);
        bool compressed = vc_le32(info + 16) == 2, plain = vc_le32(info + 24) != 1;
        if (!vc_within(length, pos, size) || p_offset < ELF_HEADER_SIZE + (uint64_t)phnum * PHDR_SIZE) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "SELF segment %u lies outside the file.", idx);
            break;
        }
        // Vita3K pads (or, for overlapping segments, cuts) the ELF to p_offset, then appends.
        at = p_offset;
        free(work);
        work = malloc(size ? (size_t)size : 1);
        if (!work) {
            status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory decrypting a SELF.");
            break;
        }
        if (!plain) {
            if (vc_aes_ctr(seg_keys[i].key, 16, seg_keys[i].iv, in + pos, work, (size_t)size)) {
                status = vc_fail(error, VITA_ERR_CORRUPT, "AES-CTR failed on SELF segment %u.", idx);
                break;
            }
        } else {
            memcpy(work, in + pos, (size_t)size);
        }
        uint64_t produced = compressed ? p_filesz : size;
        if (!vc_within(elf_size, at, produced)) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "SELF segment %u is larger than its program header.", idx);
            break;
        }
        if (compressed) status = inflate_all(work, (size_t)size, elf + at, p_filesz, error);
        else memcpy(elf + at, work, (size_t)size);
        at += produced;
    }
    free(work);
    if (seg_keys) memset(seg_keys, 0, seg_count * sizeof(*seg_keys));
    free(seg_keys);
    if (status != VITA_OK) {
        free(elf);
        return status;
    }
    elf_size = at > elf_size ? elf_size : at;

    // Wrap the ELF in the fake-SELF header Vita3K writes (vita-make-fself layout,
    // including Vita3K's section_info_offset formula).
    uint64_t section_info = (UINT64_C(0xE0) + PHDR_SIZE) * phnum;
    uint64_t sceversion = section_info + (uint64_t)SEGMENT_INFO_SIZE * phnum;
    uint64_t controlinfo = sceversion + 16;
    uint64_t header_end = controlinfo + 0x110 + 0x110 + 0x50;
    uint64_t total = FSELF_HEADER_LEN + elf_size;
    if (header_end > total || orig_phoff + (uint64_t)phnum * PHDR_SIZE > elf_size) {
        free(elf);
        return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "This SELF has too many segments (%u) for a plain SELF.", phnum);
    }
    uint8_t *self = calloc(1, (size_t)total);
    if (!self) {
        free(elf);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory writing a SELF.");
    }
    memcpy(self, "SCE\0", 4);
    vc_put32(self + 4, 3);
    vc_put16(self + 8, 0xC0);
    vc_put16(self + 10, 1);
    vc_put32(self + 12, 0x600);
    vc_put64(self + 16, FSELF_HEADER_LEN);
    vc_put64(self + 24, elf_size);
    vc_put64(self + 32, total);
    vc_put64(self + 48, 4);
    vc_put64(self + 56, 0x80);
    vc_put64(self + 64, 0xA0);
    vc_put64(self + 72, 0xE0);
    vc_put64(self + 88, section_info);
    vc_put64(self + 96, sceversion);
    vc_put64(self + 104, controlinfo);
    vc_put64(self + 112, 0x110 + 0x110 + 0x50);
    // App info: original authority ID, type 8 (application), version 1.0.
    vc_put64(self + 0x80, vc_le64(in + appinfo));
    vc_put32(self + 0x8C, 8);
    vc_put64(self + 0x90, UINT64_C(0x1000000000000));
    // ELF header.
    uint8_t *oh = self + 0xA0;
    memcpy(oh, "\177ELF\1\1\1", 7);
    vc_put16(oh + 16, vc_le16(elf + 16));
    vc_put16(oh + 18, 0x28);
    vc_put32(oh + 20, 1);
    vc_put32(oh + 24, vc_le32(elf + 24));
    vc_put32(oh + 28, 0x34);
    vc_put32(oh + 36, 0x05000000);
    vc_put16(oh + 40, 0x34);
    vc_put16(oh + 42, 0x20);
    vc_put16(oh + 44, phnum);
    for (uint16_t i = 0; i < phnum; ++i) {
        uint8_t *ph = self + 0xE0 + PHDR_SIZE * i;
        memcpy(ph, elf + orig_phoff + (size_t)vc_le16(elf + 42) * i, PHDR_SIZE);
        if (vc_le32(ph + 28) > 0x1000) vc_put32(ph + 28, 0x1000);
        uint8_t *si = self + section_info + SEGMENT_INFO_SIZE * i;
        vc_put64(si, FSELF_HEADER_LEN + (uint64_t)vc_le32(ph + 4));
        vc_put64(si + 8, vc_le32(ph + 16));
        vc_put64(si + 16, 1);
        vc_put64(si + 24, 2);
    }
    uint8_t *p = self + sceversion;
    vc_put32(p, 1);
    vc_put32(p + 8, 16);
    p += 16;
    vc_put32(p, 5), vc_put32(p + 4, 0x110), vc_put32(p + 8, 1);
    p += 0x110;
    vc_put32(p, 6), vc_put32(p + 4, 0x110), vc_put32(p + 8, 1), vc_put32(p + 16, 1);
    p += 0x110;
    vc_put32(p, 7), vc_put32(p + 4, 0x50);
    memcpy(self + FSELF_HEADER_LEN, elf, (size_t)elf_size);
    free(elf);
    *out = self;
    *out_length = (size_t)total;
    return VITA_OK;
}

vita_status vita_self_decrypt_file_in_place(const char *path, const vita_keys *keys, const uint8_t *klic,
                                            vita_error *error)
{
    if (!path) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No SELF path given.");
    int fd = open(path, O_RDONLY);
    if (fd < 0) return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", path, strerror(errno));
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size > (off_t)0x40000000) {
        close(fd);
        return vc_fail(error, VITA_ERR_CORRUPT, "%s is not a regular file of a sensible size.", path);
    }
    size_t length = (size_t)st.st_size;
    uint8_t *data = malloc(length ? length : 1);
    if (!data) {
        close(fd);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading %s.", path);
    }
    size_t got = 0;
    while (got < length) {
        ssize_t r = read(fd, data + got, length - got);
        if (r <= 0) break;
        got += (size_t)r;
    }
    close(fd);
    if (got != length) {
        free(data);
        return vc_fail(error, VITA_ERR_IO, "Cannot read %s.", path);
    }
    int state = vita_self_is_encrypted(data, length);
    if (state <= 0) {
        free(data);
        return state < 0 ? vc_fail(error, VITA_ERR_CORRUPT, "%s is not a Vita SELF.", path) : VITA_OK;
    }
    uint8_t *plain = NULL;
    size_t plain_len = 0;
    vita_status status = vita_self_decrypt(data, length, keys, klic, &plain, &plain_len, error);
    free(data);
    if (status != VITA_OK) {
        size_t used = strlen(error ? error->message : "");
        if (error && used + strlen(path) + 8 < sizeof(error->message))
            snprintf(error->message + used, sizeof(error->message) - used, " (%s)", path);
        return status;
    }
    char tmp[4096];
    if (snprintf(tmp, sizeof(tmp), "%s.texel-tmp", path) >= (int)sizeof(tmp)) {
        free(plain);
        return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "Path too long: %s", path);
    }
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        free(plain);
        return vc_fail(error, errno == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot create %s: %s", tmp,
                       strerror(errno));
    }
    size_t written = 0;
    int write_errno = 0;
    while (written < plain_len) {
        ssize_t w = write(fd, plain + written, plain_len - written);
        if (w <= 0) { write_errno = errno; break; }
        written += (size_t)w;
    }
    free(plain);
    if (written != plain_len || fsync(fd)) {
        if (!write_errno) write_errno = errno;
        close(fd);
        unlink(tmp);
        return vc_fail(error, write_errno == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot write %s: %s", tmp,
                       strerror(write_errno));
    }
    close(fd);
    if (rename(tmp, path)) {
        int e = errno;
        unlink(tmp);
        return vc_fail(error, VITA_ERR_IO, "Cannot replace %s: %s", path, strerror(e));
    }
    return VITA_OK;
}
