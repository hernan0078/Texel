// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <unicorn/unicorn.h>
#include <stddef.h>
#include <stdint.h>

struct vita_allocation;
enum { vita_heap_bins = 32, vita_heap_hash_slots = 2048 };
struct vita_heap {
    unsigned char *memory;
    size_t capacity, mapped, memory_limit;
    size_t *memory_used;
    uint32_t base;
    uc_engine *cpu;
    struct vita_allocation *first;
    struct vita_allocation *free_bins[vita_heap_bins];
    struct vita_allocation *allocated[vita_heap_hash_slots];
};
struct vita_mspace {
    struct vita_heap heap;
    struct vita_mspace *next;
};
struct vita_heap *vita_mspace_find(struct vita_mspace *spaces, uint32_t handle);
uint32_t vita_mspace_create(struct vita_mspace **spaces, uc_engine *cpu, uint32_t address, uint32_t size);
int vita_mspace_destroy(struct vita_mspace **spaces, uint32_t handle);
int vita_heap_empty(const struct vita_heap *heap);
int vita_heap_init(struct vita_heap *heap, uc_engine *cpu, size_t *memory_used, size_t memory_limit);
void vita_heap_destroy(struct vita_heap *heap);
uint32_t vita_heap_alloc(struct vita_heap *heap, uint32_t size, uint32_t alignment, int zero);
uint32_t vita_heap_resize(struct vita_heap *heap, uint32_t address, uint32_t size);
uint32_t vita_heap_resize_aligned(struct vita_heap *heap, uint32_t address, uint32_t size, uint32_t alignment);
uint32_t vita_heap_size(struct vita_heap *heap, uint32_t address);
void vita_heap_free(struct vita_heap *heap, uint32_t address);
