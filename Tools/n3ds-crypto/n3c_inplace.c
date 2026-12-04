// SPDX-License-Identifier: GPL-3.0-or-later
// In-place decryption of cartridge images (NCSD: .3ds/.cci) and lone NCCHs
// (.cxi/.app), with a journal so an interrupted run resumes without
// decrypting anything twice (AES-CTR is its own inverse: decrypting a range a
// second time would encrypt it again). Also the inverse, for tests.
//
// Journal (".<name>.texel-3ds-decrypt" next to the file): the list of
// encrypted ranges (no key material: keys are derived again from the NCCH
// headers, which keep their original flags until the very end), then two
// alternating progress slots. Before a chunk is written, a slot records where
// it starts and a hash of every 4 KB page of its decrypted bytes, and is
// synced. A resumed run compares each page of that chunk with those hashes
// and decrypts only the pages that are still encrypted, so even a torn write
// after a power cut is repaired.
#include "n3c_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define JOURNAL_MAGIC "T3DSJRN1"
#define PAGE 4096u
#define MAX_CHUNK (2u << 20)
#define MAX_PAGES (MAX_CHUNK / PAGE)
#define SLOT_SIZE 8192u
#define SLOT_HEAD 72u
#define PART_RECORD 40u
#define SEGMENT_RECORD 32u
#define MAX_PARTS 8

typedef struct part {
    uint64_t offset;   // NCCH start in the file
    n3c_ncch ncch;
    bool work;         // encrypted: decrypted by this run
} part;

typedef struct image {
    const char *path;
    int fd;
    uint64_t file_size;
    part parts[MAX_PARTS];
    int part_count;
} image;

typedef struct file_reader {
    int fd;
    uint64_t base;
    const char *path;
} file_reader;

static n3ds_status read_file(void *context, uint64_t offset, uint8_t *buffer, size_t length, n3ds_error *error)
{
    file_reader *r = context;
    return n3c_pread(r->fd, r->base + offset, buffer, length, r->path, error);
}

char *n3c_journal_path(const char *path)
{
    const char *slash = strrchr(path, '/');
    size_t dir = slash ? (size_t)(slash - path) + 1 : 0;
    size_t length = strlen(path) + 32;
    char *out = malloc(length);
    if (!out) return NULL;
    snprintf(out, length, "%.*s.%s.texel-3ds-decrypt", (int)dir, path, path + dir);
    return out;
}

static void free_image(image *img)
{
    for (int i = 0; i < img->part_count; ++i) n3c_ncch_free(&img->parts[i].ncch);
    if (img->fd >= 0) close(img->fd);
    img->fd = -1;
}

// Reads the NCSD or NCCH headers.
static n3ds_status open_image(const char *path, bool writable, image *img, n3ds_error *error)
{
    memset(img, 0, sizeof *img);
    img->path = path;
    img->fd = open(path, writable ? O_RDWR : O_RDONLY);
    if (img->fd < 0) return n3c_fail(error, N3DS_ERR_IO, "Can't open %s: %s.", path, strerror(errno));
    struct stat st;
    if (fstat(img->fd, &st) != 0) return n3c_fail(error, N3DS_ERR_IO, "Can't read %s: %s.", path, strerror(errno));
    img->file_size = (uint64_t)st.st_size;
    uint8_t head[0x200];
    if (img->file_size < sizeof head)
        return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "%s is too small to be a 3DS game.", path);
    n3ds_status s = n3c_pread(img->fd, 0, head, sizeof head, path, error);
    if (s) return s;
    if (memcmp(head + 0x100, "NCSD", 4) == 0) {
        uint32_t unit = 0x200u << (head[0x188 + 6] > 8 ? 0 : head[0x188 + 6]);
        for (int i = 0; i < 8; ++i) {
            uint64_t off = (uint64_t)n3c_le32(head + 0x120 + 8 * i) * unit, size = (uint64_t)n3c_le32(head + 0x124 + 8 * i) * unit;
            if (!size) continue;
            if (off < sizeof head || off > img->file_size || size > img->file_size - off)
                return n3c_fail(error, N3DS_ERR_CORRUPT, "Partition %d of %s lies beyond the end of the file: it is truncated or damaged.", i, path);
            uint8_t nh[0x200];
            if ((s = n3c_pread(img->fd, off, nh, sizeof nh, path, error))) return s;
            part *p = &img->parts[img->part_count];
            p->offset = off;
            if ((s = n3c_ncch_parse(nh, size, &p->ncch, error))) {
                if (s == N3DS_ERR_UNSUPPORTED_FORMAT)
                    return n3c_fail(error, N3DS_ERR_CORRUPT, "Partition %d of %s isn't a 3DS program: wrong file or damaged.", i, path);
                return s;
            }
            p->work = p->ncch.encrypted;
            img->part_count++;
        }
        if (!img->part_count) return n3c_fail(error, N3DS_ERR_CORRUPT, "%s has no partitions.", path);
        return N3DS_OK;
    }
    if (memcmp(head + 0x100, "NCCH", 4) == 0) {
        part *p = &img->parts[0];
        if ((s = n3c_ncch_parse(head, img->file_size, &p->ncch, error))) return s;
        p->work = p->ncch.encrypted;
        img->part_count = 1;
        return N3DS_OK;
    }
    return n3c_fail(error, N3DS_ERR_UNSUPPORTED_FORMAT, "%s isn't a 3DS cartridge image or program (.3ds, .cci, .cxi).", path);
}

static void header_fingerprint(const uint8_t header[0x200], uint8_t out[32])
{
    uint8_t copy[0x200];
    memcpy(copy, header, sizeof copy);
    copy[0x188 + 3] = 0; // the only bytes the last step changes
    copy[0x188 + 7] = 0;
    n3c_sha256(copy, sizeof copy, out);
}

// ------------------------------------------------------------------ journal

typedef struct global_segment {
    int part;
    n3c_segment segment;
} global_segment;

typedef struct journal {
    char *path;
    int fd;
    uint64_t slot_base;
    uint64_t seq;
    uint32_t chunk;
    global_segment *segments;
    size_t segment_count;
} journal;

typedef struct progress_slot {
    uint64_t seq;
    uint32_t phase; // 0 decrypting, 1 finishing (headers)
    uint32_t segment;
    uint64_t segment_offset;
    uint64_t pending; // bytes of the chunk at (segment, segment_offset) that may be half written; 0 if none
    uint32_t pages;
    // The first page of the last chunk known to be written, to notice a file swapped back to its encrypted copy.
    uint32_t check_segment;
    uint32_t check_length; // 0: nothing to check
    uint64_t check_offset;
    uint8_t check_hash[8];
    uint8_t page_hashes[MAX_PAGES][8];
} progress_slot;

static n3ds_status write_slot(journal *j, progress_slot *slot, n3ds_error *error)
{
    uint8_t buffer[SLOT_SIZE] = {0};
    slot->seq = ++j->seq;
    n3c_put_le64(buffer, slot->seq);
    n3c_put_le32(buffer + 8, slot->phase);
    n3c_put_le32(buffer + 12, slot->segment);
    n3c_put_le64(buffer + 16, slot->segment_offset);
    n3c_put_le64(buffer + 24, slot->pending);
    n3c_put_le32(buffer + 32, slot->pages);
    n3c_put_le32(buffer + 40, slot->check_segment);
    n3c_put_le32(buffer + 44, slot->check_length);
    n3c_put_le64(buffer + 48, slot->check_offset);
    memcpy(buffer + 56, slot->check_hash, 8);
    memcpy(buffer + SLOT_HEAD, slot->page_hashes, (size_t)slot->pages * 8);
    n3c_sha256(buffer, SLOT_SIZE - 32, buffer + SLOT_SIZE - 32);
    n3ds_status s = n3c_pwrite(j->fd, j->slot_base + (slot->seq & 1) * SLOT_SIZE, buffer, SLOT_SIZE, j->path, error);
    if (s) return s;
    if (fsync(j->fd) != 0) return n3c_fail(error, N3DS_ERR_IO, "Can't save the decryption journal: %s.", strerror(errno));
    return N3DS_OK;
}

static bool read_slot(const uint8_t buffer[SLOT_SIZE], progress_slot *slot)
{
    uint8_t digest[32];
    n3c_sha256(buffer, SLOT_SIZE - 32, digest);
    if (memcmp(digest, buffer + SLOT_SIZE - 32, 32) != 0) return false;
    slot->seq = n3c_le64(buffer);
    slot->phase = n3c_le32(buffer + 8);
    slot->segment = n3c_le32(buffer + 12);
    slot->segment_offset = n3c_le64(buffer + 16);
    slot->pending = n3c_le64(buffer + 24);
    slot->pages = n3c_le32(buffer + 32);
    slot->check_segment = n3c_le32(buffer + 40);
    slot->check_length = n3c_le32(buffer + 44);
    slot->check_offset = n3c_le64(buffer + 48);
    memcpy(slot->check_hash, buffer + 56, 8);
    if (slot->check_length > PAGE) return false;
    if (slot->pages > MAX_PAGES || slot->phase > 1 || slot->seq == 0) return false;
    memcpy(slot->page_hashes, buffer + SLOT_HEAD, (size_t)slot->pages * 8);
    return true;
}

static void close_journal(journal *j)
{
    if (j->fd >= 0) close(j->fd);
    free(j->path);
    free(j->segments);
    memset(j, 0, sizeof *j);
    j->fd = -1;
}

static n3ds_status collect_segments(image *img, journal *j, n3ds_error *error)
{
    size_t count = 0;
    for (int p = 0; p < img->part_count; ++p)
        if (img->parts[p].work) count += img->parts[p].ncch.segment_count;
    j->segments = calloc(count ? count : 1, sizeof *j->segments);
    if (!j->segments) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory.");
    for (int p = 0; p < img->part_count; ++p) {
        if (!img->parts[p].work) continue;
        for (size_t i = 0; i < img->parts[p].ncch.segment_count; ++i)
            j->segments[j->segment_count++] = (global_segment){p, img->parts[p].ncch.segments[i]};
    }
    return N3DS_OK;
}

static n3ds_status create_journal(image *img, journal *j, n3ds_error *error)
{
    n3ds_status s = collect_segments(img, j, error);
    if (s) return s;
    size_t head = 32 + (size_t)img->part_count * PART_RECORD + j->segment_count * SEGMENT_RECORD + 32;
    uint8_t *buffer = calloc(1, head);
    if (!buffer) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory.");
    memcpy(buffer, JOURNAL_MAGIC, 8);
    n3c_put_le64(buffer + 8, img->file_size);
    n3c_put_le32(buffer + 16, (uint32_t)img->part_count);
    n3c_put_le32(buffer + 20, (uint32_t)j->segment_count);
    n3c_put_le32(buffer + 24, j->chunk);
    uint8_t *p = buffer + 32;
    for (int i = 0; i < img->part_count; ++i, p += PART_RECORD) {
        n3c_put_le64(p, img->parts[i].offset);
        header_fingerprint(img->parts[i].ncch.header, p + 8);
    }
    for (size_t i = 0; i < j->segment_count; ++i, p += SEGMENT_RECORD) {
        const global_segment *g = &j->segments[i];
        n3c_put_le32(p, (uint32_t)g->part);
        p[4] = g->segment.section;
        p[5] = g->segment.key;
        n3c_put_le64(p + 8, g->segment.offset);
        n3c_put_le64(p + 16, g->segment.length);
        n3c_put_le64(p + 24, g->segment.ctr_offset);
    }
    n3c_sha256(buffer, head - 32, p);
    j->slot_base = n3c_align(head, PAGE);
    j->fd = open(j->path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (j->fd < 0) {
        free(buffer);
        return n3c_fail(error, N3DS_ERR_IO, "Can't create the decryption journal %s: %s.", j->path, strerror(errno));
    }
    s = n3c_pwrite(j->fd, 0, buffer, head, j->path, error);
    free(buffer);
    if (s) return s;
    progress_slot first = {0};
    return write_slot(j, &first, error); // also syncs the list above
}

static n3ds_status load_journal(image *img, journal *j, progress_slot *slot, n3ds_error *error)
{
    j->fd = open(j->path, O_RDWR);
    if (j->fd < 0) return n3c_fail(error, N3DS_ERR_IO, "Can't open the decryption journal %s: %s.", j->path, strerror(errno));
    struct stat st;
    if (fstat(j->fd, &st) != 0 || st.st_size < 64)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    uint8_t top[32];
    n3ds_status s = n3c_pread(j->fd, 0, top, sizeof top, j->path, error);
    if (s) return s;
    uint32_t parts = n3c_le32(top + 16), segments = n3c_le32(top + 20);
    if (memcmp(top, JOURNAL_MAGIC, 8) != 0 || parts > MAX_PARTS || segments > 4096)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    if (n3c_le64(top + 8) != img->file_size || (int)parts != img->part_count)
        return n3c_fail(error, N3DS_ERR_CORRUPT,
                        "The game file changed since its decryption started. Delete the game and import it again.");
    size_t head = 32 + (size_t)parts * PART_RECORD + (size_t)segments * SEGMENT_RECORD + 32;
    if ((uint64_t)st.st_size < head) return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    uint8_t *buffer = malloc(head);
    if (!buffer) return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory.");
    if ((s = n3c_pread(j->fd, 0, buffer, head, j->path, error))) { free(buffer); return s; }
    uint8_t digest[32];
    n3c_sha256(buffer, head - 32, digest);
    if (memcmp(digest, buffer + head - 32, 32) != 0) {
        free(buffer);
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    }
    j->chunk = n3c_le32(buffer + 24);
    if (!j->chunk || j->chunk > MAX_CHUNK) { free(buffer); return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal is damaged."); }
    const uint8_t *p = buffer + 32;
    for (uint32_t i = 0; i < parts; ++i, p += PART_RECORD) {
        uint8_t fp[32];
        header_fingerprint(img->parts[i].ncch.header, fp);
        if (n3c_le64(p) != img->parts[i].offset || memcmp(fp, p + 8, 32) != 0) {
            free(buffer);
            return n3c_fail(error, N3DS_ERR_CORRUPT,
                            "The game file changed since its decryption started. Delete the game and import it again.");
        }
        img->parts[i].work = false;
    }
    j->segments = calloc(segments ? segments : 1, sizeof *j->segments);
    if (!j->segments) { free(buffer); return n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory."); }
    for (uint32_t i = 0; i < segments; ++i, p += SEGMENT_RECORD) {
        global_segment *g = &j->segments[i];
        g->part = (int)n3c_le32(p);
        g->segment = (n3c_segment){n3c_le64(p + 8), n3c_le64(p + 16), n3c_le64(p + 24), p[4], p[5]};
        if (g->part < 0 || g->part >= img->part_count || g->segment.section < 1 || g->segment.section > 3 || g->segment.key > 1 ||
            g->segment.offset + g->segment.length > img->parts[g->part].ncch.size) {
            free(buffer);
            return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
        }
        img->parts[g->part].work = true;
    }
    j->segment_count = segments;
    free(buffer);
    j->slot_base = n3c_align(head, PAGE);
    // The newest valid slot.
    progress_slot slots[2];
    bool valid[2];
    for (int i = 0; i < 2; ++i) {
        uint8_t raw[SLOT_SIZE];
        valid[i] = n3c_pread(j->fd, j->slot_base + (uint64_t)i * SLOT_SIZE, raw, SLOT_SIZE, j->path, NULL) == N3DS_OK &&
                   read_slot(raw, &slots[i]) && (slots[i].seq & 1) == (uint64_t)i;
    }
    if (!valid[0] && !valid[1])
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged, so Texel can't tell how far it got. Delete the game and import it again.", j->path);
    int pick = !valid[0] ? 1 : !valid[1] ? 0 : slots[1].seq > slots[0].seq;
    *slot = slots[pick];
    j->seq = slot->seq;
    if (slot->segment > segments || (slot->segment < segments && slot->segment_offset >= j->segments[slot->segment].segment.length && slot->segment_offset))
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    return N3DS_OK;
}

// ------------------------------------------------------------------ decrypting

static void page_hashes(const uint8_t *data, size_t length, progress_slot *slot)
{
    slot->pages = (uint32_t)((length + PAGE - 1) / PAGE);
    for (uint32_t i = 0; i < slot->pages; ++i) {
        uint8_t digest[32];
        size_t n = length - (size_t)i * PAGE < PAGE ? length - (size_t)i * PAGE : PAGE;
        n3c_sha256(data + (size_t)i * PAGE, n, digest);
        memcpy(slot->page_hashes[i], digest, 8);
    }
}

static int crypt_chunk(const image *img, const global_segment *g, uint64_t offset, uint8_t *data, size_t length)
{
    const n3c_ncch *ncch = &img->parts[g->part].ncch;
    return n3c_aes_ctr_xor(ncch->keys[g->segment.key], ncch->ctr[g->segment.section], g->segment.ctr_offset + offset, data, length);
}

// Finishes a chunk the last run may have left half written: pages that already hold the decrypted bytes stay.
static n3ds_status repair_chunk(image *img, journal *j, const progress_slot *slot, uint8_t *buffer, n3ds_error *error)
{
    const global_segment *g = &j->segments[slot->segment];
    uint64_t start = img->parts[g->part].offset + g->segment.offset + slot->segment_offset;
    size_t length = (size_t)slot->pending;
    if (length > j->chunk || slot->segment_offset + length > g->segment.length || slot->pages != (length + PAGE - 1) / PAGE)
        return n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal %s is damaged.", j->path);
    n3ds_status s = n3c_pread(img->fd, start, buffer, length, img->path, error);
    if (s) return s;
    for (uint32_t i = 0; i < slot->pages; ++i) {
        size_t at = (size_t)i * PAGE, n = length - at < PAGE ? length - at : PAGE;
        uint8_t digest[32];
        n3c_sha256(buffer + at, n, digest);
        if (memcmp(digest, slot->page_hashes[i], 8) == 0) continue; // already decrypted
        if (crypt_chunk(img, g, slot->segment_offset + at, buffer + at, n)) return n3c_fail(error, N3DS_ERR_IO, "AES failed.");
        n3c_sha256(buffer + at, n, digest);
        if (memcmp(digest, slot->page_hashes[i], 8) != 0)
            return n3c_fail(error, N3DS_ERR_CORRUPT, "Part of the game changed while it was being decrypted. Delete the game and import it again.");
        if ((s = n3c_pwrite(img->fd, start + at, buffer + at, n, img->path, error))) return s;
    }
    if (fsync(img->fd) != 0) return n3c_fail(error, N3DS_ERR_IO, "Can't save %s: %s.", img->path, strerror(errno));
    return N3DS_OK;
}

static n3ds_status finish(image *img, journal *j, bool crash_before_cleanup, n3ds_error *error)
{
    n3ds_status s = N3DS_OK;
    for (int p = 0; p < img->part_count; ++p) {
        if (!img->parts[p].work) continue;
        uint8_t header[0x200];
        if ((s = n3c_pread(img->fd, img->parts[p].offset, header, sizeof header, img->path, error))) return s;
        n3c_ncch_mark_decrypted(header);
        if ((s = n3c_pwrite(img->fd, img->parts[p].offset, header, sizeof header, img->path, error))) return s;
        memcpy(img->parts[p].ncch.header, header, sizeof header);
        img->parts[p].ncch.encrypted = false;
    }
    if (fsync(img->fd) != 0) return n3c_fail(error, N3DS_ERR_IO, "Can't save %s: %s.", img->path, strerror(errno));
    if (crash_before_cleanup) return n3c_fail(error, N3DS_ERR_CANCELLED, "Simulated crash.");
    // Check the hashes again, now on disk.
    for (int p = 0; p < img->part_count; ++p) {
        if (!img->parts[p].work) continue;
        file_reader r = {img->fd, img->parts[p].offset, img->path};
        char what[32];
        snprintf(what, sizeof what, "Partition %d", p);
        if ((s = n3c_ncch_verify(&img->parts[p].ncch, read_file, &r, false, what, error))) break;
    }
    if (j->fd >= 0) close(j->fd);
    j->fd = -1;
    unlink(j->path);
    return s;
}

n3ds_status n3c_decrypt_in_place(const char *path, const n3ds_keys *keys, const char *seeddb_path,
                                 n3ds_progress_fn progress, void *context, long crash_after, int crash_mode,
                                 size_t chunk_size, n3ds_error *error)
{
    if (!path || !keys) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No game file or keys.");
    if (!chunk_size || chunk_size > MAX_CHUNK) chunk_size = MAX_CHUNK;
    image img;
    journal j = {0};
    j.fd = -1;
    j.chunk = (uint32_t)chunk_size;
    n3c_seeddb seeds = {0};
    uint8_t *buffer = NULL;
    n3ds_status s = open_image(path, true, &img, error);
    if (s) goto done;
    j.path = n3c_journal_path(path);
    if (!j.path) { s = n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory."); goto done; }

    progress_slot slot = {0};
    bool resuming = access(j.path, F_OK) == 0;
    if (resuming) {
        if ((s = load_journal(&img, &j, &slot, error))) goto done;
    } else {
        bool any = false;
        for (int p = 0; p < img.part_count; ++p) any |= img.parts[p].work;
        if (!any) goto done; // already decrypted
    }
    if (!resuming || slot.phase == 0) {
        if ((s = n3c_seeddb_load(seeddb_path, &seeds, error))) goto done;
        for (int p = 0; p < img.part_count; ++p) {
            if (!img.parts[p].work) continue;
            if ((s = n3c_ncch_setup_keys(&img.parts[p].ncch, keys, &seeds, error))) goto done;
        }
    }
    if (!resuming) {
        // Plan and check every partition before writing anything.
        for (int p = 0; p < img.part_count; ++p) {
            if (!img.parts[p].work) continue;
            file_reader r = {img.fd, img.parts[p].offset, path};
            char what[32];
            snprintf(what, sizeof what, "Partition %d", p);
            if ((s = n3c_ncch_plan(&img.parts[p].ncch, read_file, &r, true, error))) goto done;
            if ((s = n3c_ncch_verify(&img.parts[p].ncch, read_file, &r, true, what, error))) goto done;
        }
        if ((s = create_journal(&img, &j, error))) goto done;
    }
    if (slot.phase == 1) {
        s = finish(&img, &j, false, error);
        goto done;
    }

    uint64_t total = 0, completed = 0;
    for (size_t i = 0; i < j.segment_count; ++i) {
        total += j.segments[i].segment.length;
        if (i < slot.segment) completed += j.segments[i].segment.length;
    }
    completed += slot.segment_offset;
    buffer = malloc(j.chunk);
    if (!buffer) { s = n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory."); goto done; }

    size_t seg = slot.segment;
    uint64_t off = slot.segment_offset;
    progress_slot check = {0}; // carried into every slot written from here on
    if (slot.check_length) {
        if (slot.check_segment >= j.segment_count ||
            slot.check_offset + slot.check_length > j.segments[slot.check_segment].segment.length) {
            s = n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal is damaged.");
            goto done;
        }
        const global_segment *g = &j.segments[slot.check_segment];
        uint8_t page[PAGE], digest[32];
        if ((s = n3c_pread(img.fd, img.parts[g->part].offset + g->segment.offset + slot.check_offset, page, slot.check_length, path, error)))
            goto done;
        n3c_sha256(page, slot.check_length, digest);
        if (memcmp(digest, slot.check_hash, 8) != 0) {
            s = n3c_fail(error, N3DS_ERR_CORRUPT,
                         "The game file changed since its decryption started (part Texel already decrypted is encrypted again). Delete the game and import it again.");
            goto done;
        }
        check.check_segment = slot.check_segment;
        check.check_length = slot.check_length;
        check.check_offset = slot.check_offset;
        memcpy(check.check_hash, slot.check_hash, 8);
    }
    if (slot.pending) {
        if (seg >= j.segment_count) { s = n3c_fail(error, N3DS_ERR_CORRUPT, "The decryption journal is damaged."); goto done; }
        if ((s = repair_chunk(&img, &j, &slot, buffer, error))) goto done;
        check.check_segment = slot.segment;
        check.check_offset = slot.segment_offset;
        check.check_length = (uint32_t)(slot.pending < PAGE ? slot.pending : PAGE);
        memcpy(check.check_hash, slot.page_hashes[0], 8);
        off += slot.pending;
        completed += slot.pending;
    }
    long chunks = 0;
    while (seg < j.segment_count) {
        const global_segment *g = &j.segments[seg];
        if (off >= g->segment.length) { ++seg; off = 0; continue; }
        if (progress && progress(context, completed, total)) {
            progress_slot stop = check;
            stop.segment = (uint32_t)seg;
            stop.segment_offset = off;
            if (!(s = write_slot(&j, &stop, error))) s = n3c_fail(error, N3DS_ERR_CANCELLED, "Decryption paused.");
            goto done;
        }
        size_t n = g->segment.length - off < j.chunk ? (size_t)(g->segment.length - off) : j.chunk;
        uint64_t at = img.parts[g->part].offset + g->segment.offset + off;
        if ((s = n3c_pread(img.fd, at, buffer, n, path, error))) goto done;
        if (crypt_chunk(&img, g, off, buffer, n)) { s = n3c_fail(error, N3DS_ERR_IO, "AES failed."); goto done; }
        progress_slot pending = check;
        pending.segment = (uint32_t)seg;
        pending.segment_offset = off;
        pending.pending = n;
        page_hashes(buffer, n, &pending);
        if ((s = write_slot(&j, &pending, error))) goto done;
        bool crash = crash_after >= 0 && chunks == crash_after;
        if (crash && crash_mode == 0) { s = n3c_fail(error, N3DS_ERR_CANCELLED, "Simulated crash."); goto done; }
        size_t write = crash && crash_mode == 2 ? (pending.pages / 2) * PAGE : n;
        if (write > n) write = n;
        if ((s = n3c_pwrite(img.fd, at, buffer, write, path, error))) goto done;
        if (crash) { s = n3c_fail(error, N3DS_ERR_CANCELLED, "Simulated crash."); goto done; }
        if (fsync(img.fd) != 0) { s = n3c_fail(error, N3DS_ERR_IO, "Can't save %s: %s.", path, strerror(errno)); goto done; }
        check.check_segment = (uint32_t)seg;
        check.check_offset = off;
        check.check_length = (uint32_t)(n < PAGE ? n : PAGE);
        memcpy(check.check_hash, pending.page_hashes[0], 8);
        off += n;
        completed += n;
        ++chunks;
    }
    if (progress) progress(context, total, total);
    progress_slot last = {.phase = 1, .segment = (uint32_t)j.segment_count};
    if ((s = write_slot(&j, &last, error))) goto done;
    if (crash_mode == 3) { s = n3c_fail(error, N3DS_ERR_CANCELLED, "Simulated crash."); goto done; }
    s = finish(&img, &j, crash_mode == 4, error);

done:
    free(buffer);
    n3c_seeddb_free(&seeds);
    close_journal(&j);
    free_image(&img);
    if (s == N3DS_OK && error) { error->code = N3DS_OK; error->message[0] = 0; }
    return s;
}

n3ds_status n3ds_decrypt_in_place(const char *path, const n3ds_keys *keys, const char *seeddb_path,
                                  n3ds_progress_fn progress, void *context, n3ds_error *error)
{
    return n3c_decrypt_in_place(path, keys, seeddb_path, progress, context, -1, 0, 0, error);
}

// ------------------------------------------------------------------ encrypting (tests)

n3ds_status n3ds_encrypt_in_place(const char *path, const n3ds_keys *keys, uint8_t method, const uint8_t *seed,
                                  n3ds_error *error)
{
    if (!path || !keys) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No game file or keys.");
    if (method != 0x00 && method != 0x01 && method != 0x0A && method != 0x0B)
        return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "Unknown crypto method 0x%02X.", method);
    image img;
    n3ds_status s = open_image(path, true, &img, error);
    uint8_t *buffer = NULL;
    n3c_seeddb seeds = {0};
    uint8_t seed_entry[0x20] = {0};
    if (s) goto done;
    buffer = malloc(MAX_CHUNK);
    if (!buffer) { s = n3c_fail(error, N3DS_ERR_NO_MEMORY, "Out of memory."); goto done; }
    for (int p = 0; p < img.part_count; ++p) {
        n3c_ncch *ncch = &img.parts[p].ncch;
        if (ncch->encrypted) continue;
        uint8_t *h = ncch->header;
        file_reader r = {img.fd, img.parts[p].offset, path};
        if ((s = n3c_ncch_plan(ncch, read_file, &r, false, error))) goto done; // ExeFS table read in clear
        h[0x188 + 3] = method;
        h[0x188 + 7] &= (uint8_t)~(0x01 | 0x04 | 0x20);
        if (seed) {
            h[0x188 + 7] |= 0x20;
            uint8_t check[24], digest[32];
            memcpy(check, seed, 16);
            memcpy(check + 16, h + 0x118, 8);
            n3c_sha256(check, sizeof check, digest);
            memcpy(h + 0x114, digest, 4);
            memcpy(seed_entry, h + 0x118, 8);
            memcpy(seed_entry + 8, seed, 16);
            seeds.data = seed_entry;
            seeds.count = 1;
        }
        ncch->encrypted = true;
        s = n3c_ncch_setup_keys(ncch, keys, &seeds, error);
        seeds.data = NULL;
        seeds.count = 0;
        if (s) goto done;
        for (size_t i = 0; i < ncch->segment_count; ++i) {
            const n3c_segment *g = &ncch->segments[i];
            for (uint64_t off = 0; off < g->length;) {
                size_t n = g->length - off < MAX_CHUNK ? (size_t)(g->length - off) : MAX_CHUNK;
                uint64_t at = img.parts[p].offset + g->offset + off;
                if ((s = n3c_pread(img.fd, at, buffer, n, path, error))) goto done;
                if (n3c_aes_ctr_xor(ncch->keys[g->key], ncch->ctr[g->section], g->ctr_offset + off, buffer, n)) {
                    s = n3c_fail(error, N3DS_ERR_IO, "AES failed.");
                    goto done;
                }
                if ((s = n3c_pwrite(img.fd, at, buffer, n, path, error))) goto done;
                off += n;
            }
        }
        if ((s = n3c_pwrite(img.fd, img.parts[p].offset, h, 0x200, path, error))) goto done;
    }
    if (fsync(img.fd) != 0) s = n3c_fail(error, N3DS_ERR_IO, "Can't save %s: %s.", path, strerror(errno));
done:
    free(buffer);
    free_image(&img);
    return s;
}

// ------------------------------------------------------------------ inspecting

n3ds_status n3c_inspect_cia(const char *path, n3ds_file_info *info, n3ds_error *error); // n3c_cia.c

n3ds_status n3ds_inspect(const char *path, n3ds_file_info *info, n3ds_error *error)
{
    if (!path || !info) return n3c_fail(error, N3DS_ERR_INVALID_ARGUMENT, "No file.");
    memset(info, 0, sizeof *info);
    image img;
    n3ds_error local;
    n3ds_status s = open_image(path, false, &img, &local);
    if (s == N3DS_OK) {
        uint8_t head[0x200];
        if (n3c_pread(img.fd, 0, head, sizeof head, path, NULL) == N3DS_OK)
            info->format = memcmp(head + 0x100, "NCSD", 4) == 0 ? N3DS_FORMAT_NCSD : N3DS_FORMAT_NCCH;
        for (int p = 0; p < img.part_count; ++p) {
            const uint8_t *h = img.parts[p].ncch.header;
            if (!img.parts[p].ncch.encrypted) continue;
            info->encrypted = 1;
            if (h[0x188 + 7] & 0x20) info->uses_seed = 1;
        }
        info->title_id = n3c_le64(img.parts[0].ncch.header + 0x118);
        char *journal_path = n3c_journal_path(path);
        info->partly_decrypted = journal_path && access(journal_path, F_OK) == 0;
        free(journal_path);
        free_image(&img);
        return N3DS_OK;
    }
    free_image(&img);
    if (s != N3DS_ERR_UNSUPPORTED_FORMAT) {
        if (error) *error = local;
        return s;
    }
    return n3c_inspect_cia(path, info, error);
}
