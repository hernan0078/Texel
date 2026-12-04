// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_heap.h"
#include "guest_memory.h"
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static const uint32_t process_heap_base = 0x20000000;
enum { heap_chunk = 1024 * 1024 };
struct vita_allocation {
    uint32_t start, size;
    int free;
    struct vita_allocation *next, *previous;
    struct vita_allocation *free_next, *free_previous, *hash_next;
};

static unsigned size_bin(uint32_t size)
{
    return 31u - (unsigned)__builtin_clz(size);
}
static unsigned address_slot(uint32_t offset)
{
    uint32_t aligned = offset >> 4;
    return (aligned ^ (aligned >> 11) ^ (aligned >> 22)) & (vita_heap_hash_slots - 1);
}
static void insert_free(struct vita_heap *h, struct vita_allocation *block)
{
    struct vita_allocation **head = &h->free_bins[size_bin(block->size)];
    block->free = 1;
    block->free_previous = NULL;
    block->free_next = *head;
    if (*head) (*head)->free_previous = block;
    *head = block;
}
static void remove_free(struct vita_heap *h, struct vita_allocation *block)
{
    if (block->free_previous) block->free_previous->free_next = block->free_next;
    else h->free_bins[size_bin(block->size)] = block->free_next;
    if (block->free_next) block->free_next->free_previous = block->free_previous;
    block->free_previous = block->free_next = NULL;
}

int vita_heap_init(struct vita_heap *h, uc_engine *cpu, size_t *memory_used, size_t memory_limit)
{
    if (h->memory) return 1;
    size_t limit = 96 * 1024 * 1024;
    struct vita_allocation *first = calloc(1, sizeof(*first));
    if (!first) return 0;
    void *memory = mmap(NULL, limit, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (memory == MAP_FAILED) {
        free(first);
        return 0;
    }
    *first = (struct vita_allocation){.size = (uint32_t)limit, .free = 1};
    *h = (struct vita_heap){.memory = memory, .capacity = limit, .base = process_heap_base, .cpu = cpu,
                            .first = first, .memory_used = memory_used, .memory_limit = memory_limit};
    insert_free(h, first);
    return 1;
}

// A user-supplied mspace is already mapped. The process heap shares main RAM with
// thread stacks and kernel allocations. Only pages backing allocations consume it.
static int back_allocation(struct vita_heap *h, size_t end)
{
    if (!h->memory || end <= h->mapped) return 1;
    size_t available = (h->memory_limit - *h->memory_used) & ~(size_t)4095;
    size_t next = (end + heap_chunk - 1) & ~(size_t)(heap_chunk - 1);
    if (next - h->mapped > available) next = h->mapped + available;
    if (next < end) return 0;
    size_t bytes = next - h->mapped;
    if (uc_mem_map_ptr(h->cpu, h->base + h->mapped, bytes, UC_PROT_READ | UC_PROT_WRITE,
                       h->memory + h->mapped) != UC_ERR_OK) return 0;
    *h->memory_used += bytes;
    h->mapped = next;
    return 1;
}

struct vita_heap *vita_mspace_find(struct vita_mspace *spaces, uint32_t handle)
{
    for (; spaces; spaces = spaces->next)
        if (spaces->heap.base == handle) return &spaces->heap;
    return NULL;
}

uint32_t vita_mspace_create(struct vita_mspace **spaces, uc_engine *cpu, uint32_t address, uint32_t size)
{
    if (size <= 16 || !vita_guest_access(cpu, address, size, UC_PROT_READ | UC_PROT_WRITE)) return 0;
    for (struct vita_mspace *s = *spaces; s; s = s->next) {
        if ((uint64_t)address < (uint64_t)s->heap.base + s->heap.capacity &&
            (uint64_t)s->heap.base < (uint64_t)address + size) return 0;
    }
    struct vita_mspace *s = calloc(1, sizeof(*s));
    struct vita_allocation *first = calloc(1, sizeof(*first));
    if (!s || !first) { free(s); free(first); return 0; }
    // Leave the arena handle distinct from any allocation it returns.
    *first = (struct vita_allocation){.start = 16, .size = size - 16, .free = 1};
    s->heap = (struct vita_heap){.base = address, .capacity = size, .cpu = cpu, .first = first};
    insert_free(&s->heap, first);
    s->next = *spaces;
    *spaces = s;
    return address;
}

int vita_mspace_destroy(struct vita_mspace **spaces, uint32_t handle)
{
    for (struct vita_mspace **s = spaces; *s; s = &(*s)->next) {
        if ((*s)->heap.base != handle) continue;
        struct vita_mspace *old = *s;
        *s = old->next;
        vita_heap_destroy(&old->heap);
        free(old);
        return 1;
    }
    return 0;
}

int vita_heap_empty(const struct vita_heap *heap)
{
    for (const struct vita_allocation *b = heap->first; b; b = b->next)
        if (!b->free) return 0;
    return 1;
}

// Externally supplied heap ranges may span more than one Unicorn mapping.
static int copy_bytes(struct vita_heap *h, uint32_t dest, uint32_t src, uint32_t size)
{
    if (h->memory) {
        if (src) memcpy(h->memory + (dest - h->base), h->memory + (src - h->base), size);
        else memset(h->memory + (dest - h->base), 0, size);
        return 1;
    }
    unsigned char chunk[4096] = {0};
    while (size) {
        uint32_t n = size < sizeof(chunk) ? size : sizeof(chunk);
        if (src && uc_mem_read(h->cpu, src, chunk, n) != UC_ERR_OK) return 0;
        if (uc_mem_write(h->cpu, dest, chunk, n) != UC_ERR_OK) return 0;
        if (src) src += n;
        dest += n;
        size -= n;
    }
    return 1;
}

static struct vita_allocation *split(struct vita_heap *h, struct vita_allocation *block, uint32_t at)
{
    struct vita_allocation *tail = malloc(sizeof(*tail));
    if (!tail) return NULL;
    if (block->free) remove_free(h, block);
    *tail = (struct vita_allocation){.start = at, .size = block->start + block->size - at,
                                    .free = 1, .next = block->next, .previous = block};
    if (tail->next) tail->next->previous = tail;
    block->next = tail;
    block->size = at - block->start;
    if (block->free) insert_free(h, block);
    insert_free(h, tail);
    return tail;
}
static void merge_next(struct vita_heap *h, struct vita_allocation *block)
{
    struct vita_allocation *next = block->next;
    if (block->free) remove_free(h, block);
    remove_free(h, next);
    block->size += next->size;
    block->next = next->next;
    if (block->next) block->next->previous = block;
    if (block->free) insert_free(h, block);
    free(next);
}

uint32_t vita_heap_alloc(struct vita_heap *h, uint32_t size, uint32_t align, int zero)
{
    if (!size) size = 1;
    if (!align || (align & (align - 1)) || align > h->capacity) return 0;
    if (align < 16) align = 16;
    for (unsigned bin = size_bin(size); bin < vita_heap_bins; ++bin) {
        for (struct vita_allocation *b = h->free_bins[bin]; b; b = b->free_next) {
            uint64_t start = ((uint64_t)h->base + b->start + align - 1) & ~(uint64_t)(align - 1);
            start -= h->base;
            uint32_t end = b->start + b->size;
            if (start + size > end || !back_allocation(h, (size_t)start + size)) continue;
            if (start != b->start) { b = split(h, b, (uint32_t)start); if (!b) return 0; }
            if (start + size < end && !split(h, b, (uint32_t)start + size)) return 0;
            remove_free(h, b);
            b->free = 0;
            unsigned slot = address_slot(b->start);
            b->hash_next = h->allocated[slot];
            h->allocated[slot] = b;
            uint32_t address = h->base + (uint32_t)start;
            if (zero && !copy_bytes(h, address, 0, size)) { vita_heap_free(h, address); return 0; }
            return address;
        }
    }
    return 0;
}
static struct vita_allocation *lookup(struct vita_heap *h, uint32_t addr)
{
    if (addr < h->base || addr - h->base >= h->capacity) return NULL;
    uint32_t offset = addr - h->base;
    for (struct vita_allocation *b = h->allocated[address_slot(offset)]; b; b = b->hash_next)
        if (b->start == offset) return b;
    return NULL;
}
uint32_t vita_heap_size(struct vita_heap *h, uint32_t addr)
{
    struct vita_allocation *b = lookup(h, addr);
    return b ? b->size : 0;
}
void vita_heap_free(struct vita_heap *h, uint32_t addr)
{
    struct vita_allocation *b = lookup(h, addr);
    if (!b) return;
    struct vita_allocation **link = &h->allocated[address_slot(b->start)];
    while (*link != b) link = &(*link)->hash_next;
    *link = b->hash_next;
    b->hash_next = NULL;
    insert_free(h, b);
    if (b->next && b->next->free) merge_next(h, b);
    if (b->previous && b->previous->free) {
        b = b->previous;
        merge_next(h, b);
    }
    if (h->memory && !b->next) {
        // Keep one spare chunk for repeated small allocations.
        size_t keep = ((size_t)b->start + 2 * heap_chunk - 1) & ~(size_t)(heap_chunk - 1);
        if (keep < h->mapped && uc_mem_unmap(h->cpu, h->base + keep, h->mapped - keep) == UC_ERR_OK) {
            *h->memory_used -= h->mapped - keep;
            h->mapped = keep;
        }
    }
}
uint32_t vita_heap_resize(struct vita_heap *h, uint32_t addr, uint32_t size)
{
    return vita_heap_resize_aligned(h, addr, size, 16);
}

uint32_t vita_heap_resize_aligned(struct vita_heap *h, uint32_t addr, uint32_t size, uint32_t align)
{
    if (!align || (align & (align - 1))) return 0;
    if (!addr) return vita_heap_alloc(h, size, align, 0);
    if (!size) { vita_heap_free(h, addr); return 0; }
    struct vita_allocation *b = lookup(h, addr);
    if (!b) return 0;
    if (!(addr & (align - 1)) && size <= b->size) return addr;
    if (!(addr & (align - 1)) && b->next && b->next->free && size <= b->size + b->next->size) {
        if (back_allocation(h, (size_t)b->start + size)) {
            if (size < b->size + b->next->size && !split(h, b->next, b->start + size)) return 0;
            merge_next(h, b);
            return addr;
        }
    }
    uint32_t new_addr = vita_heap_alloc(h, size, align, 0);
    if (!new_addr) return 0;
    if (!copy_bytes(h, new_addr, addr, size < b->size ? size : b->size)) {
        vita_heap_free(h, new_addr);
        return 0;
    }
    vita_heap_free(h, addr);
    return new_addr;
}
void vita_heap_destroy(struct vita_heap *h)
{
    for (struct vita_allocation *b = h->first; b;) {
        struct vita_allocation *next = b->next;
        free(b); b = next;
    }
    if (h->memory) munmap(h->memory, h->capacity);
}
