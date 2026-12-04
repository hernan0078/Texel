// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_image.h"
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

static uint16_t le16(const uint8_t *p) { return p[0] | (uint16_t)p[1] << 8; }
static uint32_t le32(const uint8_t *p) { return le16(p) | (uint32_t)le16(p + 2) << 16; }
static uint64_t le64(const uint8_t *p) { return le32(p) | (uint64_t)le32(p + 4) << 32; }
static int within(uint64_t limit, uint64_t offset, uint64_t size) { return offset <= limit && size <= limit - offset; }

static int by_address(const void *lhs, const void *rhs)
{
    uint32_t a = ((const struct vita_import *)lhs)->address, b = ((const struct vita_import *)rhs)->address;
    return (a > b) - (a < b);
}

const struct vita_import *vita_find_import(const struct vita_image *image, uint32_t pc)
{
    const struct vita_import key = { .address = pc };
    return image->count ? bsearch(&key, image->imports, image->count, sizeof(key), by_address) : NULL;
}

static int by_symbol(const void *lhs, const void *rhs)
{
    const struct vita_export *a = lhs, *b = rhs;
    if (a->library_id != b->library_id) return a->library_id > b->library_id ? 1 : -1;
    if (a->variable != b->variable) return a->variable - b->variable;
    return (a->nid > b->nid) - (a->nid < b->nid);
}

uint32_t vita_find_export(const struct vita_image *image, const struct vita_import *function)
{
    if (!image->export_count || !function->library_id) return 0;
    const struct vita_export key = {.library_id = function->library_id, .nid = function->nid};
    const struct vita_export *found = bsearch(&key, image->exports, image->export_count, sizeof(key), by_symbol);
    return found ? found->address : 0;
}

static int executable_address(const struct vita_image *image, uint32_t address)
{
    uint32_t pc = address & ~1u;
    for (unsigned i = 0; i < VITA_SEGMENTS; ++i) {
        const struct vita_segment *seg = &image->segments[i];
        if ((seg->protection & UC_PROT_EXEC) && pc >= seg->address && pc - seg->address < seg->size) return 1;
    }
    return 0;
}

static int image_contains(const struct vita_image *image, uint32_t address, size_t length)
{
    for (unsigned i = 0; i < VITA_SEGMENTS; ++i) {
        const struct vita_segment *seg = &image->segments[i];
        if (address >= seg->address && within(seg->size, address - seg->address, length)) return 1;
    }
    return 0;
}

static int from_guest(uc_engine *cpu, uint64_t address, void *out, size_t size)
{
    return within(UINT64_C(0x100000000), address, size) && uc_mem_read(cpu, address, out, size) == UC_ERR_OK;
}

int vita_read_string(uc_engine *cpu, uint32_t address, char *text, size_t capacity)
{
    for (size_t i = 0; i < capacity; ++i) {
        if (!from_guest(cpu, (uint64_t)address + i, text + i, 1)) return 0;
        if (!text[i]) return 1;
        if ((unsigned char)text[i] < 32 || (unsigned char)text[i] > 126) return 0;
    }
    return 0;
}

int vita_open_module(const char *guest, const char *executable, const char *system)
{
    char parent[PATH_MAX];
    if (!guest || (strncmp(guest, "app0:", 5) && strncmp(guest, "vs0:", 4))) return -1;
    const char *relative = strchr(guest, ':') + 1;
    if (*relative == '/') ++relative;
    const char *components[3];
    size_t count;
    if (!strncmp(guest, "app0:", 5) && !strncmp(relative, "sce_module/", 11)) {
        const char *slash = strrchr(executable, '/');
        if (!slash || (size_t)(slash - executable) >= sizeof(parent)) return -1;
        memcpy(parent, executable, slash - executable);
        parent[slash - executable] = 0;
        components[0] = "sce_module"; count = 1; relative += 11;
    } else if (system && !strncmp(guest, "vs0:", 4) && !strncmp(relative, "sys/external/", 13)) {
        if (strlen(system) >= sizeof(parent)) return -1;
        strcpy(parent, system);
        components[0] = "vs0"; components[1] = "sys"; components[2] = "external"; count = 3; relative += 13;
    } else return -1;
    size_t length = strlen(relative);
    if (length <= 6 || strcmp(relative + length - 6, ".suprx") || strchr(relative, '/')) return -1;
    int dir = open(parent, O_RDONLY | O_DIRECTORY);
    for (size_t i = 0; dir >= 0 && i < count; ++i) {
        int child = openat(dir, components[i], O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        close(dir);
        dir = child;
    }
    if (dir < 0) return -1;
    int fd = openat(dir, relative, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    close(dir);
    if (fd < 0) return -1;
    struct stat metadata;
    char magic[4];
    int matches = !fstat(fd, &metadata) && S_ISREG(metadata.st_mode) && read(fd, magic, sizeof(magic)) == sizeof(magic) &&
                  (!memcmp(magic, "SCE\0", 4) || !memcmp(magic, "\177ELF", 4));
    if (matches) return fd;
    close(fd);
    return -1;
}

static int load_imports(uc_engine *cpu, const struct vita_segment *module, const uint8_t *info, struct vita_image *s)
{
    uint32_t off = le32(info + 44), end = le32(info + 48);
    if (off > end || end > module->size) return 0;
    unsigned libraries = 0;
    while (off < end) {
        if (++libraries > 1024) return 0;
        uint8_t entry[52];
        uint64_t record = (uint64_t)module->address + off;
        if (end - off < 2 || !from_guest(cpu, record, entry, 2)) return 0;
        uint16_t size = le16(entry);
        if ((size != 36 && size != 52) || size > end - off || !from_guest(cpu, record, entry, size)) return 0;
        unsigned count = le16(entry + 6);
        unsigned vars = le16(entry + 8);
        if (count > VITA_IMPORTS - s->count) return 0;
        if (count) {
            void *more = realloc(s->imports, (s->count + count) * sizeof(*s->imports));
            if (!more) return 0;
            s->imports = more;
        }
        uint32_t name = le32(entry + (size == 52 ? 20 : 16));
        uint32_t nids = le32(entry + (size == 52 ? 28 : 20));
        uint32_t stubs = le32(entry + (size == 52 ? 32 : 24));
        uint32_t library_id = le32(entry + (size == 52 ? 16 : 12));
        char library[64] = {0};
        for (unsigned i = 0; name && i + 1 < sizeof(library); ++i) {
            if (!from_guest(cpu, (uint64_t)name + i, &library[i], 1)) return 0;
            if (!library[i]) break;
            if (library[i] < 32 || library[i] > 126) return 0;
        }
        for (unsigned i = 0; i < count; ++i) {
            uint8_t nid[4], stub[4];
            if (!from_guest(cpu, (uint64_t)nids + 4 * i, nid, 4) ||
                !from_guest(cpu, (uint64_t)stubs + 4 * i, stub, 4)) return 0;
            struct vita_import *imp = &s->imports[s->count++];
            imp->address = le32(stub) & ~UINT32_C(1);
            if (!executable_address(s, imp->address)) return 0;
            imp->nid = le32(nid);
            imp->library_id = library_id;
            memcpy(imp->library, library, sizeof(library));
        }
        if (vars) {
            if (vars > VITA_IMPORTS - s->variable_count) return 0;
            void *more = realloc(s->variables, (s->variable_count + vars) * sizeof(*s->variables));
            if (!more) return 0;
            s->variables = more;
            uint32_t var_nids = le32(entry + (size == 52 ? 36 : 28));
            uint32_t var_entries = le32(entry + (size == 52 ? 40 : 32));
            for (unsigned i = 0; i < vars; ++i) {
                uint32_t nid, address, header;
                if (!from_guest(cpu, (uint64_t)var_nids + 4*i, &nid, 4) ||
                    !from_guest(cpu, (uint64_t)var_entries + 4*i, &address, 4) ||
                    !image_contains(s, address, 4) || !from_guest(cpu, address, &header, 4)) return 0;
                uint32_t length = header >> 4;
                if ((header & 0xf000000fu) || length < 4 || length > 0x100000 || !image_contains(s, address, length)) return 0;
                s->variables[s->variable_count++] = (struct vita_var_import){library_id, nid, address + 4, length - 4, 0};
            }
        }
        off += size;
    }
    if (s->count) qsort(s->imports, s->count, sizeof(*s->imports), by_address);
    return 1;
}

static int load_exports(uc_engine *cpu, const struct vita_segment *module, const uint8_t *info, struct vita_image *image)
{
    // The exported module_start carries the Thumb bit even when the
    // corresponding module-info offset is word aligned.
    uint32_t start = le32(info + 68);
    image->entry = start && start < module->size ? module->address + start : 0;
    uint32_t off = le32(info + 36), end = le32(info + 40);
    if (off > end || end > module->size) return 0;
    unsigned libraries = 0;
    while (off < end) {
        if (++libraries > 1024) return 0;
        uint8_t row[32];
        if (end - off < sizeof(row) || !from_guest(cpu, (uint64_t)module->address + off, row, sizeof(row))) return 0;
        uint16_t size = le16(row), count = le16(row + 6);
        uint32_t vars = le32(row + 8);
        uint32_t library_id = le32(row + 16);
        if (size < sizeof(row) || size > end - off || (uint64_t)count + vars > VITA_IMPORTS - image->export_count) return 0;
        unsigned total = count + vars;
        if (library_id && total) {
            void *more = realloc(image->exports, (image->export_count + total) * sizeof(*image->exports));
            if (!more) return 0;
            image->exports = more;
        }
        for (unsigned i = 0; i < total; ++i) {
            uint8_t nid[4], entry[4];
            if (!from_guest(cpu, (uint64_t)le32(row + 24) + i * 4, nid, 4) ||
                !from_guest(cpu, (uint64_t)le32(row + 28) + i * 4, entry, 4)) return 0;
            uint32_t address = le32(entry), id = le32(nid);
            int variable = i >= count;
            if (variable ? !image_contains(image, address, 1) : !executable_address(image, address)) return 0;
            if (!variable && id == 0x935cd196) image->entry = address;
            else if (!variable && id == 0x79f8e492) image->stop = address;
            else if (variable && id == 0x70fba1e7) { // SceProcessParam export
                uint8_t header[8];
                if (image_contains(image, address, sizeof(header)) && from_guest(cpu, address, header, sizeof(header)) &&
                    le32(header + 4) == 0x32505350u && le32(header) >= sizeof(header) &&
                    image_contains(image, address, le32(header))) {
                    image->process_param = address;
                    uint32_t disabled;
                    if (le32(header) >= 40 && from_guest(cpu, (uint64_t)address + 36, &disabled, sizeof(disabled)) &&
                        disabled && image_contains(image, disabled, sizeof(uint32_t)))
                        from_guest(cpu, disabled, &image->preload_disabled, sizeof(uint32_t));
                }
            } else if (library_id) image->exports[image->export_count++] = (struct vita_export){library_id, id, address, variable};
        }
        off += size;
    }
    if (image->export_count) qsort(image->exports, image->export_count, sizeof(*image->exports), by_symbol);
    return executable_address(image, image->entry);
}

// SCE relocations use ELF ARM relocation types. Formats 0 and 1 carry a complete
// relocation; 0 may also encode a second instruction at a short displacement.
static int relocate_word(uc_engine *cpu, const struct vita_segment *segment, uint32_t offset, unsigned type, uint32_t symbol)
{
    if (type == 0 || type == 40 || type == 255) return 1;
    unsigned size = type == 8 ? 1 : 4;
    if (!within(segment->size, offset, size)) return 0;
    uint32_t pc = segment->address + offset, word = 0;
    if (uc_mem_read(cpu, pc, &word, size) != UC_ERR_OK) return 0;
    uint32_t displacement = symbol - pc;
    switch (type) {
    case 2: case 8: case 38: word = symbol; break;
    case 3: case 41: word = displacement; break;
    case 42: word = (word & 0x80000000u) | (displacement & 0x7fffffffu); break;
    case 28: case 29:
        word = (word & 0xff000000u) | ((displacement >> 2) & 0xffffffu);
        break;
    case 10: {
        uint32_t sign = (displacement >> 24) & 1;
        uint32_t j1 = sign ^ ((~displacement >> 23) & 1), j2 = sign ^ ((~displacement >> 22) & 1);
        word = (word & 0xd000f800u) | (sign << 10) | ((displacement >> 12) & 0x3ff)
             | (j1 << 29) | (j2 << 27) | (((displacement >> 1) & 0x7ff) << 16);
        break;
    }
    case 43: case 44:
        if (type == 44) symbol >>= 16;
        word = (word & ~0x000f0fffu) | ((symbol & 0xf000) << 4) | (symbol & 0xfff);
        break;
    case 47: case 48:
        if (type == 48) symbol >>= 16;
        word = (word & ~0x70ff040fu) | ((symbol >> 12) & 15) | ((symbol & 0x800) >> 1)
             | ((symbol & 0x700) << 20) | ((symbol & 0xff) << 16);
        break;
    default: return 0;
    }
    return uc_mem_write(cpu, pc, &word, size) == UC_ERR_OK;
}

int vita_bind_variables(uc_engine *cpu, struct vita_image *consumer, const struct vita_image *provider, int *changed)
{
    if (!provider->export_count) return 1;
    for (size_t i = 0; i < consumer->variable_count; ++i) {
        struct vita_var_import *v = &consumer->variables[i];
        if (v->bound) continue;
        const struct vita_export key = {.library_id = v->library_id, .nid = v->nid, .variable = 1};
        const struct vita_export *symbol = bsearch(&key, provider->exports, provider->export_count, sizeof(key), by_symbol);
        if (!symbol) continue;
        // Variable import formats 1 and 2 are different from ordinary image relocations.
        // They name a target segment and use the address supplied by the exporting module.
        for (uint32_t at = 0; at < v->length;) {
            uint32_t record[3] = {0};
            uint64_t address = (uint64_t)v->records + at;
            if (v->length - at < 8 || !from_guest(cpu, address, record, 8)) return 0;
            unsigned format = record[0] & 15, segment = (record[0] >> 4) & 15, type = (record[0] >> 8) & 255;
            uint32_t addend;
            if (format == 1) { addend = record[0] >> 16; at += 8; }
            else if (format == 2 && v->length - at >= 12 && from_guest(cpu, address + 8, record + 2, 4)) {
                addend = record[2]; at += 12;
            } else return 0;
            if (!consumer->segments[segment].size ||
                !relocate_word(cpu, &consumer->segments[segment], record[1], type, symbol->address + addend)) return 0;
        }
        v->bound = 1;
        *changed = 1;
    }
    return 1;
}

static int relocate(uc_engine *cpu, const struct vita_image *image, const uint8_t *records, size_t bytes)
{
    while (bytes >= 8) {
        uint32_t fields = le32(records), extra = le32(records + 4);
        unsigned format = fields & 15, symbol = (fields >> 4) & 15, target = (fields >> 16) & 15;
        if (format > 1 || (!format && bytes < 12) || !image->segments[target].size) return 0;
        if (symbol != 15 && !image->segments[symbol].size) return 0;
        uint32_t offset = format ? (fields >> 20) | ((extra & 0x3ff) << 12) : le32(records + 8);
        uint32_t value = (symbol == 15 ? 0 : image->segments[symbol].address) + (format ? extra >> 10 : extra);
        if (!relocate_word(cpu, &image->segments[target], offset, (fields >> 8) & 255, value)) return 0;
        unsigned second = (fields >> 20) & 255;
        if (!format && second) {
            uint64_t next = (uint64_t)offset + 2 * (fields >> 28);
            if (next > UINT32_MAX || !relocate_word(cpu, &image->segments[target], (uint32_t)next, second, value)) return 0;
        }
        unsigned length = format ? 8 : 12;
        records += length;
        bytes -= length;
    }
    return bytes == 0;
}

void vita_unload_image(uc_engine *cpu, struct vita_image *image)
{
    for (unsigned i = 0; i < VITA_SEGMENTS; ++i) {
        struct vita_segment *segment = &image->segments[i];
        if (segment->mapped) uc_mem_unmap(cpu, segment->page, segment->mapped);
    }
    free(image->imports);
    free(image->exports);
    free(image->variables);
    memset(image, 0, sizeof(*image));
}

int vita_load_image(uc_engine *cpu, int fd, uint32_t arena, size_t budget, struct vita_image *image, char *error, size_t capacity)
{
    uint8_t *file = MAP_FAILED;
    struct stat st = {0};
    const char *problem = "Cannot read this Vita executable.";
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < 112 || st.st_size > VITA_IMAGE_LIMIT) goto done;
    const uint64_t length = (uint64_t)st.st_size;
    file = mmap(NULL, (size_t)length, PROT_READ, MAP_PRIVATE, fd, 0);
    if (file == MAP_FAILED) goto done;
    problem = "Expected an unencrypted, prelinked Vita SELF or a relocatable Vita ELF module.";
    int self = !memcmp(file, "SCE\0", 4) && le32(file + 4) == 3;
    uint64_t elf = self ? le64(file + 64) : 0, table = self ? le64(file + 88) : 0;
    if (!within(length, elf, 52)) goto done;
    const uint8_t *eh = file + elf;
    uint64_t ph = self ? le64(file + 72) : le32(eh + 28);
    unsigned type = le16(eh + 16);
    if (memcmp(eh, "\177ELF\1\1", 6) || (type != 0xfe00 && type != 0xfe04) || le16(eh + 18) != 40 || le16(eh + 42) != 32) goto done;
    unsigned n = le16(eh + 44);
    if (!n || n > VITA_SEGMENTS || !within(length, ph, 32*n) || (self && !within(length, table, 32*n))) goto done;
    uint64_t cursor = arena;
    for (unsigned i = 0; i < n; ++i) {
        const uint8_t *p = file + ph + 32*i, *s = self ? file + table + 32*i : NULL;
        if (le32(p) != 1) continue;
        problem = "Unsupported or damaged Vita executable segment.";
        uint32_t size = le32(p + 20), disk = le32(p + 16), flags = le32(p + 24);
        uint64_t addr = le32(p + 8), pos = self ? le64(s) : le32(p + 4);
        uint64_t packed = self ? le64(s + 8) : disk, compression = self ? le64(s + 16) : 1;
        if (type == 0xfe04) {
            uint32_t alignment = le32(p + 28);
            if (alignment < 4096) alignment = 4096;
            if (alignment > VITA_IMAGE_LIMIT || (alignment & (alignment - 1))) goto done;
            addr = (cursor + alignment - 1) & ~(uint64_t)(alignment - 1);
        }
        uint64_t base = addr & ~UINT64_C(4095), pages = (addr + size + 4095 - base) & ~UINT64_C(4095);
        if (self && le64(s + 24) != 2) {
            problem = "This executable contains encrypted segments. Import the installed game folder with its matching Vita3K Decrypt All SELF export.";
            goto done;
        }
        if (!size || disk > size || pages > VITA_IMAGE_LIMIT || pages > budget - image->mapped ||
            !within(UINT64_C(0x100000000), base, pages) || !within(length, pos, packed) || (compression != 1 && compression != 2)) goto done;
        if (uc_mem_map(cpu, base, pages, UC_PROT_ALL) != UC_ERR_OK) goto done;
        uint32_t permissions = ((flags & 4) ? UC_PROT_READ : 0) | ((flags & 2) ? UC_PROT_WRITE : 0) | ((flags & 1) ? UC_PROT_EXEC : 0);
        image->segments[i] = (struct vita_segment){(uint32_t)addr, size, (uint32_t)base, (uint32_t)pages, permissions, disk};
        image->mapped += pages;
        cursor = base + pages;
        if (disk && compression == 2) {
            uint8_t *decoded = malloc(disk);
            if (!decoded) goto done;
            uLongf count = disk;
            int ok = uncompress(decoded, &count, file + pos, packed) == Z_OK && count == disk && uc_mem_write(cpu, addr, decoded, disk) == UC_ERR_OK;
            free(decoded);
            if (!ok) goto done;
        } else if (disk && (disk > packed || uc_mem_write(cpu, addr, file + pos, disk) != UC_ERR_OK)) goto done;
    }
    for (unsigned i = 0; i < n; ++i) {
        const uint8_t *p = file + ph + 32*i, *s = self ? file + table + 32*i : NULL;
        if (le32(p) != 0x60000000) continue;
        problem = "Unsupported Vita module relocation.";
        uint64_t size = le32(p + 16), pos = self ? le64(s) : le32(p + 4), packed = self ? le64(s + 8) : size;
        uint64_t compression = self ? le64(s + 16) : 1;
        if (type != 0xfe04 || (self && le64(s + 24) != 2) || !within(length, pos, packed) || size > VITA_IMAGE_LIMIT) goto done;
        if (compression == 2) {
            uint8_t *decoded = malloc(size);
            if (!decoded) goto done;
            uLongf count = size;
            int ok = uncompress(decoded, &count, file + pos, packed) == Z_OK && count == size && relocate(cpu, image, decoded, size);
            free(decoded);
            if (!ok) goto done;
        } else if (compression != 1 || size > packed || !relocate(cpu, image, file + pos, size)) goto done;
    }
    problem = "Could not read the Vita module entry point or imports.";
    uint32_t location = le32(eh + 24), index = location >> 30, offset = location & 0x3fffffffu;
    uint8_t info[92];
    const struct vita_segment *module = &image->segments[index];
    if (index >= n || !within(module->size, offset, sizeof(info)) || !from_guest(cpu, (uint64_t)module->address + offset, info, sizeof(info))) goto done;
    memcpy(image->name, info + 4, sizeof(image->name) - 1);
    image->attributes = le32(info);
    image->tls_file = le32(info + 60);
    image->tls_size = le32(info + 64);
    // Optional addresses in sce_module_info are offsets from the module-info segment.
    uint32_t *addresses[] = {&image->tls, &image->stop, &image->exidx_top, &image->exidx_end, &image->extab_top, &image->extab_end};
    const unsigned offsets[] = {56, 72, 76, 80, 84, 88};
    for (unsigned i = 0; i < sizeof(offsets) / sizeof(offsets[0]); ++i) {
        uint32_t relative = le32(info + offsets[i]);
        if (relative && relative != UINT32_MAX && relative <= module->size) *addresses[i] = module->address + relative;
    }
    if (!load_exports(cpu, module, info, image) || !load_imports(cpu, module, info, image)) goto done;
    for (unsigned i = 0; i < n; ++i) {
        const struct vita_segment *seg = &image->segments[i];
        if (seg->mapped && uc_mem_protect(cpu, seg->page, seg->mapped, seg->protection) != UC_ERR_OK) goto done;
    }
    problem = NULL;
done:
    if (file != MAP_FAILED) munmap(file, (size_t)st.st_size);
    if (problem) {
        snprintf(error, capacity, "%s", problem);
        vita_unload_image(cpu, image);
    }
    return !problem;
}

int vita_start_cpu(uc_engine **out, uint32_t return_pc)
{
    uc_engine *cpu = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu) != UC_ERR_OK) return 0;
    uint32_t sp = 0x70100000 - 16, cpacr = 0x00f00000, fpexc = 0x40000000, cpsr = 0x10;
    if (uc_ctl_set_cpu_model(cpu, UC_CPU_ARM_CORTEX_A9) != UC_ERR_OK ||
        uc_ctl_set_tcg_buffer_size(cpu, 16 * 1024 * 1024) != UC_ERR_OK ||
        uc_mem_map(cpu, 0x70000000, 1024*1024, UC_PROT_READ | UC_PROT_WRITE) != UC_ERR_OK ||
        uc_reg_write(cpu, UC_ARM_REG_C1_C0_2, &cpacr) != UC_ERR_OK || uc_reg_write(cpu, UC_ARM_REG_FPEXC, &fpexc) != UC_ERR_OK ||
        uc_reg_write(cpu, UC_ARM_REG_CPSR, &cpsr) != UC_ERR_OK || uc_reg_write(cpu, UC_ARM_REG_SP, &sp) != UC_ERR_OK ||
        uc_reg_write(cpu, UC_ARM_REG_LR, &return_pc) != UC_ERR_OK) {
        uc_close(cpu);
        return 0;
    }
    *out = cpu;
    return 1;
}
