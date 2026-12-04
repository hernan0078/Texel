// Texel: .nsz/.xcz/.ncz (Switch games compressed with the nsz tool) back to .nsp/.xci/.nca. See nsz_convert.h.
//
// The .ncz layout follows the nsz project's documentation and code (github.com/nicoboss/nsz: docs/formats.md,
// nsz/Header.py, nsz/BlockDecompressorReader.py, nsz/IndependentNczDecompressorConcise.py, nsz/BlockCompressor.py):
//
//   0x0000  the original NCA's first 0x4000 bytes, still encrypted
//   0x4000  "NCZSECTN", u64 section count, then per section (0x40 bytes):
//           u64 offset, u64 size, u64 crypto type, u64 padding, key[16], counter[16]
//   then    either one zstd stream to the end of the file, or "NCZBLOCK": u8 version, u8 type, u8 unused,
//           u8 block size exponent, u32 block count, u64 decompressed size, u32 compressed size per block, then the
//           blocks. A block whose compressed size equals its decompressed size is stored as is.
//
// The decompressed bytes are the NCA's contents from 0x4000 on, decrypted: the gap before the first section when it
// starts after 0x4000 (stored plain), then each section from max(offset, 0x4000) to its end. Crypto types 3 (CTR)
// and 4 (BKTR) are encrypted again with AES-128-CTR, counter = the section counter's first 8 bytes followed by the
// NCA offset / 16 as a big-endian 64-bit number; types 0 and 1 are stored plain.
//
// SPDX-License-Identifier: GPL-3.0-or-later
#include "nsz_convert.h"

#include "zstd/zstd.h"

#include <CommonCrypto/CommonCrypto.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define NCA_HEADER_SIZE 0x4000u
#define IO_SIZE (4u << 20)
#define ZSTD_IN_SIZE (1u << 20)
#define KEYSTREAM_SIZE 0x10000u
#define MAX_ENTRIES 0x10000u
#define MAX_STRING_TABLE (16u << 20)
#define MAX_SECTIONS 0x10000u
#define MIN_BLOCK_EXPONENT 14
#define MAX_BLOCK_EXPONENT 28
#define HFS0_ALIGN 0x200u
#define PFS0_ALIGN 0x20u

#define TRY(expr) do { int try_result_ = (expr); if (try_result_) return try_result_; } while (0)

typedef struct {
    int in, out;
    /// Dry run: walk the headers and compute the output layout without reading data or writing anything.
    int dry;
    uint64_t in_size;
    uint64_t done, total;
    nsz_progress_fn progress;
    void *context;
    char *error;
    size_t error_size;
    int code;
    uint8_t *buf;        // IO_SIZE
    uint8_t *zstd_in;    // ZSTD_IN_SIZE
    uint8_t *keystream;  // 2 * KEYSTREAM_SIZE: counters, then their encryption
} conv;

static int fail(conv *c, int code, const char *format, ...) {
    if (c->code == NSZ_OK) {
        c->code = code;
        if (c->error && c->error_size) {
            va_list args;
            va_start(args, format);
            vsnprintf(c->error, c->error_size, format, args);
            va_end(args);
        }
    }
    return c->code;
}

static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t rd64(const uint8_t *p) { return (uint64_t)rd32(p) | (uint64_t)rd32(p + 4) << 32; }
static void wr32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static void wr64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static uint64_t align_up(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }
static uint64_t min64(uint64_t a, uint64_t b) { return a < b ? a : b; }

static int ends_with_ncz(const char *name) {
    size_t n = strlen(name);
    return n >= 4 && strcasecmp(name + n - 4, ".ncz") == 0;
}

// MARK: File access

static int read_at(conv *c, uint64_t offset, void *destination, size_t length) {
    if (offset > c->in_size || length > c->in_size - offset)
        return fail(c, NSZ_ERROR_FORMAT, "the file ends early (0x%zx bytes wanted at 0x%llx, file is 0x%llx)",
                    length, (unsigned long long)offset, (unsigned long long)c->in_size);
    uint8_t *p = destination;
    while (length) {
        ssize_t n = pread(c->in, p, length, (off_t)offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            return fail(c, NSZ_ERROR_IO, "reading failed: %s", strerror(errno));
        }
        if (n == 0) return fail(c, NSZ_ERROR_FORMAT, "the file ends early");
        p += n; offset += (uint64_t)n; length -= (size_t)n;
    }
    return 0;
}

static int read_output(conv *c, uint64_t offset, void *destination, size_t length) {
    uint8_t *p = destination;
    while (length) {
        ssize_t n = pread(c->out, p, length, (off_t)offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            return fail(c, NSZ_ERROR_IO, "reading the output back failed: %s", strerror(errno));
        }
        if (n == 0) return fail(c, NSZ_ERROR_IO, "the output is shorter than written");
        p += n; offset += (uint64_t)n; length -= (size_t)n;
    }
    return 0;
}

/// `data` counts toward progress (headers don't).
static int write_at(conv *c, uint64_t offset, const void *source, size_t length, int data) {
    if (c->dry) return 0;
    const uint8_t *p = source;
    size_t left = length;
    while (left) {
        ssize_t n = pwrite(c->out, p, left, (off_t)offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOSPC || errno == EDQUOT) return fail(c, NSZ_ERROR_NO_SPACE, "the disk is full");
            return fail(c, NSZ_ERROR_IO, "writing failed: %s", strerror(errno));
        }
        p += n; offset += (uint64_t)n; left -= (size_t)n;
    }
    if (data) {
        c->done += length;
        if (c->progress && c->progress(c->context, c->done, c->total)) return fail(c, NSZ_ERROR_CANCELLED, "cancelled");
    }
    return 0;
}

static int copy_range(conv *c, uint64_t in_offset, uint64_t length, uint64_t out_offset) {
    if (in_offset > c->in_size || length > c->in_size - in_offset)
        return fail(c, NSZ_ERROR_FORMAT, "a file inside the package runs past its end");
    if (c->dry) return 0;
    while (length) {
        size_t n = (size_t)min64(length, IO_SIZE);
        TRY(read_at(c, in_offset, c->buf, n));
        TRY(write_at(c, out_offset, c->buf, n, 1));
        in_offset += n; out_offset += n; length -= n;
    }
    return 0;
}

/// SHA-256 of `length` bytes already written at `offset`.
static int hash_output(conv *c, uint64_t offset, uint64_t length, uint8_t hash[32]) {
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    while (length) {
        size_t n = (size_t)min64(length, IO_SIZE);
        TRY(read_output(c, offset, c->buf, n));
        CC_SHA256_Update(&sha, c->buf, (CC_LONG)n);
        offset += n; length -= n;
    }
    CC_SHA256_Final(hash, &sha);
    return 0;
}

// MARK: NCZ

typedef struct {
    uint64_t offset, size, type;
    uint8_t key[16], counter[16];
} ncz_section;

typedef struct {
    ncz_section *sections;
    uint64_t count;
    uint64_t end;        // absolute end of the .ncz in the input
    uint64_t data;       // absolute offset of the zstd stream or the blocks
    uint64_t nca_size;
    int blocks;
    uint32_t block_exponent, block_count;
    uint64_t block_total;
    uint32_t *block_sizes;
} ncz_info;

static void ncz_free(ncz_info *z) {
    free(z->sections);
    free(z->block_sizes);
    memset(z, 0, sizeof *z);
}

static int ncz_parse(conv *c, uint64_t offset, uint64_t size, ncz_info *z) {
    memset(z, 0, sizeof *z);
    if (offset > c->in_size || size > c->in_size - offset) return fail(c, NSZ_ERROR_FORMAT, "an .ncz runs past the end of the file");
    if (size < NCA_HEADER_SIZE + 16) return fail(c, NSZ_ERROR_FORMAT, "an .ncz is too small");
    z->end = offset + size;
    uint8_t head[16];
    TRY(read_at(c, offset + NCA_HEADER_SIZE, head, 16));
    if (memcmp(head, "NCZSECTN", 8) != 0) return fail(c, NSZ_ERROR_FORMAT, "an .ncz has no NCZSECTN header");
    z->count = rd64(head + 8);
    if (z->count == 0 || z->count > MAX_SECTIONS || z->count * 0x40 > size - NCA_HEADER_SIZE - 16)
        return fail(c, NSZ_ERROR_FORMAT, "an .ncz has an invalid section count (%llu)", (unsigned long long)z->count);
    size_t table = (size_t)z->count * 0x40;
    uint8_t *raw = malloc(table);
    z->sections = calloc((size_t)z->count, sizeof(ncz_section));
    if (!raw || !z->sections) { free(raw); return fail(c, NSZ_ERROR_IO, "out of memory"); }
    if (read_at(c, offset + NCA_HEADER_SIZE + 16, raw, table)) { free(raw); return c->code; }
    uint64_t previous_end = 0;
    for (uint64_t i = 0; i < z->count; i++) {
        const uint8_t *e = raw + i * 0x40;
        ncz_section *s = &z->sections[i];
        s->offset = rd64(e);
        s->size = rd64(e + 8);
        s->type = rd64(e + 16);
        memcpy(s->key, e + 32, 16);
        memcpy(s->counter, e + 48, 16);
        if (s->type != 0 && s->type != 1 && s->type != 3 && s->type != 4) {
            free(raw);
            return fail(c, NSZ_ERROR_UNSUPPORTED, "an .ncz section uses encryption type %llu", (unsigned long long)s->type);
        }
        if (s->offset + s->size < s->offset || s->offset < previous_end) {
            free(raw);
            return fail(c, NSZ_ERROR_FORMAT, "an .ncz has overlapping or unordered sections");
        }
        previous_end = s->offset + s->size;
    }
    free(raw);
    z->nca_size = previous_end > NCA_HEADER_SIZE ? previous_end : NCA_HEADER_SIZE;
    z->data = offset + NCA_HEADER_SIZE + 16 + table;

    uint8_t block[0x18];
    if (z->end - z->data >= sizeof block) {
        TRY(read_at(c, z->data, block, sizeof block));
        if (memcmp(block, "NCZBLOCK", 8) == 0) {
            z->blocks = 1;
            z->block_exponent = block[11];
            z->block_count = rd32(block + 12);
            z->block_total = rd64(block + 16);
            if (z->block_exponent < MIN_BLOCK_EXPONENT || z->block_exponent > MAX_BLOCK_EXPONENT)
                return fail(c, z->block_exponent > 32 ? NSZ_ERROR_FORMAT : NSZ_ERROR_UNSUPPORTED,
                            "an .ncz uses 2^%u-byte blocks", z->block_exponent);
            uint64_t block_size = 1ull << z->block_exponent;
            uint64_t room = z->end - z->data - sizeof block;
            if ((uint64_t)z->block_count * 4 > room) return fail(c, NSZ_ERROR_FORMAT, "an .ncz has an invalid block count");
            if (z->block_count) {
                z->block_sizes = malloc((size_t)z->block_count * 4);
                if (!z->block_sizes) return fail(c, NSZ_ERROR_IO, "out of memory");
                uint8_t *sizes = malloc((size_t)z->block_count * 4);
                if (!sizes) return fail(c, NSZ_ERROR_IO, "out of memory");
                if (read_at(c, z->data + sizeof block, sizes, (size_t)z->block_count * 4)) { free(sizes); return c->code; }
                uint64_t sum = 0;
                for (uint32_t i = 0; i < z->block_count; i++) {
                    z->block_sizes[i] = rd32(sizes + 4 * i);
                    if (z->block_sizes[i] > block_size) { free(sizes); return fail(c, NSZ_ERROR_FORMAT, "an .ncz block is too large"); }
                    sum += z->block_sizes[i];
                }
                free(sizes);
                z->data += sizeof block + (uint64_t)z->block_count * 4;
                if (sum > z->end - z->data) return fail(c, NSZ_ERROR_FORMAT, "an .ncz is cut short (its blocks run past its end)");
            } else {
                z->data += sizeof block;
            }
        }
    }
    return 0;
}

/// The decompressed bytes of one .ncz, read in order.
typedef struct {
    conv *c;
    const ncz_info *z;
    uint64_t next_in;
    ZSTD_DStream *stream;
    ZSTD_inBuffer in;
    ZSTD_DCtx *dctx;
    uint8_t *block, *compressed;
    size_t block_length, block_position;
    uint32_t next_block;
} plain_source;

static int source_open(plain_source *s, conv *c, const ncz_info *z) {
    memset(s, 0, sizeof *s);
    s->c = c;
    s->z = z;
    s->next_in = z->data;
    if (z->blocks) {
        size_t block_size = (size_t)1 << z->block_exponent;
        s->dctx = ZSTD_createDCtx();
        s->block = malloc(block_size);
        s->compressed = malloc(block_size);
        if (!s->dctx || !s->block || !s->compressed) return fail(c, NSZ_ERROR_IO, "out of memory for 0x%zx-byte blocks", block_size);
    } else {
        s->stream = ZSTD_createDStream();
        if (!s->stream) return fail(c, NSZ_ERROR_IO, "out of memory");
        // nsz's long-distance mode can use windows beyond zstd's default limit of 2^27 bytes.
        ZSTD_DCtx_setParameter(s->stream, ZSTD_d_windowLogMax, sizeof(size_t) == 8 ? 31 : 30);
    }
    return 0;
}

static void source_close(plain_source *s) {
    ZSTD_freeDStream(s->stream);
    ZSTD_freeDCtx(s->dctx);
    free(s->block);
    free(s->compressed);
}

static int source_load_block(plain_source *s) {
    conv *c = s->c;
    const ncz_info *z = s->z;
    if (s->next_block >= z->block_count) return fail(c, NSZ_ERROR_FORMAT, "an .ncz's compressed data ends early");
    uint32_t index = s->next_block++;
    size_t block_size = (size_t)1 << z->block_exponent;
    // As in nsz's BlockDecompressorReader: the last block holds the remainder, or a whole block.
    size_t expected = block_size;
    if (index == z->block_count - 1 && z->block_total % block_size) expected = (size_t)(z->block_total % block_size);
    uint32_t stored = z->block_sizes[index];
    if (stored < expected) {
        TRY(read_at(c, s->next_in, s->compressed, stored));
        size_t n = ZSTD_decompressDCtx(s->dctx, s->block, block_size, s->compressed, stored);
        if (ZSTD_isError(n)) return fail(c, NSZ_ERROR_FORMAT, "an .ncz block is damaged (%s)", ZSTD_getErrorName(n));
        if (n == 0) return fail(c, NSZ_ERROR_FORMAT, "an .ncz block is empty");
        s->block_length = n;
    } else if (stored == expected) {
        TRY(read_at(c, s->next_in, s->block, stored));
        s->block_length = stored;
    } else {
        return fail(c, NSZ_ERROR_FORMAT, "an .ncz block is larger than its contents");
    }
    s->next_in += stored;
    s->block_position = 0;
    return 0;
}

static int source_read(plain_source *s, uint8_t *destination, size_t length) {
    conv *c = s->c;
    if (s->z->blocks) {
        while (length) {
            if (s->block_position == s->block_length) TRY(source_load_block(s));
            size_t n = s->block_length - s->block_position;
            if (n > length) n = length;
            memcpy(destination, s->block + s->block_position, n);
            s->block_position += n; destination += n; length -= n;
        }
        return 0;
    }
    ZSTD_outBuffer out = { destination, length, 0 };
    while (out.pos < out.size) {
        if (s->in.pos == s->in.size) {
            if (s->next_in >= s->z->end) return fail(c, NSZ_ERROR_FORMAT, "an .ncz's compressed data ends early");
            size_t n = (size_t)min64(ZSTD_IN_SIZE, s->z->end - s->next_in);
            TRY(read_at(c, s->next_in, c->zstd_in, n));
            s->next_in += n;
            s->in = (ZSTD_inBuffer){ c->zstd_in, n, 0 };
        }
        size_t in_before = s->in.pos, out_before = out.pos;
        size_t result = ZSTD_decompressStream(s->stream, &out, &s->in);
        if (ZSTD_isError(result)) return fail(c, NSZ_ERROR_FORMAT, "an .ncz's compressed data is damaged (%s)", ZSTD_getErrorName(result));
        if (s->in.pos == in_before && out.pos == out_before && s->in.pos < s->in.size)
            return fail(c, NSZ_ERROR_FORMAT, "an .ncz's compressed data is damaged");
    }
    return 0;
}

/// XORs `data`, which sits at NCA offset `position`, with the section's AES-CTR keystream.
static int ctr_apply(conv *c, CCCryptorRef ecb, const uint8_t counter[16], uint64_t position, uint8_t *data, size_t length) {
    uint8_t *counters = c->keystream, *stream = c->keystream + KEYSTREAM_SIZE;
    uint64_t block = position >> 4;
    size_t skip = (size_t)(position & 15), done = 0;
    while (done < length) {
        size_t blocks = (skip + (length - done) + 15) / 16;
        if (blocks > KEYSTREAM_SIZE / 16) blocks = KEYSTREAM_SIZE / 16;
        for (size_t k = 0; k < blocks; k++) {
            uint8_t *p = counters + 16 * k;
            memcpy(p, counter, 8);
            uint64_t value = block + k;
            for (int b = 0; b < 8; b++) p[15 - b] = (uint8_t)(value >> (8 * b));
        }
        size_t moved = 0;
        if (CCCryptorUpdate(ecb, counters, blocks * 16, stream, blocks * 16, &moved) != kCCSuccess || moved != blocks * 16)
            return fail(c, NSZ_ERROR_IO, "AES failed");
        size_t n = blocks * 16 - skip;
        if (n > length - done) n = length - done;
        for (size_t i = 0; i < n; i++) data[done + i] ^= stream[skip + i];
        done += n; block += blocks; skip = 0;
    }
    return 0;
}

/// Writes NCA bytes [*position, end) from the decompressed data, encrypting them for `section` (NULL: plain).
static int ncz_emit(conv *c, plain_source *source, const ncz_section *section, uint64_t out_offset,
                    uint64_t *position, uint64_t end, CC_SHA256_CTX *sha) {
    CCCryptorRef ecb = NULL;
    if (section && (section->type == 3 || section->type == 4)) {
        if (CCCryptorCreate(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, section->key, 16, NULL, &ecb) != kCCSuccess)
            return fail(c, NSZ_ERROR_IO, "AES setup failed");
    }
    int result = 0;
    while (*position < end) {
        size_t n = (size_t)min64(end - *position, IO_SIZE);
        if ((result = source_read(source, c->buf, n))) break;
        if (ecb && (result = ctr_apply(c, ecb, section->counter, *position, c->buf, n))) break;
        if ((result = write_at(c, out_offset + *position, c->buf, n, 1))) break;
        CC_SHA256_Update(sha, c->buf, (CC_LONG)n);
        *position += n;
    }
    if (ecb) CCCryptorRelease(ecb);
    return result;
}

/// Writes the .nca for the .ncz at [in_offset, in_offset + in_size) to `out_offset`. `hash` gets its SHA-256.
static int ncz_write(conv *c, uint64_t in_offset, uint64_t in_size, uint64_t out_offset, uint64_t *out_size, uint8_t hash[32]) {
    ncz_info z;
    int result = ncz_parse(c, in_offset, in_size, &z);
    if (result || c->dry) {
        *out_size = z.nca_size;
        ncz_free(&z);
        return result;
    }
    *out_size = z.nca_size;
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    plain_source source;
    if ((result = source_open(&source, c, &z))) goto done;
    if ((result = read_at(c, in_offset, c->buf, NCA_HEADER_SIZE))) goto done;
    if ((result = write_at(c, out_offset, c->buf, NCA_HEADER_SIZE, 1))) goto done;
    CC_SHA256_Update(&sha, c->buf, NCA_HEADER_SIZE);

    uint64_t position = NCA_HEADER_SIZE;
    // The bytes between the header and a first section that starts later are stored plain.
    if (z.sections[0].offset > position &&
        (result = ncz_emit(c, &source, NULL, out_offset, &position, z.sections[0].offset, &sha))) goto done;
    for (uint64_t i = 0; i < z.count; i++) {
        const ncz_section *s = &z.sections[i];
        uint64_t end = s->offset + s->size;
        if (end <= position) continue;  // inside the header, which was written as is
        if (s->offset > position) {
            // A gap between sections isn't in the compressed data; keep the sections at their offsets.
            memset(c->buf, 0, (size_t)min64(s->offset - position, IO_SIZE));
            while (position < s->offset) {
                size_t n = (size_t)min64(s->offset - position, IO_SIZE);
                if ((result = write_at(c, out_offset + position, c->buf, n, 1))) goto done;
                CC_SHA256_Update(&sha, c->buf, (CC_LONG)n);
                position += n;
            }
        }
        if ((result = ncz_emit(c, &source, s, out_offset, &position, end, &sha))) goto done;
    }
    CC_SHA256_Final(hash, &sha);
done:
    if (z.sections) source_close(&source);
    ncz_free(&z);
    return result;
}

static int hex_digit(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

/// The content ID in an .ncz name ("<32 hex digits>.ncz"): the first half of the NCA's SHA-256. 0 for other names.
static int content_id(const char *name, uint8_t id[16]) {
    if (strlen(name) != 36 || !ends_with_ncz(name)) return 0;
    for (size_t i = 0; i < 16; i++) {
        int high = hex_digit(name[2 * i]), low = hex_digit(name[2 * i + 1]);
        if (high < 0 || low < 0) return 0;
        id[i] = (uint8_t)(high << 4 | low);
    }
    return 1;
}

/// Decompresses an .ncz entry and checks it against the content ID in its name.
static int ncz_entry(conv *c, const char *name, uint64_t in_offset, uint64_t in_size, uint64_t out_offset, uint64_t *out_size) {
    uint8_t hash[32], id[16];
    TRY(ncz_write(c, in_offset, in_size, out_offset, out_size, hash));
    if (!c->dry && content_id(name, id) && memcmp(id, hash, 16) != 0)
        return fail(c, NSZ_ERROR_VERIFY, "%s doesn't match its content ID after decompressing", name);
    return 0;
}

// MARK: Containers

typedef struct {
    char *name;           // output name
    const char *in_name;  // name in the input
    uint64_t in_offset, in_size;
    uint64_t out_offset, out_size;
    uint32_t hashed;
    uint8_t hash[32];
} entry;

/// The entries of a PFS0 (entry_size 0x18) or HFS0 (0x40) at `offset`, with absolute input offsets.
static int read_partition(conv *c, uint64_t offset, uint64_t limit, size_t entry_size, const char *magic,
                          entry **entries_out, uint32_t *count_out, uint8_t **table_out, uint64_t *header_size_out) {
    uint8_t head[16];
    if (limit < 16) return fail(c, NSZ_ERROR_FORMAT, "a %s header is cut short", magic);
    TRY(read_at(c, offset, head, 16));
    if (memcmp(head, magic, 4) != 0) return fail(c, NSZ_ERROR_FORMAT, "expected a %s header", magic);
    uint32_t count = rd32(head + 4), strings = rd32(head + 8);
    if (count > MAX_ENTRIES || strings > MAX_STRING_TABLE) return fail(c, NSZ_ERROR_FORMAT, "a %s header is invalid", magic);
    uint64_t table_size = (uint64_t)count * entry_size + strings;
    if (16 + table_size > limit) return fail(c, NSZ_ERROR_FORMAT, "a %s header is cut short", magic);
    uint8_t *table = malloc((size_t)table_size + 1);
    entry *entries = calloc(count ? count : 1, sizeof(entry));
    if (!table || !entries) { free(table); free(entries); return fail(c, NSZ_ERROR_IO, "out of memory"); }
    if (read_at(c, offset + 16, table, (size_t)table_size)) { free(table); free(entries); return c->code; }
    table[table_size] = 0;
    const char *names = (const char *)table + (size_t)count * entry_size;
    uint64_t base = offset + 16 + table_size;
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *e = table + (size_t)i * entry_size;
        uint32_t name_offset = rd32(e + 16);
        entries[i].in_offset = base + rd64(e);
        entries[i].in_size = rd64(e + 8);
        if (entry_size == 0x40) entries[i].hashed = rd32(e + 20);
        if (name_offset >= strings || rd64(e) > limit || entries[i].in_size > limit ||
            entries[i].in_offset + entries[i].in_size > offset + limit) {
            free(table); free(entries);
            return fail(c, NSZ_ERROR_FORMAT, "a file inside the package runs past its end");
        }
        entries[i].in_name = names + name_offset;  // NUL-terminated within the table (table[table_size] = 0)
        size_t length = strlen(entries[i].in_name);
        entries[i].name = malloc(length + 1);
        if (!entries[i].name) { free(table); for (uint32_t j = 0; j < i; j++) free(entries[j].name); free(entries); return fail(c, NSZ_ERROR_IO, "out of memory"); }
        memcpy(entries[i].name, entries[i].in_name, length + 1);
        if (ends_with_ncz(entries[i].name)) memcpy(entries[i].name + length - 4, ".nca", 4);
    }
    *entries_out = entries; *count_out = count; *table_out = table; *header_size_out = 16 + table_size;
    return 0;
}

static void free_entries(entry *entries, uint32_t count, uint8_t *table) {
    if (entries) for (uint32_t i = 0; i < count; i++) free(entries[i].name);
    free(entries);
    free(table);
}

/// The new header for `entries`. `align` pads the string table so the header is a multiple of it.
static uint8_t *build_header(conv *c, entry *entries, uint32_t count, size_t entry_size, const char *magic, uint64_t align, uint64_t *size_out) {
    uint64_t strings = 0;
    for (uint32_t i = 0; i < count; i++) strings += strlen(entries[i].name) + 1;
    uint64_t size = align_up(16 + (uint64_t)count * entry_size + strings, align);
    strings = size - 16 - (uint64_t)count * entry_size;
    uint8_t *header = calloc(1, (size_t)size);
    if (!header) { fail(c, NSZ_ERROR_IO, "out of memory"); return NULL; }
    memcpy(header, magic, 4);
    wr32(header + 4, count);
    wr32(header + 8, (uint32_t)strings);
    uint8_t *names = header + 16 + (size_t)count * entry_size;
    uint32_t name_offset = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t *e = header + 16 + (size_t)i * entry_size;
        wr64(e, entries[i].out_offset);
        wr64(e + 8, entries[i].out_size);
        wr32(e + 16, name_offset);
        if (entry_size == 0x40) {
            wr32(e + 20, entries[i].hashed);
            memcpy(e + 32, entries[i].hash, 32);
        }
        size_t length = strlen(entries[i].name) + 1;
        memcpy(names + name_offset, entries[i].name, length);
        name_offset += (uint32_t)length;
    }
    *size_out = size;
    return header;
}

/// Header size of the output partition, from the names alone.
static uint64_t header_size_for(entry *entries, uint32_t count, size_t entry_size, uint64_t align) {
    uint64_t strings = 0;
    for (uint32_t i = 0; i < count; i++) strings += strlen(entries[i].name) + 1;
    return align_up(16 + (uint64_t)count * entry_size + strings, align);
}

static int pfs0_convert(conv *c, uint64_t *total) {
    entry *entries = NULL;
    uint32_t count = 0;
    uint8_t *table = NULL;
    uint64_t in_header;
    TRY(read_partition(c, 0, c->in_size, 0x18, "PFS0", &entries, &count, &table, &in_header));
    uint64_t header_size = header_size_for(entries, count, 0x18, PFS0_ALIGN);
    uint64_t relative = 0;
    int result = 0;
    for (uint32_t i = 0; i < count && !result; i++) {
        entry *e = &entries[i];
        e->out_offset = relative;
        uint64_t at = header_size + relative;
        if (ends_with_ncz(e->in_name)) {
            result = ncz_entry(c, e->in_name, e->in_offset, e->in_size, at, &e->out_size);
        } else {
            e->out_size = e->in_size;
            result = copy_range(c, e->in_offset, e->in_size, at);
        }
        relative += e->out_size;
    }
    if (!result && !c->dry) {
        uint64_t size;
        uint8_t *header = build_header(c, entries, count, 0x18, "PFS0", PFS0_ALIGN, &size);
        result = header ? write_at(c, 0, header, (size_t)size, 0) : c->code;
        free(header);
    }
    *total = header_size + relative;
    free_entries(entries, count, table);
    return result;
}

/// Converts the HFS0 at [in_offset, in_offset + limit) to `out_offset`. In the XCI's root (depth 0) each entry is a
/// partition, itself an HFS0. Hashes cover each entry's first `hashed` bytes, as gamecards have them.
static int hfs0_convert(conv *c, uint64_t in_offset, uint64_t limit, uint64_t out_offset, int depth,
                        uint64_t *out_size, uint64_t *out_header_size, uint64_t *secure_offset) {
    entry *entries = NULL;
    uint32_t count = 0;
    uint8_t *table = NULL;
    uint64_t in_header;
    TRY(read_partition(c, in_offset, limit, 0x40, "HFS0", &entries, &count, &table, &in_header));
    uint64_t header_size = header_size_for(entries, count, 0x40, HFS0_ALIGN);
    uint64_t relative = 0;
    int result = 0;
    for (uint32_t i = 0; i < count && !result; i++) {
        entry *e = &entries[i];
        relative = align_up(relative, HFS0_ALIGN);
        e->out_offset = relative;
        uint64_t at = out_offset + header_size + relative;
        uint8_t magic[4] = { 0 };
        if (depth == 0 && e->in_size >= 16 && (result = read_at(c, e->in_offset, magic, 4))) break;
        if (depth == 0 && memcmp(magic, "HFS0", 4) == 0) {
            uint64_t child_header;
            result = hfs0_convert(c, e->in_offset, e->in_size, at, depth + 1, &e->out_size, &child_header, NULL);
            e->hashed = (uint32_t)child_header;
            if (secure_offset && strcmp(e->name, "secure") == 0) *secure_offset = at;
        } else {
            if (ends_with_ncz(e->in_name)) {
                result = ncz_entry(c, e->in_name, e->in_offset, e->in_size, at, &e->out_size);
            } else {
                e->out_size = e->in_size;
                result = copy_range(c, e->in_offset, e->in_size, at);
            }
            e->hashed = (uint32_t)min64(e->hashed ? e->hashed : 0x200, e->out_size);
        }
        if (!result && !c->dry) result = hash_output(c, at, e->hashed, e->hash);
        relative += e->out_size;
    }
    if (!result && !c->dry) {
        uint64_t size;
        uint8_t *header = build_header(c, entries, count, 0x40, "HFS0", HFS0_ALIGN, &size);
        result = header ? write_at(c, out_offset, header, (size_t)size, 0) : c->code;
        free(header);
    }
    *out_size = header_size + relative;
    *out_header_size = header_size;
    free_entries(entries, count, table);
    return result;
}

/// Where the XCI header ("HEAD" at +0x100) is: at 0, or at 0x1000 after a key area in full dumps. -1 if not an XCI.
static int64_t xci_header_offset(conv *c) {
    uint8_t magic[4];
    for (uint64_t at = 0; at <= 0x1000; at += 0x1000) {
        if (c->in_size >= at + 0x200 && pread(c->in, magic, 4, (off_t)(at + 0x100)) == 4 && memcmp(magic, "HEAD", 4) == 0)
            return (int64_t)at;
    }
    return -1;
}

static int xci_convert(conv *c, uint64_t header_offset, uint64_t *total) {
    uint8_t header[0x200];
    TRY(read_at(c, header_offset, header, sizeof header));
    uint64_t root = header_offset + rd64(header + 0x130);
    if (root < header_offset + sizeof header || root >= c->in_size) return fail(c, NSZ_ERROR_FORMAT, "the XCI header is invalid");
    // Everything before the root partition (key area, header, certificate) is kept as is.
    TRY(copy_range(c, 0, root, 0));
    uint64_t root_size, root_header, secure = 0;
    TRY(hfs0_convert(c, root, c->in_size - root, root, 0, &root_size, &root_header, &secure));
    *total = root + root_size;
    if (c->dry) return 0;
    // Point the header at the new root partition. Its signature no longer matches, as with nsz's own output;
    // emulators don't check it.
    TRY(read_at(c, header_offset, header, sizeof header));
    uint8_t hash[32];
    TRY(hash_output(c, root, root_header, hash));
    wr64(header + 0x138, root_header);
    memcpy(header + 0x140, hash, 32);
    uint64_t pages = (*total - header_offset + 0x1FF) / 0x200;
    if (pages > 0 && pages - 1 <= UINT32_MAX) wr32(header + 0x118, (uint32_t)(pages - 1));
    if (secure && (secure - header_offset) % 0x200 == 0 && (secure - header_offset) / 0x200 <= UINT32_MAX)
        wr32(header + 0x104, (uint32_t)((secure - header_offset) / 0x200));
    return write_at(c, header_offset, header, sizeof header, 0);
}

// MARK: Entry points

enum { KIND_PFS0, KIND_XCI, KIND_NCZ };

static int conv_open(conv *c, const char *input, char *error, size_t error_size) {
    memset(c, 0, sizeof *c);
    c->in = c->out = -1;
    c->error = error;
    c->error_size = error_size;
    if (error && error_size) error[0] = 0;
    c->in = open(input, O_RDONLY);
    if (c->in < 0) return fail(c, NSZ_ERROR_IO, "can't open the file: %s", strerror(errno));
    struct stat info;
    if (fstat(c->in, &info) != 0) return fail(c, NSZ_ERROR_IO, "can't read the file: %s", strerror(errno));
    c->in_size = (uint64_t)info.st_size;
    c->buf = malloc(IO_SIZE);
    c->zstd_in = malloc(ZSTD_IN_SIZE);
    c->keystream = malloc(2 * KEYSTREAM_SIZE);
    if (!c->buf || !c->zstd_in || !c->keystream) return fail(c, NSZ_ERROR_IO, "out of memory");
    return 0;
}

static void conv_close(conv *c) {
    if (c->in >= 0) close(c->in);
    if (c->out >= 0) close(c->out);
    free(c->buf);
    free(c->zstd_in);
    free(c->keystream);
}

static int run(conv *c, int kind, uint64_t header_offset, uint64_t *total) {
    switch (kind) {
    case KIND_PFS0: return pfs0_convert(c, total);
    case KIND_XCI: return xci_convert(c, header_offset, total);
    default: {
        uint8_t hash[32];
        return ncz_write(c, 0, c->in_size, 0, total, hash);
    }
    }
}

static int detect(conv *c, int *kind, uint64_t *header_offset) {
    uint8_t magic[4] = { 0 };
    if (c->in_size >= 16) TRY(read_at(c, 0, magic, 4));
    if (memcmp(magic, "PFS0", 4) == 0) { *kind = KIND_PFS0; return 0; }
    int64_t at = xci_header_offset(c);
    if (at >= 0) { *kind = KIND_XCI; *header_offset = (uint64_t)at; return 0; }
    return fail(c, NSZ_ERROR_FORMAT, "not an .nsz (PFS0) or .xcz (XCI) file");
}

int64_t nsz_converted_size(const char *input, char *error, size_t error_size) {
    conv c;
    int kind = 0;
    uint64_t header_offset = 0, total = 0;
    if (!conv_open(&c, input, error, error_size) && !detect(&c, &kind, &header_offset)) {
        c.dry = 1;
        run(&c, kind, header_offset, &total);
    }
    int code = c.code;
    conv_close(&c);
    return code ? code : (int64_t)total;
}

static int convert(const char *input, const char *output, int forced_kind, nsz_progress_fn progress, void *context,
                   char *error, size_t error_size) {
    conv c;
    int kind = forced_kind;
    uint64_t header_offset = 0, total = 0;
    if (conv_open(&c, input, error, error_size)) goto done;
    if (kind < 0 && detect(&c, &kind, &header_offset)) goto done;
    c.dry = 1;
    if (run(&c, kind, header_offset, &total)) goto done;
    c.dry = 0;
    c.total = total;
    c.progress = progress;
    c.context = context;
    c.out = open(output, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (c.out < 0) {
        fail(&c, errno == ENOSPC ? NSZ_ERROR_NO_SPACE : NSZ_ERROR_IO, "can't create the output: %s", strerror(errno));
        goto done;
    }
    uint64_t written = 0;
    if (run(&c, kind, header_offset, &written)) goto done;
    if (written != total) { fail(&c, NSZ_ERROR_FORMAT, "the output size changed while converting"); goto done; }
    if (ftruncate(c.out, (off_t)total) != 0) fail(&c, NSZ_ERROR_IO, "can't size the output: %s", strerror(errno));
done:;
    int code = c.code;
    int created = c.out >= 0;
    conv_close(&c);
    if (code && created) unlink(output);
    return code;
}

int nsz_convert(const char *input, const char *output, nsz_progress_fn progress, void *context, char *error, size_t error_size) {
    return convert(input, output, -1, progress, context, error, error_size);
}

int nsz_convert_ncz(const char *input, const char *output, char *error, size_t error_size) {
    return convert(input, output, KIND_NCZ, NULL, NULL, error, error_size);
}
