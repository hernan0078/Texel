// SPDX-License-Identifier: GPL-3.0-or-later
// PFS game data (sce_pfs/files.db + unicv.db): key derivation, sector crypto
// and metadata parsing.
//
// Independent implementation of the PFS layout and key derivation as described
// on the Vita developer wiki (wiki.henkaku.xyz "PFS", vitadevwiki "Files.db")
// and as behaved by psvpfsparser (motoharu-gosuto, maintained by the Vita3K
// team), which Vita3K uses for installs. psvpfsparser carries no license, so no
// code was copied from it; only the file formats and algorithms were used.
// The key constants psvpfsparser embeds are names in the player's keys file.
//
// Summary of the game-data scheme (image_spec 1 = game, 4 = DLC):
//   K       = AES-128-ECB-decrypt(pfs_keygen_key, klicensee)     ("keygen" step)
//   salts   = le32(icv_salt)  or  le32(files_salt) || le32(icv_salt) when files_salt != 0
//   secret  = CBC-with-tail-encrypt(K, iv = pfs_secret_iv, HMAC-SHA1(pfs_hmac_key1, salts))  (20 bytes)
//   mask    = HMAC-SHA1(pfs_hmac_key0, dbseed)[0:16] (table version > 1)
//             HMAC-SHA1(pfs_hmac_key0, salts)[0:16]  (version 1)
//   sector s (byte offset o = s * sector_size):
//     signature = HMAC-SHA1(HMAC-SHA1(secret, le32(s)), ciphertext)
//     plaintext = CBC-with-tail-decrypt(K, iv = (le64(o) || 0^8) XOR mask, ciphertext)
//   "CBC with tail": AES-CBC over the whole 16-byte blocks, then the last
//   len % 16 bytes are XORed with AES-ECB-encrypt(K, last ciphertext block,
//   or the IV when there is no whole block).
#include "vc_internal.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

vita_status vc_pfs_init(vc_pfs_ctx *ctx, const vita_keys *keys, const uint8_t klicensee[16], uint32_t files_salt,
                        vita_error *error)
{
    memset(ctx, 0, sizeof(*ctx));
    const uint8_t *keygen = vc_key(keys, "pfs_keygen_key", 16, error);
    const uint8_t *h0 = vc_key(keys, "pfs_hmac_key0", 20, error);
    const uint8_t *h1 = vc_key(keys, "pfs_hmac_key1", 20, error);
    const uint8_t *iv = vc_key(keys, "pfs_secret_iv", 16, error);
    if (!keygen || !h0 || !h1 || !iv) return VITA_ERR_MISSING_KEY;
    if (vc_aes_ecb(false, keygen, 16, klicensee, ctx->aes_key, 16))
        return vc_fail(error, VITA_ERR_CORRUPT, "AES failed while deriving the PFS key.");
    memcpy(ctx->klicensee, klicensee, 16);
    memcpy(ctx->hmac_key0, h0, 20);
    memcpy(ctx->hmac_key1, h1, 20);
    memcpy(ctx->secret_iv, iv, 16);
    ctx->files_salt = files_salt;
    return VITA_OK;
}

static size_t salt_bytes(const vc_pfs_ctx *ctx, uint32_t icv_salt, uint8_t out[8])
{
    if (!ctx->files_salt) {
        vc_put32(out, icv_salt);
        return 4;
    }
    vc_put32(out, ctx->files_salt);
    vc_put32(out + 4, icv_salt);
    return 8;
}

// AES-CBC over whole blocks, then XOR the remainder with E(K, last ciphertext block or IV).
static int cbc_with_tail(bool encrypt, const uint8_t key[16], const uint8_t iv[16], uint8_t *data, size_t len)
{
    size_t whole = len & ~(size_t)15, tail = len & 15;
    uint8_t chain[16];
    memcpy(chain, iv, 16);
    if (whole) {
        uint8_t last_cipher[16];
        if (!encrypt) memcpy(last_cipher, data + whole - 16, 16);
        if (vc_aes_cbc(encrypt, key, 16, iv, data, data, whole)) return -1;
        memcpy(chain, encrypt ? data + whole - 16 : last_cipher, 16);
    }
    if (tail) {
        uint8_t stream[16];
        if (vc_aes_ecb(true, key, 16, chain, stream, 16)) return -1;
        for (size_t i = 0; i < tail; ++i) data[whole + i] ^= stream[i];
    }
    return 0;
}

void vc_pfs_secret(const vc_pfs_ctx *ctx, uint32_t icv_salt, uint8_t secret[20])
{
    uint8_t salts[8];
    size_t n = salt_bytes(ctx, icv_salt, salts);
    vc_hmac_sha1(ctx->hmac_key1, 20, salts, n, secret);
    cbc_with_tail(true, ctx->aes_key, ctx->secret_iv, secret, 20);
}

void vc_pfs_tweak_mask(const vc_pfs_ctx *ctx, uint32_t icv_salt, const uint8_t *dbseed, uint8_t mask[16])
{
    uint8_t digest[20];
    if (dbseed) {
        vc_hmac_sha1(ctx->hmac_key0, 20, dbseed, 20, digest);
    } else {
        uint8_t salts[8];
        size_t n = salt_bytes(ctx, icv_salt, salts);
        vc_hmac_sha1(ctx->hmac_key0, 20, salts, n, digest);
    }
    memcpy(mask, digest, 16);
}

void vc_pfs_sector_signature(const uint8_t secret[20], uint32_t sector, const uint8_t *data, size_t len, uint8_t out[20])
{
    uint8_t index[4], key[20];
    vc_put32(index, sector);
    vc_hmac_sha1(secret, 20, index, 4, key);
    vc_hmac_sha1(key, 20, data, len, out);
}

int vc_pfs_sector_crypt(bool encrypt, const uint8_t aes_key[16], const uint8_t mask[16], uint64_t byte_offset,
                        uint8_t *data, size_t len)
{
    uint8_t iv[16] = {0};
    vc_put64(iv, byte_offset);
    for (int i = 0; i < 16; ++i) iv[i] ^= mask[i];
    return cbc_with_tail(encrypt, aes_key, iv, data, len);
}

// ------------------------------------------------------------------ files.db

enum {
    FILES_HEADER_SIZE = 0x400,
    FILES_PAGE_SIZE = 0x400,
    FILES_PER_BLOCK = 9,
    FILE_NAME_SIZE = 68,
};

vita_status vc_files_db_check_header(const vc_pfs_ctx *ctx, const uint8_t *db, size_t length, vita_error *error)
{
    if (length < FILES_HEADER_SIZE || memcmp(db, "SCENGPFS", 8))
        return vc_fail(error, VITA_ERR_CORRUPT, "sce_pfs/files.db is not a PFS file table.");
    uint8_t header[0x160], secret[20], icv[20];
    memcpy(header, db, sizeof(header));
    memset(header + 0x4C, 0, 0x14);  // header ICV
    memset(header + 0x60, 0, 0x100); // first RSA signature
    vc_pfs_secret(ctx, 0, secret);
    vc_hmac_sha1(secret, 20, header, sizeof(header), icv);
    if (memcmp(icv, db + 0x4C, 20))
        return vc_fail(error, VITA_ERR_WRONG_LICENSE,
                       "The license does not unlock this game's data (files.db check failed). Check that the license "
                       "and the keys file belong to this game.");
    return VITA_OK;
}

typedef struct raw_entry {
    uint32_t index, parent;
    char name[FILE_NAME_SIZE + 1];
    uint16_t type;
    uint32_t size;
} raw_entry;

static vita_status read_whole(const char *path, size_t limit, uint8_t **out, size_t *length, vita_error *error)
{
    *out = NULL;
    *length = 0;
    FILE *f = fopen(path, "rb");
    if (!f) return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", path, strerror(errno));
    if (fseeko(f, 0, SEEK_END)) {
        fclose(f);
        return vc_fail(error, VITA_ERR_IO, "Cannot read %s.", path);
    }
    off_t size = ftello(f);
    rewind(f);
    if (size < 0 || (uint64_t)size > limit) {
        fclose(f);
        return vc_fail(error, VITA_ERR_CORRUPT, "%s has an unexpected size.", path);
    }
    uint8_t *data = malloc(size ? (size_t)size : 1);
    if (!data) {
        fclose(f);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading %s.", path);
    }
    size_t got = fread(data, 1, (size_t)size, f);
    fclose(f);
    if (got != (size_t)size) {
        free(data);
        return vc_fail(error, VITA_ERR_IO, "Cannot read %s.", path);
    }
    *out = data;
    *length = got;
    return VITA_OK;
}

static bool is_dir_type(uint16_t type) { return type == 0x8000 || type == 0x8006 || type == 0x9004; }

static bool is_known_type(uint16_t type)
{
    switch (type) {
    case 0x0000: case 0x0001: case 0x8000: case 0x8006: case 0x4006: case 0x0006: case 0x4007: case 0x0007: case 0x9004:
        return true;
    }
    return false;
}

static const raw_entry *find_dir(const raw_entry *list, size_t n, uint32_t index)
{
    for (size_t i = 0; i < n; ++i)
        if (list[i].index == index && is_dir_type(list[i].type)) return &list[i];
    return NULL;
}

// Builds "a/b/name" by following parent directory indexes up to the root (0).
static char *build_path(const raw_entry *list, size_t n, const raw_entry *leaf)
{
    const raw_entry *chain[64];
    size_t depth = 0;
    uint32_t parent = leaf->parent;
    while (parent != 0) {
        const raw_entry *dir = find_dir(list, n, parent);
        if (!dir || depth == 64) return NULL;
        chain[depth++] = dir;
        parent = dir->parent;
    }
    size_t total = strlen(leaf->name) + 1;
    for (size_t i = 0; i < depth; ++i) total += strlen(chain[i]->name) + 1;
    char *path = malloc(total);
    if (!path) return NULL;
    path[0] = 0;
    for (size_t i = depth; i-- > 0;) {
        strcat(path, chain[i]->name);
        strcat(path, "/");
    }
    strcat(path, leaf->name);
    return path;
}

static bool safe_name(const char *name)
{
    return *name && strcmp(name, ".") && strcmp(name, "..") && !strchr(name, '/') && !strchr(name, '\\');
}

static vita_status parse_files_db(const uint8_t *db, size_t length, vc_pfs_image *image, vita_error *error)
{
    uint32_t version = vc_le32(db + 8), page_size = vc_le32(db + 0x10);
    image->image_spec = vc_le16(db + 0x0C);
    image->files_salt = vc_le32(db + 0x1C);
    if (version < 3 || version > 5) return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "files.db version %u is not supported.", version);
    if (image->image_spec != 1 && image->image_spec != 4)
        return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT,
                       "This PFS image (type %u) is save data or an add-on root (icv.db); only game data and DLC can be "
                       "decrypted.",
                       image->image_spec);
    if (vc_le16(db + 0x0E) != 0) return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "files.db uses an unknown key ID.");
    if (page_size != FILES_PAGE_SIZE || (length - FILES_HEADER_SIZE) % FILES_PAGE_SIZE)
        return vc_fail(error, VITA_ERR_CORRUPT, "files.db has an unexpected page size.");
    size_t pages = (length - FILES_HEADER_SIZE) / FILES_PAGE_SIZE;
    raw_entry *raw = calloc(pages * FILES_PER_BLOCK + 1, sizeof(*raw));
    if (!raw) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading files.db.");
    size_t n = 0;
    for (size_t p = 0; p < pages; ++p) {
        const uint8_t *page = db + FILES_HEADER_SIZE + p * FILES_PAGE_SIZE;
        uint32_t count = vc_le32(page + 8);
        if (count > FILES_PER_BLOCK) continue; // unknown block layout: no file headers
        for (uint32_t i = 0; i < count; ++i) {
            const uint8_t *fh = page + 16 + 72 * i;
            const uint8_t *info = page + 16 + 72 * FILES_PER_BLOCK + 16 * i;
            raw_entry *e = &raw[n];
            e->parent = vc_le32(fh);
            memcpy(e->name, fh + 4, FILE_NAME_SIZE);
            e->name[FILE_NAME_SIZE] = 0;
            e->index = vc_le32(info);
            e->type = vc_le16(info + 4);
            e->size = vc_le32(info + 8);
            if (!is_known_type(e->type)) {
                free(raw);
                return vc_fail(error, VITA_ERR_CORRUPT, "files.db lists an unknown file type 0x%x.", e->type);
            }
            if (e->type == 0 && e->size == 0) continue; // deleted entry
            if (!safe_name(e->name)) {
                free(raw);
                return vc_fail(error, VITA_ERR_CORRUPT, "files.db has an invalid file name.");
            }
            ++n;
        }
    }
    image->entries = calloc(n ? n : 1, sizeof(*image->entries));
    if (!image->entries) {
        free(raw);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading files.db.");
    }
    for (size_t i = 0; i < n; ++i) {
        char *path = build_path(raw, n, &raw[i]);
        if (!path) {
            free(raw);
            return vc_fail(error, VITA_ERR_CORRUPT, "files.db has a broken directory tree.");
        }
        vc_pfs_entry *e = &image->entries[image->entry_count++];
        e->path = path;
        e->type = raw[i].type;
        e->size = raw[i].size;
    }
    free(raw);
    return VITA_OK;
}

// ------------------------------------------------------------------ unicv.db

enum { UNICV_PAGE = 0x400, SIG_SIZE = 20, SIGS_PER_PAGE = (UNICV_PAGE - 16) / SIG_SIZE };

static bool all_zero(const uint8_t *p, size_t n)
{
    for (size_t i = 0; i < n; ++i)
        if (p[i]) return false;
    return true;
}

static vita_status parse_unicv(const uint8_t *db, size_t length, vc_pfs_image *image, vita_error *error)
{
    if (length < UNICV_PAGE || memcmp(db, "SCEIRODB", 8) || vc_le32(db + 12) != UNICV_PAGE ||
        vc_le64(db + 24) != length - UNICV_PAGE || (length % UNICV_PAGE))
        return vc_fail(error, VITA_ERR_CORRUPT, "sce_pfs/unicv.db is not a valid integrity table.");
    size_t pages = length / UNICV_PAGE - 1;
    image->tables = calloc(pages ? pages : 1, sizeof(*image->tables));
    if (!image->tables) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading unicv.db.");
    for (size_t p = 0; p < pages;) {
        const uint8_t *page = db + UNICV_PAGE * (p + 1);
        if (all_zero(page, UNICV_PAGE)) { ++p; continue; }
        if (!memcmp(page, "SCEINULL", 8)) { ++p; continue; }
        if (memcmp(page, "SCEIFTBL", 8))
            return vc_fail(error, VITA_ERR_CORRUPT, "unicv.db page %zu is not a file table.", p);
        uint32_t version = vc_le32(page + 8), page_size = vc_le32(page + 12), max_sigs = vc_le32(page + 16);
        uint32_t sectors = vc_le32(page + 20), sector_size = vc_le32(page + 24);
        if ((version != 1 && version != 2) || page_size != UNICV_PAGE || max_sigs != SIGS_PER_PAGE || !sector_size ||
            (sector_size % 16) || sector_size > (1u << 20))
            return vc_fail(error, VITA_ERR_CORRUPT, "unicv.db has an unsupported file table at page %zu.", p);
        vc_pfs_table *t = &image->tables[image->table_count++];
        t->salt = (uint32_t)(p + 1); // page number of the first signature page
        t->version = version;
        t->sectors = sectors;
        t->sector_size = sector_size;
        memcpy(t->dbseed, page + 52, 20);
        ++p;
        size_t sig_pages = (sectors + SIGS_PER_PAGE - 1) / SIGS_PER_PAGE;
        if (sig_pages > pages - p) return vc_fail(error, VITA_ERR_CORRUPT, "unicv.db is truncated.");
        t->signatures = malloc(sectors ? (size_t)sectors * SIG_SIZE : 1);
        if (!t->signatures) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading unicv.db.");
        for (size_t s = 0; s < sig_pages; ++s, ++p) {
            const uint8_t *sp = db + UNICV_PAGE * (p + 1);
            uint32_t expected = s + 1 < sig_pages ? SIGS_PER_PAGE : sectors - (uint32_t)s * SIGS_PER_PAGE;
            if (vc_le32(sp) != 16 + SIGS_PER_PAGE * SIG_SIZE || vc_le32(sp + 4) != SIG_SIZE || vc_le32(sp + 8) != expected)
                return vc_fail(error, VITA_ERR_CORRUPT, "unicv.db has a malformed signature page.");
            memcpy(t->signatures + (size_t)s * SIGS_PER_PAGE * SIG_SIZE, sp + 16, (size_t)expected * SIG_SIZE);
        }
    }
    return VITA_OK;
}

vita_status vc_pfs_load(const char *game_dir, const vita_keys *keys, const uint8_t klicensee[16], vc_pfs_image *image,
                        vc_pfs_ctx *ctx, vita_error *error)
{
    memset(image, 0, sizeof(*image));
    char path[4096];
    snprintf(path, sizeof(path), "%s/sce_pfs/files.db", game_dir);
    uint8_t *files = NULL, *unicv = NULL;
    size_t files_len = 0, unicv_len = 0;
    vita_status s = read_whole(path, 64u << 20, &files, &files_len, error);
    if (s != VITA_OK) return s;
    if (files_len < FILES_HEADER_SIZE || memcmp(files, "SCENGPFS", 8)) {
        free(files);
        return vc_fail(error, VITA_ERR_CORRUPT, "sce_pfs/files.db is not a PFS file table.");
    }
    s = parse_files_db(files, files_len, image, error);
    if (s == VITA_OK && ctx) {
        s = vc_pfs_init(ctx, keys, klicensee, image->files_salt, error);
        if (s == VITA_OK) s = vc_files_db_check_header(ctx, files, files_len, error);
    }
    free(files);
    if (s == VITA_OK) {
        snprintf(path, sizeof(path), "%s/sce_pfs/unicv.db", game_dir);
        FILE *probe = fopen(path, "rb");
        if (!probe) {
            s = vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT,
                        "sce_pfs/unicv.db is missing. Folders protected with icv.db (save data) are not supported.");
        } else {
            fclose(probe);
            s = read_whole(path, 256u << 20, &unicv, &unicv_len, error);
            if (s == VITA_OK) s = parse_unicv(unicv, unicv_len, image, error);
            free(unicv);
        }
    }
    if (s != VITA_OK) vc_pfs_free(image);
    return s;
}

void vc_pfs_free(vc_pfs_image *image)
{
    if (!image) return;
    for (size_t i = 0; i < image->entry_count; ++i) free(image->entries[i].path);
    free(image->entries);
    for (size_t i = 0; i < image->table_count; ++i) free(image->tables[i].signatures);
    free(image->tables);
    memset(image, 0, sizeof(*image));
}

const vc_pfs_entry *vc_pfs_find(const vc_pfs_image *image, const char *path)
{
    for (size_t i = 0; i < image->entry_count; ++i)
        if (!strcasecmp(image->entries[i].path, path) && !is_dir_type(image->entries[i].type)) return &image->entries[i];
    return NULL;
}
