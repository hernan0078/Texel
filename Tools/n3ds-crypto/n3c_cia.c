// SPDX-License-Identifier: GPL-3.0-or-later
// .cia: title key from the ticket, AES-CBC per content, then each content's
// NCCH; output a decrypted .cia or the game's program as a .cxi.
//
// Layout and steps follow GodMode9 (arm9/source/game/cia.c, tmd.c, ticket.h,
// utils/gameutil.c CryptCiaFile / CryptNcchNcsdBossFirmFile, GPL-2.0) and
// 3dbrew's CIA, Ticket, Title metadata and Certificates pages: sections
// aligned to 64 bytes; contents in TMD order, those missing from the CIA's
// content index skipped; content IV = the content index (big-endian) followed
// by zeros; a decrypted content has bit 0 of its TMD type cleared and its hash
// replaced by the hash of the decrypted bytes, and the content-info hashes are
// recomputed.
#include "n3c_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CIA_HEADER_SIZE 0x2020
#define CHUNK (2u << 20)
#define TMD_INFO 0xC4
#define TMD_CHUNKS (TMD_INFO + 64 * 0x24)
#define TMD_CHUNK_SIZE 0x30

// Bytes before a signed structure's body: signature type, signature, padding (3dbrew "Certificates").
static size_t signature_skip(uint32_t type)
{
    switch (type) {
    case 0x010000: case 0x010003: return 4 + 0x200 + 0x3C;
    case 0x010001: case 0x010004: return 4 + 0x100 + 0x3C;
    case 0x010002: case 0x010005: return 4 + 0x3C + 0x40;
    default: return 0;
    }
}

typedef struct cia {
    const char *path;
    int fd;
    uint64_t file_size;
    uint8_t header[CIA_HEADER_SIZE];
    uint64_t ticket_offset, tmd_offset, content_offset, content_end;
    uint8_t *ticket;
    size_t ticket_size;
    uint8_t *tmd;
    size_t tmd_size;
    size_t tmd_body;   // signature skip
    unsigned content_count;
    uint64_t title_id;
} cia;

static void cia_close(cia *c)
{
    if (c->fd >= 0) close(c->fd);
    free(c->ticket);
    free(c->tmd);
    memset(c, 0, sizeof *c);
    c->fd = -1;
}

static uint8_t *chunk_record(const cia *c, unsigned i) { return c->tmd + c->tmd_body + TMD_CHUNKS + (size_t)i * TMD_CHUNK_SIZE; }

static bool content_present(const cia *c, uint16_t index)
{
    return c->header[0x20 + index / 8] & (1u << (7 - index % 8));
}

static n3ds_status cia_open(const char *path, cia *c, n3ds_error *error)
{
    memset(c, 0, sizeof *c);
    c->path = path;
    c->fd = open(path, O_RDONLY);
    if (c->fd < 0) return n3c_fail(error, N3DS_ERR_IO, "Can't open %s: %s.", path, strerror(errno));
    struct stat st;
    if (fstat(c->fd, &st) != 0) return n3c_fail(error, N3DS_ERR_IO, "Can't read %s: %s.", path, strerror(errno));
    c->file_size = (uint64_t)st.st_size;
    if (c->file_size < CIA_HEADER_SIZE)
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "%s isn't a 3DS game file Texel knows.", path);
    n3ds_status s = n3c_pread(c->fd, 0, c->header, CIA_HEADER_SIZE, path, error);
    if (s) return s;
    if (n3c_le32(c->header) != CIA_HEADER_SIZE)
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "%s isn't a 3DS game file Texel knows.", path);
    uint32_t cert = n3c_le32(c->header + 0x08), ticket = n3c_le32(c->header + 0x0C), tmd = n3c_le32(c->header + 0x10);
    uint64_t content = n3c_le64(c->header + 0x18);
    c->ticket_offset = n3c_align(n3c_align(CIA_HEADER_SIZE, 64) + cert, 64);
    c->tmd_offset = n3c_align(c->ticket_offset + ticket, 64);
    c->content_offset = n3c_align(c->tmd_offset + tmd, 64);
    c->content_end = c->content_offset + content;
    if (ticket < 0x200 || ticket > 0x10000 || tmd < 0xB04 || tmd > 0x40000 || c->content_end > c->file_size || c->content_end < c->content_offset)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "%s is truncated or damaged (its sections don't fit the file).", path);
    c->ticket_size = ticket;
    c->tmd_size = tmd;
    c->ticket = malloc(ticket);
    c->tmd = malloc(tmd);
    if (!c->ticket || !c->tmd) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory.");
    if ((s = n3c_pread(c->fd, c->ticket_offset, c->ticket, ticket, path, error))) return s;
    if ((s = n3c_pread(c->fd, c->tmd_offset, c->tmd, tmd, path, error))) return s;
    c->tmd_body = signature_skip(n3c_be32(c->tmd));
    size_t ticket_body = signature_skip(n3c_be32(c->ticket));
    if (!c->tmd_body || !ticket_body || ticket_body + 0xB2 > ticket || c->tmd_body + TMD_CHUNKS > tmd)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The ticket or TMD of %s is damaged.", path);
    c->content_count = n3c_be16(c->tmd + c->tmd_body + 0x9E);
    if (c->tmd_body + TMD_CHUNKS + (size_t)c->content_count * TMD_CHUNK_SIZE > tmd || !c->content_count)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The TMD of %s is damaged.", path);
    c->title_id = n3c_be64(c->tmd + c->tmd_body + 0x4C);
    // The contents must add up to the content section.
    uint64_t sum = 0;
    for (unsigned i = 0; i < c->content_count; ++i)
        if (content_present(c, n3c_be16(chunk_record(c, i) + 4))) sum += n3c_be64(chunk_record(c, i) + 8);
    if (sum > content)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "%s is truncated or damaged (its contents don't fit).", path);
    return N3DS_OK;
}

static n3ds_status cia_title_key(const cia *c, const n3ds_keys *keys, uint8_t key[16], n3ds_error *error)
{
    size_t body = signature_skip(n3c_be32(c->ticket));
    return n3c_title_key(keys, c->ticket[body + 0xB1], c->ticket + body + 0x7F, c->ticket + body + 0x9C, key, error);
}

// Reads a content with its AES-CBC layer removed, at any offset.
typedef struct content_reader {
    const cia *c;
    uint64_t offset; // content start in the CIA
    uint64_t size;
    bool encrypted;
    uint8_t key[16];
    uint8_t iv[16];
} content_reader;

static n3ds_status read_content(void *context, uint64_t offset, uint8_t *buffer, size_t length, n3ds_error *error)
{
    content_reader *r = context;
    if (offset + length > r->size) return n3c_fail(error, N3DS_ERR_CORRUPT, "A content of %s ends early.", r->c->path);
    if (!r->encrypted) return n3c_pread(r->c->fd, r->offset + offset, buffer, length, r->c->path, error);
    uint64_t a = offset & ~15ull, e = n3c_align(offset + length, 16);
    size_t n = (size_t)(e - a);
    uint8_t *tmp = malloc(n + 16);
    if (!tmp) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory.");
    uint8_t iv[16];
    n3ds_status s;
    if (a == 0) {
        memcpy(iv, r->iv, 16);
        s = n3c_pread(r->c->fd, r->offset, tmp, n, r->c->path, error);
    } else {
        s = n3c_pread(r->c->fd, r->offset + a - 16, tmp, n + 16, r->c->path, error);
        if (!s) { memcpy(iv, tmp, 16); memmove(tmp, tmp + 16, n); }
    }
    if (!s && n3c_aes_cbc(false, r->key, iv, tmp, tmp, n)) s = n3c_fail(error, N3DS_ERR_IO, "AES failed.");
    if (!s) memcpy(buffer, tmp + (offset - a), length);
    free(tmp);
    return s;
}

typedef struct out_reader { int fd; uint64_t base; const char *path; } out_reader;

static n3ds_status read_out(void *context, uint64_t offset, uint8_t *buffer, size_t length, n3ds_error *error)
{
    out_reader *r = context;
    return n3c_pread(r->fd, r->base + offset, buffer, length, r->path, error);
}

static n3ds_status copy_range(int from, int to, uint64_t offset, uint64_t length, const char *from_path,
                              const char *to_path, uint8_t *buffer, n3ds_error *error)
{
    for (uint64_t done = 0; done < length;) {
        size_t n = length - done < CHUNK ? (size_t)(length - done) : CHUNK;
        n3ds_status s = n3c_pread(from, offset + done, buffer, n, from_path, error);
        if (!s) s = n3c_pwrite(to, offset + done, buffer, n, to_path, error);
        if (s) return s;
        done += n;
    }
    return N3DS_OK;
}

n3ds_status n3ds_decrypt_cia(const char *cia_path, const char *out_path, n3ds_cia_output output,
                             const n3ds_keys *keys, const char *seeddb_path,
                             n3ds_progress_fn progress, void *context, n3ds_error *error)
{
    if (!cia_path || !out_path || !keys) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No .cia, output or keys.");
    cia c;
    n3c_seeddb seeds = {0};
    uint8_t *buffer = NULL;
    char *tmp_path = NULL;
    int out = -1;
    uint8_t title_key[16] = {0};
    bool have_title_key = false;
    n3ds_status s = cia_open(cia_path, &c, error);
    if (s) goto done;
    uint32_t tid_high = (uint32_t)(c.title_id >> 32);
    if ((tid_high >> 16) != 0x0004) {
        s = n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "Title %016llX isn't a 3DS title (DSiWare isn't supported).",
                     (unsigned long long)c.title_id);
        goto done;
    }
    if (output == N3DS_CIA_OUTPUT_CXI && tid_high == 0x0004000E) {
        s = n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "This .cia is an update (title %016llX), not a game.", (unsigned long long)c.title_id);
        goto done;
    }
    if (output == N3DS_CIA_OUTPUT_CXI && tid_high == 0x0004008C) {
        s = n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "This .cia is downloadable content (title %016llX), not a game.", (unsigned long long)c.title_id);
        goto done;
    }
    if ((s = n3c_seeddb_load(seeddb_path, &seeds, error))) goto done;

    // Which contents to process and where they are.
    uint64_t offsets[1024];
    unsigned count = c.content_count > 1024 ? 1024 : c.content_count;
    uint64_t next = c.content_offset, total = 0;
    int program = -1;
    for (unsigned i = 0; i < count; ++i) {
        uint8_t *rec = chunk_record(&c, i);
        uint16_t index = n3c_be16(rec + 4);
        offsets[i] = UINT64_MAX;
        if (!content_present(&c, index)) continue;
        offsets[i] = next;
        next += n3c_be64(rec + 8);
        if (program < 0 && index == 0) program = (int)i;
        if ((n3c_be16(rec + 6) & 1) && !have_title_key) {
            if ((s = cia_title_key(&c, keys, title_key, error))) goto done;
            have_title_key = true;
        }
    }
    if (output == N3DS_CIA_OUTPUT_CXI) {
        if (program < 0) { s = n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "This .cia has no game program (content 0)."); goto done; }
        total = n3c_be64(chunk_record(&c, (unsigned)program) + 8);
    } else {
        total = next - c.content_offset;
    }
    uint64_t out_size = output == N3DS_CIA_OUTPUT_CXI ? total : c.file_size;
    if ((s = n3c_check_space(out_path, out_size, error))) goto done;

    size_t tmp_length = strlen(out_path) + 16;
    tmp_path = malloc(tmp_length);
    buffer = malloc(CHUNK);
    if (!tmp_path || !buffer) { s = n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory."); goto done; }
    snprintf(tmp_path, tmp_length, "%s.texel-tmp", out_path);
    out = open(tmp_path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (out < 0) { s = n3c_fail(error, N3DS_ERR_IO, "Can't create %s: %s.", tmp_path, strerror(errno)); goto done; }

    if (output == N3DS_CIA_OUTPUT_CIA) {
        // Header, certificates, ticket and TMD (rewritten at the end), and whatever follows the contents (meta).
        if ((s = copy_range(c.fd, out, 0, c.content_offset, cia_path, tmp_path, buffer, error))) goto done;
        if ((s = copy_range(c.fd, out, next, c.file_size - next, cia_path, tmp_path, buffer, error))) goto done;
    }

    uint64_t completed = 0;
    for (unsigned i = 0; i < count; ++i) {
        if (offsets[i] == UINT64_MAX) continue;
        if (output == N3DS_CIA_OUTPUT_CXI && (int)i != program) continue;
        uint8_t *rec = chunk_record(&c, i);
        uint16_t index = n3c_be16(rec + 4);
        content_reader r = {.c = &c, .offset = offsets[i], .size = n3c_be64(rec + 8), .encrypted = n3c_be16(rec + 6) & 1};
        memcpy(r.key, title_key, 16);
        n3c_put_be16(r.iv, index);
        if (r.encrypted && r.size % 16) { s = n3c_fail(error, N3DS_ERR_CORRUPT, "Content %u of the .cia has an impossible size.", index); goto done; }
        uint64_t out_base = output == N3DS_CIA_OUTPUT_CXI ? 0 : offsets[i];

        // The content's NCCH, read through the CBC layer.
        n3c_ncch ncch = {0};
        bool is_ncch = false;
        if (r.size >= 0x200) {
            uint8_t head[0x200];
            if ((s = read_content(&r, 0, head, sizeof head, error))) goto done;
            if (memcmp(head + 0x100, "NCCH", 4) == 0) {
                is_ncch = true;
                if ((s = n3c_ncch_parse(head, r.size, &ncch, error))) goto done;
            } else if (r.encrypted) {
                s = n3c_fail(error, N3DS_ERR_CORRUPT,
                             "Content %u doesn't decrypt to a 3DS program: the keys file has a wrong slot0x3DKeyX or common%u, or the .cia is damaged.",
                             index, c.ticket[signature_skip(n3c_be32(c.ticket)) + 0xB1]);
                goto done;
            }
        }
        if (output == N3DS_CIA_OUTPUT_CXI && (!is_ncch || !(ncch.header[0x188 + 5] & 0x02))) {
            n3c_ncch_free(&ncch);
            s = n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "Content 0 of this .cia isn't a program Texel can start.");
            goto done;
        }
        char what[32];
        snprintf(what, sizeof what, "Content %u", index);
        if (is_ncch && ncch.encrypted) {
            if ((s = n3c_ncch_setup_keys(&ncch, keys, &seeds, error)) ||
                (s = n3c_ncch_plan(&ncch, read_content, &r, true, error)) ||
                (s = n3c_ncch_verify(&ncch, read_content, &r, true, what, error))) {
                n3c_ncch_free(&ncch);
                goto done;
            }
        }
        n3c_sha in_sha, out_sha;
        n3c_sha_init(&in_sha);
        n3c_sha_init(&out_sha);
        uint8_t iv[16];
        memcpy(iv, r.iv, 16);
        for (uint64_t pos = 0; pos < r.size && !s;) {
            if (progress && progress(context, completed, total)) {
                s = n3c_fail(error, N3DS_ERR_CANCELLED, "Decryption cancelled.");
                break;
            }
            size_t n = r.size - pos < CHUNK ? (size_t)(r.size - pos) : CHUNK;
            if ((s = n3c_pread(c.fd, r.offset + pos, buffer, n, cia_path, error))) break;
            if (r.encrypted) {
                uint8_t next_iv[16];
                memcpy(next_iv, buffer + n - 16, 16);
                if (n3c_aes_cbc(false, title_key, iv, buffer, buffer, n)) { s = n3c_fail(error, N3DS_ERR_IO, "AES failed."); break; }
                memcpy(iv, next_iv, 16);
            }
            n3c_sha_update(&in_sha, buffer, n);
            if (is_ncch && ncch.encrypted) {
                if (n3c_ncch_apply(&ncch, pos, buffer, n)) { s = n3c_fail(error, N3DS_ERR_IO, "AES failed."); break; }
                if (pos == 0) n3c_ncch_mark_decrypted(buffer);
            }
            n3c_sha_update(&out_sha, buffer, n);
            if ((s = n3c_pwrite(out, out_base + pos, buffer, n, tmp_path, error))) break;
            pos += n;
            completed += n;
        }
        uint8_t in_digest[32], out_digest[32];
        n3c_sha_final(&in_sha, in_digest);
        n3c_sha_final(&out_sha, out_digest);
        if (!s && memcmp(in_digest, rec + 0x10, 32) != 0)
            s = n3c_fail(error, N3DS_ERR_CORRUPT,
                         "%s doesn't match its hash in the TMD: the keys file has a wrong slot0x3DKeyX or common key, or the .cia is damaged.", what);
        if (!s && is_ncch) {
            // Check the program's own hashes again on what was written.
            n3c_ncch written = ncch;
            n3c_ncch_mark_decrypted(written.header);
            written.encrypted = false;
            out_reader w = {out, out_base, tmp_path};
            s = n3c_ncch_verify(&written, read_out, &w, false, what, error);
        }
        n3c_ncch_free(&ncch);
        if (s) goto done;
        rec[6 + 1] &= (uint8_t)~0x01;
        memcpy(rec + 0x10, out_digest, 32);
    }

    if (output == N3DS_CIA_OUTPUT_CIA) {
        // Content-info hashes, then the hash over them (GodMode9 FixTmdHashes).
        uint8_t *body = c.tmd + c.tmd_body;
        for (unsigned i = 0, done_chunks = 0; i < 64 && done_chunks < c.content_count; ++i) {
            uint8_t *info = body + TMD_INFO + 0x24 * i;
            unsigned k = n3c_be16(info + 2);
            if (done_chunks + k > c.content_count) k = c.content_count - done_chunks;
            n3c_sha256(chunk_record(&c, done_chunks), (size_t)k * TMD_CHUNK_SIZE, info + 4);
            done_chunks += k;
            if (!k) break;
        }
        n3c_sha256(body + TMD_INFO, 64 * 0x24, body + 0xA4);
        if ((s = n3c_pwrite(out, c.tmd_offset, c.tmd, c.tmd_size, tmp_path, error))) goto done;
    }
    if (progress) progress(context, total, total);
    if (fsync(out) != 0) { s = n3c_fail(error, N3DS_ERR_IO, "Can't save %s: %s.", tmp_path, strerror(errno)); goto done; }
    close(out);
    out = -1;
    if (rename(tmp_path, out_path) != 0) s = n3c_fail(error, N3DS_ERR_IO, "Can't replace %s: %s.", out_path, strerror(errno));

done:
    if (out >= 0) close(out);
    if (s && tmp_path) unlink(tmp_path);
    memset(title_key, 0, sizeof title_key);
    free(tmp_path);
    free(buffer);
    n3c_seeddb_free(&seeds);
    cia_close(&c);
    if (s == N3DS_OK && error) { error->code = N3DS_OK; error->message[0] = 0; }
    return s;
}

n3ds_status n3c_inspect_cia(const char *path, n3ds_file_info *info, n3ds_error *error)
{
    cia c;
    n3ds_status s = cia_open(path, &c, error);
    if (s) { cia_close(&c); return s; }
    info->format = N3DS_FORMAT_CIA;
    info->title_id = c.title_id;
    uint64_t next = c.content_offset;
    for (unsigned i = 0; i < c.content_count && i < 1024; ++i) {
        uint8_t *rec = chunk_record(&c, i);
        if (!content_present(&c, n3c_be16(rec + 4))) continue;
        if (n3c_be16(rec + 6) & 1) {
            info->encrypted = 1;
        } else {
            uint8_t head[0x200];
            if (n3c_be64(rec + 8) >= sizeof head && n3c_pread(c.fd, next, head, sizeof head, path, NULL) == N3DS_OK &&
                memcmp(head + 0x100, "NCCH", 4) == 0 && !(head[0x188 + 7] & 0x04)) {
                info->encrypted = 1;
                if (head[0x188 + 7] & 0x20) info->uses_seed = 1;
            }
        }
        next += n3c_be64(rec + 8);
    }
    cia_close(&c);
    return N3DS_OK;
}
