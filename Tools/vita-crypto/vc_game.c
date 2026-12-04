// SPDX-License-Identifier: GPL-3.0-or-later
// In-place, restartable decryption of an installed Vita game folder.
//
// Plan (written once, atomically, to <game>/.texel-vita-decrypt):
//   TEXEL-VITA-DECRYPT 1
//   license <first 8 bytes of SHA-256(klicensee), hex>
//   file <salt> <size> <relative path>      one per PFS-encrypted file
// Progress lines appended (each fsync'ed) while working:
//   begin <path>   just before the temporary file replaces <path>
//   done <path>    after the rename
//   pfs-complete   all PFS files decrypted
// A file with "begin" but no "done" is checked: if its first sector still
// matches its unicv.db signature it is still encrypted and is redone,
// otherwise the rename happened and it counts as done. SELF decryption is
// naturally idempotent (decrypted SELFs read as plain), and sce_pfs and the
// journal are removed last.
#include "vc_internal.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define JOURNAL_NAME ".texel-vita-decrypt"
#define TMP_SUFFIX ".texel-tmp"

typedef struct str_list {
    char **items;
    size_t count, capacity;
} str_list;

static int list_add(str_list *list, const char *text)
{
    if (list->count == list->capacity) {
        size_t cap = list->capacity ? list->capacity * 2 : 64;
        char **more = realloc(list->items, cap * sizeof(*more));
        if (!more) return -1;
        list->items = more;
        list->capacity = cap;
    }
    if (!(list->items[list->count] = strdup(text))) return -1;
    ++list->count;
    return 0;
}

static void list_free(str_list *list)
{
    for (size_t i = 0; i < list->count; ++i) free(list->items[i]);
    free(list->items);
    memset(list, 0, sizeof(*list));
}

static bool has_suffix(const char *s, const char *suffix)
{
    size_t a = strlen(s), b = strlen(suffix);
    return a >= b && !strcasecmp(s + a - b, suffix);
}

// Collects regular files below `root` (relative paths). Skips sce_pfs, the
// journal, Finder litter and removes our own leftover temporary files.
static vita_status walk(const char *root, const char *rel, str_list *out, vita_error *error)
{
    char dir_path[4096];
    snprintf(dir_path, sizeof(dir_path), "%s%s%s", root, *rel ? "/" : "", rel);
    DIR *dir = opendir(dir_path);
    if (!dir) return vc_fail(error, VITA_ERR_IO, "Cannot list %s: %s", dir_path, strerror(errno));
    vita_status status = VITA_OK;
    struct dirent *d;
    while (status == VITA_OK && (d = readdir(dir))) {
        const char *name = d->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..") || !strcmp(name, ".DS_Store") || !strncmp(name, "._", 2)) continue;
        if (!*rel && (!strcmp(name, JOURNAL_NAME) || !strcmp(name, JOURNAL_NAME ".new") || !strcasecmp(name, "sce_pfs")))
            continue;
        char child_rel[4096], child[4096];
        if (snprintf(child_rel, sizeof(child_rel), "%s%s%s", rel, *rel ? "/" : "", name) >= (int)sizeof(child_rel)) {
            status = vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "Path too long under %s.", dir_path);
            break;
        }
        snprintf(child, sizeof(child), "%s/%s", root, child_rel);
        struct stat st;
        if (lstat(child, &st)) {
            status = vc_fail(error, VITA_ERR_IO, "Cannot read %s: %s", child, strerror(errno));
            break;
        }
        if (S_ISDIR(st.st_mode)) {
            status = walk(root, child_rel, out, error);
        } else if (S_ISREG(st.st_mode)) {
            if (has_suffix(name, TMP_SUFFIX)) unlink(child);
            else if (list_add(out, child_rel)) status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory listing files.");
        }
    }
    closedir(dir);
    return status;
}

static vita_status remove_tree(const char *path, vita_error *error)
{
    struct stat st;
    if (lstat(path, &st)) return errno == ENOENT ? VITA_OK : vc_fail(error, VITA_ERR_IO, "Cannot remove %s: %s", path, strerror(errno));
    if (S_ISDIR(st.st_mode)) {
        DIR *dir = opendir(path);
        if (!dir) return vc_fail(error, VITA_ERR_IO, "Cannot list %s: %s", path, strerror(errno));
        struct dirent *d;
        vita_status s = VITA_OK;
        while (s == VITA_OK && (d = readdir(dir))) {
            if (!strcmp(d->d_name, ".") || !strcmp(d->d_name, "..")) continue;
            char child[4096];
            snprintf(child, sizeof(child), "%s/%s", path, d->d_name);
            s = remove_tree(child, error);
        }
        closedir(dir);
        if (s != VITA_OK) return s;
        if (rmdir(path)) return vc_fail(error, VITA_ERR_IO, "Cannot remove %s: %s", path, strerror(errno));
        return VITA_OK;
    }
    if (unlink(path)) return vc_fail(error, VITA_ERR_IO, "Cannot remove %s: %s", path, strerror(errno));
    return VITA_OK;
}

static ssize_t read_full(int fd, uint8_t *buf, size_t len)
{
    size_t got = 0;
    while (got < len) {
        ssize_t r = read(fd, buf + got, len - got);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        got += (size_t)r;
    }
    return (ssize_t)got;
}

static int write_full(int fd, const void *buf, size_t len)
{
    const uint8_t *p = buf;
    while (len) {
        ssize_t w = write(fd, p, len);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return -1;
        p += w;
        len -= (size_t)w;
    }
    return 0;
}

static bool enough_space(const char *dir, uint64_t needed)
{
    struct statfs fs;
    if (statfs(dir, &fs)) return true; // cannot tell; let the write fail instead
    return (uint64_t)fs.f_bavail * fs.f_bsize >= needed + (1u << 20);
}

// ------------------------------------------------------------------ journal

typedef struct plan_file {
    uint32_t salt;
    uint64_t size;
    char *path;
    bool begun, done;
} plan_file;

typedef struct plan {
    char license[17];
    plan_file *files;
    size_t count;
    bool pfs_complete;
} plan;

static void plan_free(plan *p)
{
    for (size_t i = 0; i < p->count; ++i) free(p->files[i].path);
    free(p->files);
    memset(p, 0, sizeof(*p));
}

static plan_file *plan_find(plan *p, const char *path)
{
    for (size_t i = 0; i < p->count; ++i)
        if (!strcmp(p->files[i].path, path)) return &p->files[i];
    return NULL;
}

static void license_tag(const uint8_t klic[16], char out[17])
{
    uint8_t digest[32];
    vc_sha256(klic, 16, digest);
    for (int i = 0; i < 8; ++i) snprintf(out + 2 * i, 3, "%02x", digest[i]);
}

static vita_status journal_read(const char *path, plan *p, vita_error *error)
{
    memset(p, 0, sizeof(*p));
    FILE *f = fopen(path, "rb");
    if (!f) return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", path, strerror(errno));
    char line[4200];
    size_t number = 0, capacity = 0;
    vita_status status = VITA_OK;
    while (status == VITA_OK && fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        if (!n || line[n - 1] != '\n') break; // torn final line from a crash: ignore
        line[--n] = 0;
        if (++number == 1) {
            if (strcmp(line, "TEXEL-VITA-DECRYPT 1")) status = vc_fail(error, VITA_ERR_CORRUPT, "%s is not a Texel journal.", path);
            continue;
        }
        if (!strncmp(line, "license ", 8) && n == 24) {
            memcpy(p->license, line + 8, 17);
        } else if (!strncmp(line, "file ", 5)) {
            unsigned salt = 0;
            unsigned long long size = 0;
            int used = 0;
            if (sscanf(line + 5, "%u %llu %n", &salt, &size, &used) != 2 || !used || !line[5 + used]) {
                status = vc_fail(error, VITA_ERR_CORRUPT, "Journal %s line %zu is malformed.", path, number);
                break;
            }
            if (p->count == capacity) {
                capacity = capacity ? capacity * 2 : 64;
                plan_file *more = realloc(p->files, capacity * sizeof(*more));
                if (!more) {
                    status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading the journal.");
                    break;
                }
                p->files = more;
            }
            plan_file *pf = &p->files[p->count];
            memset(pf, 0, sizeof(*pf));
            pf->salt = salt;
            pf->size = size;
            if (!(pf->path = strdup(line + 5 + used))) {
                status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading the journal.");
                break;
            }
            ++p->count;
        } else if (!strncmp(line, "begin ", 6) || !strncmp(line, "done ", 5)) {
            bool done = line[0] == 'd';
            plan_file *pf = plan_find(p, line + (done ? 5 : 6));
            if (!pf) {
                status = vc_fail(error, VITA_ERR_CORRUPT, "Journal %s names an unknown file.", path);
                break;
            }
            if (done) pf->done = true;
            else pf->begun = true;
        } else if (!strcmp(line, "pfs-complete")) {
            p->pfs_complete = true;
        } else {
            status = vc_fail(error, VITA_ERR_CORRUPT, "Journal %s line %zu is not understood.", path, number);
        }
    }
    fclose(f);
    if (status == VITA_OK && (number == 0 || !p->license[0]))
        status = vc_fail(error, VITA_ERR_CORRUPT, "Journal %s is incomplete.", path);
    if (status != VITA_OK) plan_free(p);
    return status;
}

static vita_status journal_append(const char *path, const char *kind, const char *value, vita_error *error)
{
    int fd = open(path, O_WRONLY | O_APPEND);
    if (fd < 0) return vc_fail(error, VITA_ERR_IO, "Cannot update %s: %s", path, strerror(errno));
    char line[4200];
    int n = snprintf(line, sizeof(line), "%s%s%s\n", kind, value ? " " : "", value ? value : "");
    int failed = n <= 0 || n >= (int)sizeof(line) || write_full(fd, line, (size_t)n) || fsync(fd);
    int e = errno;
    close(fd);
    if (failed) return vc_fail(error, e == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot update %s: %s", path, strerror(e));
    return VITA_OK;
}

static vita_status journal_create(const char *path, const plan *p, vita_error *error)
{
    char tmp[4200];
    snprintf(tmp, sizeof(tmp), "%s.new", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return vc_fail(error, errno == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot create %s: %s", tmp, strerror(errno));
    fprintf(f, "TEXEL-VITA-DECRYPT 1\nlicense %s\n", p->license);
    for (size_t i = 0; i < p->count; ++i)
        fprintf(f, "file %u %llu %s\n", p->files[i].salt, (unsigned long long)p->files[i].size, p->files[i].path);
    int failed = fflush(f) || fsync(fileno(f));
    int e = errno;
    if (fclose(f)) failed = 1;
    if (failed || rename(tmp, path)) {
        if (!failed) e = errno;
        unlink(tmp);
        return vc_fail(error, e == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot write %s: %s", path, strerror(e));
    }
    return VITA_OK;
}

// ------------------------------------------------------------------ mapping

static const vc_pfs_table *find_table(const vc_pfs_image *image, uint32_t salt)
{
    for (size_t i = 0; i < image->table_count; ++i)
        if (image->tables[i].salt == salt) return &image->tables[i];
    return NULL;
}

typedef struct candidate {
    const char *path;      // relative
    uint64_t size;
    uint8_t *head;         // first sector (cached) or NULL
    size_t head_len;
    bool taken;
    size_t order;          // index in files.db, SIZE_MAX if not listed
} candidate;

static int by_order(const void *a, const void *b)
{
    size_t x = ((const candidate *)a)->order, y = ((const candidate *)b)->order;
    return (x > y) - (x < y);
}

static vita_status read_head(const char *game, candidate *c, uint32_t sector_size, uint8_t *buf, size_t *len,
                             vita_error *error)
{
    if (c->head) {
        memcpy(buf, c->head, c->head_len);
        *len = c->head_len;
        return VITA_OK;
    }
    char full[4200];
    snprintf(full, sizeof(full), "%s/%s", game, c->path);
    int fd = open(full, O_RDONLY);
    if (fd < 0) return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", full, strerror(errno));
    size_t want = c->size < sector_size ? (size_t)c->size : sector_size;
    ssize_t got = read_full(fd, buf, want);
    close(fd);
    if (got != (ssize_t)want) return vc_fail(error, VITA_ERR_IO, "Cannot read %s.", full);
    *len = want;
    return VITA_OK;
}

// Relates each unicv.db table to the file whose first sector it signs (the
// approach psvpfsparser uses). Candidates are tried in files.db order starting
// after the previous match, so tables stored in file order match at once.
static vita_status build_plan(const char *game, const vc_pfs_image *image, const vc_pfs_ctx *ctx, const str_list *disk,
                              plan *p, vita_error *error)
{
    uint32_t sector_size = 0;
    for (size_t i = 0; i < image->table_count; ++i) {
        if (!image->tables[i].sectors) continue;
        if (sector_size && image->tables[i].sector_size != sector_size)
            return vc_fail(error, VITA_ERR_UNSUPPORTED_FORMAT, "unicv.db mixes sector sizes; this layout is not supported.");
        sector_size = image->tables[i].sector_size;
    }
    candidate *cands = calloc(disk->count + 1, sizeof(*cands));
    uint8_t *buf = malloc(sector_size ? sector_size : 16);
    if (!cands || !buf) {
        free(cands);
        free(buf);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory planning the decryption.");
    }
    // Candidate order: files.db order first, then any other files on disk.
    for (size_t i = 0; i < disk->count; ++i) {
        cands[i].path = disk->items[i];
        cands[i].order = SIZE_MAX;
        for (size_t e = 0; e < image->entry_count; ++e)
            if (!strcasecmp(image->entries[e].path, disk->items[i])) {
                cands[i].order = e;
                break;
            }
    }
    size_t n = disk->count;
    qsort(cands, n, sizeof(*cands), by_order);
    vita_status status = VITA_OK;
    size_t cache_budget = 64u << 20;
    for (size_t i = 0; i < n && status == VITA_OK; ++i) {
        char full[4200];
        snprintf(full, sizeof(full), "%s/%s", game, cands[i].path);
        struct stat st;
        if (stat(full, &st)) status = vc_fail(error, VITA_ERR_IO, "Cannot read %s: %s", full, strerror(errno));
        cands[i].size = (uint64_t)st.st_size;
    }
    size_t plan_capacity = 0, cursor = 0;
    for (size_t t = 0; t < image->table_count && status == VITA_OK; ++t) {
        const vc_pfs_table *table = &image->tables[t];
        if (!table->sectors) continue;
        uint8_t secret[20], key[20], zero[4] = {0};
        vc_pfs_secret(ctx, table->salt, secret);
        vc_hmac_sha1(secret, 20, zero, 4, key);
        size_t found = n;
        for (size_t k = 0; k < n && status == VITA_OK; ++k) {
            size_t i = (cursor + k) % n;
            candidate *c = &cands[i];
            if (c->taken || !c->size || (c->size + sector_size - 1) / sector_size != table->sectors) continue;
            size_t len = 0;
            status = read_head(game, c, sector_size, buf, &len, error);
            if (status != VITA_OK) break;
            if (!c->head && len <= cache_budget && (c->head = malloc(len ? len : 1))) {
                memcpy(c->head, buf, len);
                c->head_len = len;
                cache_budget -= len;
            }
            uint8_t sig[20];
            vc_hmac_sha1(key, 20, buf, len, sig);
            if (!memcmp(sig, table->signatures, 20)) {
                found = i;
                break;
            }
        }
        if (status != VITA_OK) break;
        if (found == n) {
            status = vc_fail(error, VITA_ERR_CORRUPT,
                             "A protected file listed in sce_pfs/unicv.db (table %u) is missing or damaged.", table->salt);
            break;
        }
        candidate *c = &cands[found];
        c->taken = true;
        cursor = found + 1;
        free(c->head);
        c->head = NULL;
        const vc_pfs_entry *entry = vc_pfs_find(image, c->path);
        if (!entry) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "%s is protected but missing from sce_pfs/files.db.", c->path);
            break;
        }
        if (entry->type & VC_PFS_TYPE_NENC) continue; // stored in clear
        if (entry->size != c->size) {
            status = vc_fail(error, VITA_ERR_CORRUPT, "%s should be %u bytes but is %llu.", c->path, entry->size,
                             (unsigned long long)c->size);
            break;
        }
        if (p->count == plan_capacity) {
            plan_capacity = plan_capacity ? plan_capacity * 2 : 64;
            plan_file *more = realloc(p->files, plan_capacity * sizeof(*more));
            if (!more) {
                status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory planning the decryption.");
                break;
            }
            p->files = more;
        }
        plan_file *pf = &p->files[p->count];
        memset(pf, 0, sizeof(*pf));
        pf->salt = table->salt;
        pf->size = c->size;
        if (!(pf->path = strdup(c->path))) {
            status = vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory planning the decryption.");
            break;
        }
        ++p->count;
    }
    for (size_t i = 0; i < n; ++i) free(cands[i].head);
    free(cands);
    free(buf);
    return status;
}

// ------------------------------------------------------------------ work

typedef struct progress_state {
    vita_progress_fn fn;
    void *context;
    uint64_t done, total, last_report;
} progress_state;

static bool report(progress_state *ps, bool force)
{
    if (!ps->fn) return false;
    if (!force && ps->done - ps->last_report < (1u << 20)) return false;
    ps->last_report = ps->done;
    return ps->fn(ps->context, ps->done, ps->total) != 0;
}

// Returns 1 when the first sector still matches its signature (file encrypted).
static vita_status first_sector_matches(const char *full, const vc_pfs_table *table, const uint8_t secret[20],
                                        uint64_t size, bool *matches, vita_error *error)
{
    uint8_t *buf = malloc(table->sector_size);
    if (!buf) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory.");
    int fd = open(full, O_RDONLY);
    if (fd < 0) {
        free(buf);
        return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", full, strerror(errno));
    }
    size_t want = size < table->sector_size ? (size_t)size : table->sector_size;
    ssize_t got = read_full(fd, buf, want);
    close(fd);
    if (got != (ssize_t)want) {
        free(buf);
        return vc_fail(error, VITA_ERR_IO, "Cannot read %s.", full);
    }
    uint8_t sig[20];
    vc_pfs_sector_signature(secret, 0, buf, want, sig);
    free(buf);
    *matches = !memcmp(sig, table->signatures, 20);
    return VITA_OK;
}

static vita_status decrypt_one(const char *game, const char *journal, const vc_pfs_ctx *ctx, const vc_pfs_table *table,
                               plan_file *pf, progress_state *ps, int *renames_left, vita_error *error)
{
    char full[4200], tmp[4300];
    snprintf(full, sizeof(full), "%s/%s", game, pf->path);
    snprintf(tmp, sizeof(tmp), "%s" TMP_SUFFIX, full);
    struct stat st;
    if (stat(full, &st)) return vc_fail(error, VITA_ERR_IO, "Cannot read %s: %s", full, strerror(errno));
    if ((uint64_t)st.st_size != pf->size)
        return vc_fail(error, VITA_ERR_CORRUPT, "%s changed size since decryption started.", pf->path);
    uint32_t sectors = (uint32_t)((pf->size + table->sector_size - 1) / table->sector_size);
    if (sectors != table->sectors) return vc_fail(error, VITA_ERR_CORRUPT, "%s does not match its integrity table.", pf->path);

    uint8_t secret[20], mask[16];
    vc_pfs_secret(ctx, table->salt, secret);
    vc_pfs_tweak_mask(ctx, table->salt, table->version > 1 ? table->dbseed : NULL, mask);
    bool encrypted = true;
    vita_status s = first_sector_matches(full, table, secret, pf->size, &encrypted, error);
    if (s != VITA_OK) return s;
    if (!encrypted) {
        if (!pf->begun) return vc_fail(error, VITA_ERR_CORRUPT, "%s is damaged (its first block fails its check).", pf->path);
        // The rename completed before the journal was updated.
        s = journal_append(journal, "done", pf->path, error);
        if (s == VITA_OK) pf->done = true, ps->done += pf->size;
        return s;
    }
    if (!enough_space(game, pf->size))
        return vc_fail(error, VITA_ERR_NO_SPACE, "Not enough free space to decrypt %s (needs %llu MB free).", pf->path,
                       (unsigned long long)(pf->size >> 20) + 1);

    int in = open(full, O_RDONLY);
    if (in < 0) return vc_fail(error, VITA_ERR_IO, "Cannot open %s: %s", full, strerror(errno));
    int out = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) {
        int e = errno;
        close(in);
        return vc_fail(error, e == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot create %s: %s", tmp, strerror(e));
    }
    uint8_t *buf = malloc(table->sector_size);
    if (!buf) {
        close(in), close(out), unlink(tmp);
        return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory.");
    }
    s = VITA_OK;
    uint64_t start_done = ps->done;
    for (uint32_t sector = 0; sector < sectors && s == VITA_OK; ++sector) {
        uint64_t offset = (uint64_t)sector * table->sector_size;
        size_t len = pf->size - offset < table->sector_size ? (size_t)(pf->size - offset) : table->sector_size;
        if (read_full(in, buf, len) != (ssize_t)len) {
            s = vc_fail(error, VITA_ERR_IO, "Cannot read %s.", full);
            break;
        }
        uint8_t sig[20];
        vc_pfs_sector_signature(secret, sector, buf, len, sig);
        if (memcmp(sig, table->signatures + (size_t)sector * 20, 20)) {
            s = vc_fail(error, VITA_ERR_CORRUPT, "%s is damaged at byte %llu (block check failed).", pf->path,
                        (unsigned long long)offset);
            break;
        }
        if (vc_pfs_sector_crypt(false, ctx->aes_key, mask, offset, buf, len)) {
            s = vc_fail(error, VITA_ERR_CORRUPT, "AES failed decrypting %s.", pf->path);
            break;
        }
        if (write_full(out, buf, len)) {
            int e = errno;
            s = vc_fail(error, e == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot write %s: %s", tmp, strerror(e));
            break;
        }
        ps->done = start_done + offset + len;
        if (report(ps, false)) s = vc_fail(error, VITA_ERR_CANCELLED, "Decryption was cancelled.");
    }
    free(buf);
    close(in);
    if (s == VITA_OK && fsync(out)) {
        int e = errno;
        s = vc_fail(error, e == ENOSPC ? VITA_ERR_NO_SPACE : VITA_ERR_IO, "Cannot write %s: %s", tmp, strerror(e));
    }
    close(out);
    if (s == VITA_OK) s = journal_append(journal, "begin", pf->path, error);
    if (s == VITA_OK && rename(tmp, full)) s = vc_fail(error, VITA_ERR_IO, "Cannot replace %s: %s", full, strerror(errno));
    if (s != VITA_OK) {
        unlink(tmp);
        ps->done = start_done;
        return s;
    }
    pf->begun = true;
    if (*renames_left > 0 && --*renames_left == 0)
        return vc_fail(error, VITA_ERR_CANCELLED, "Simulated interruption after replacing %s.", pf->path);
    s = journal_append(journal, "done", pf->path, error);
    if (s == VITA_OK) pf->done = true;
    return s;
}

static bool is_self_name(const char *rel)
{
    const char *base = strrchr(rel, '/');
    base = base ? base + 1 : rel;
    return !strcasecmp(base, "eboot.bin") || has_suffix(base, ".suprx") || has_suffix(base, ".skprx") ||
           has_suffix(base, ".self");
}

// Reads CONTENT_ID from a plain param.sfo; returns false when unreadable.
static bool sfo_content_id(const char *game, char out[37])
{
    char path[4200];
    snprintf(path, sizeof(path), "%s/sce_sys/param.sfo", game);
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    uint8_t data[64 * 1024];
    size_t len = fread(data, 1, sizeof(data), f);
    fclose(f);
    if (len < 20 || memcmp(data, "\0PSF", 4)) return false;
    uint32_t keys = vc_le32(data + 8), values = vc_le32(data + 12), count = vc_le32(data + 16);
    if (keys > len || values > len || count > 1024 || 20 + 16ull * count > keys) return false;
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *e = data + 20 + 16 * i;
        uint32_t key = vc_le16(e), length = vc_le32(e + 4), offset = vc_le32(e + 12);
        if (keys + key + 11 > len || memcmp(data + keys + key, "CONTENT_ID", 11)) continue;
        if (length < 36 || (uint64_t)values + offset + 36 > len) return false;
        memcpy(out, data + values + offset, 36);
        out[36] = 0;
        return true;
    }
    return false;
}

vita_status vc_decrypt_game(const char *game, const vita_keys *keys, const char *license_path, vita_progress_fn progress,
                            void *context, int crash_after_renames, vita_error *error)
{
    if (error) error->code = VITA_OK, error->message[0] = 0;
    if (!game || !keys) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No game folder or keys given.");
    struct stat st;
    if (stat(game, &st) || !S_ISDIR(st.st_mode)) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "%s is not a folder.", game);

    char path[4200], journal[4200];
    snprintf(journal, sizeof(journal), "%s/" JOURNAL_NAME, game);
    if (!license_path) {
        snprintf(path, sizeof(path), "%s/sce_sys/package/work.bin", game);
        license_path = path;
    }
    vita_license license;
    vita_status s = vita_license_load_file(license_path, &license, error);
    if (s == VITA_ERR_NO_LICENSE && license_path == path)
        return vc_fail(error, VITA_ERR_NO_LICENSE, "This game has no license (sce_sys/package/work.bin). Add its license first.");
    if (s != VITA_OK) return s;
    char sfo_id[37];
    if (sfo_content_id(game, sfo_id) && strcmp(sfo_id, license.content_id))
        return vc_fail(error, VITA_ERR_WRONG_LICENSE, "The license is for %s but the game is %s.", license.content_id, sfo_id);

    char missing[1024];
    snprintf(path, sizeof(path), "%s/sce_pfs/files.db", game);
    bool has_pfs = access(path, F_OK) == 0;
    bool has_journal = access(journal, F_OK) == 0;
    char tag[17];
    license_tag(license.klicensee, tag);

    progress_state ps = {progress, context, 0, 0, 0};
    int renames_left = crash_after_renames;
    plan p;
    memset(&p, 0, sizeof(p));
    str_list disk = {0};

    if (has_journal) {
        s = journal_read(journal, &p, error);
        if (s != VITA_OK) return s;
        if (strcmp(p.license, tag)) {
            plan_free(&p);
            return vc_fail(error, VITA_ERR_WRONG_LICENSE,
                           "This folder was partly decrypted with a different license. Use the same license to finish.");
        }
    }
    if (has_journal && !has_pfs && !p.pfs_complete) {
        plan_free(&p);
        return vc_fail(error, VITA_ERR_CORRUPT,
                       "sce_pfs was removed before decryption finished; the game cannot be completed. Import it again.");
    }
    if (has_pfs && !p.pfs_complete) {
        if (vita_keys_missing(keys, VITA_KEYSET_PFS, missing, sizeof(missing))) {
            plan_free(&p);
            return vc_fail(error, VITA_ERR_MISSING_KEY, "The keys file is missing: %s.", missing);
        }
        vc_pfs_image image;
        vc_pfs_ctx ctx;
        s = vc_pfs_load(game, keys, license.klicensee, &image, &ctx, error);
        if (s != VITA_OK) {
            plan_free(&p);
            return s;
        }
        if (!has_journal) {
            s = walk(game, "", &disk, error);
            if (s == VITA_OK) {
                memcpy(p.license, tag, sizeof(tag));
                s = build_plan(game, &image, &ctx, &disk, &p, error);
            }
            if (s == VITA_OK) s = journal_create(journal, &p, error);
            list_free(&disk);
        }
        for (size_t i = 0; i < p.count; ++i) ps.total += p.files[i].size;
        for (size_t i = 0; i < p.count; ++i) if (p.files[i].done) ps.done += p.files[i].size;
        // SELF work is counted once the PFS layer is off; estimate it with the SELF sizes.
        for (size_t i = 0; i < p.count; ++i) if (is_self_name(p.files[i].path)) ps.total += p.files[i].size;
        if (s == VITA_OK) report(&ps, true);
        for (size_t i = 0; i < p.count && s == VITA_OK; ++i) {
            plan_file *pf = &p.files[i];
            if (pf->done) continue;
            const vc_pfs_table *table = find_table(&image, pf->salt);
            if (!table) {
                s = vc_fail(error, VITA_ERR_CORRUPT, "sce_pfs/unicv.db no longer lists %s.", pf->path);
                break;
            }
            s = decrypt_one(game, journal, &ctx, table, pf, &ps, &renames_left, error);
        }
        memset(&ctx, 0, sizeof(ctx));
        vc_pfs_free(&image);
        if (s == VITA_OK) s = journal_append(journal, "pfs-complete", NULL, error);
        if (s != VITA_OK) {
            plan_free(&p);
            return s;
        }
    } else {
        // Already free of PFS: progress covers SELFs only.
        ps.done = ps.total = 0;
    }

    // SELF phase.
    s = walk(game, "", &disk, error);
    uint64_t self_total = 0;
    for (size_t i = 0; s == VITA_OK && i < disk.count; ++i) {
        if (!is_self_name(disk.items[i])) continue;
        snprintf(path, sizeof(path), "%s/%s", game, disk.items[i]);
        if (!stat(path, &st)) self_total += (uint64_t)st.st_size;
    }
    if (ps.total < ps.done + self_total) ps.total = ps.done + self_total;
    uint64_t self_base = ps.total - self_total;
    ps.done = self_base;
    for (size_t i = 0; s == VITA_OK && i < disk.count; ++i) {
        if (!is_self_name(disk.items[i])) continue;
        snprintf(path, sizeof(path), "%s/%s", game, disk.items[i]);
        if (stat(path, &st)) continue;
        if (!enough_space(game, (uint64_t)st.st_size * 2)) {
            s = vc_fail(error, VITA_ERR_NO_SPACE, "Not enough free space to decrypt %s.", disk.items[i]);
            break;
        }
        s = vita_self_decrypt_file_in_place(path, keys, license.klicensee, error);
        ps.done += (uint64_t)st.st_size;
        if (s == VITA_OK && report(&ps, true)) s = vc_fail(error, VITA_ERR_CANCELLED, "Decryption was cancelled.");
    }
    list_free(&disk);
    plan_free(&p);
    if (s != VITA_OK) return s;

    snprintf(path, sizeof(path), "%s/sce_pfs", game);
    s = remove_tree(path, error);
    if (s == VITA_OK && unlink(journal) && errno != ENOENT)
        s = vc_fail(error, VITA_ERR_IO, "Cannot remove %s: %s", journal, strerror(errno));
    if (s == VITA_OK) {
        ps.done = ps.total;
        report(&ps, true);
    }
    return s;
}

vita_status vita_decrypt_game(const char *game_dir, const vita_keys *keys, const char *license_path,
                              vita_progress_fn progress, void *context, vita_error *error)
{
    return vc_decrypt_game(game_dir, keys, license_path, progress, context, 0, error);
}
