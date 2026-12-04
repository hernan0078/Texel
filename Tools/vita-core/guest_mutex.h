// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include "guest_threads.h"

struct vita_lwmutex { uint32_t address, id; };
struct vita_lock_work { uint32_t owner, waiters, count, attributes, uid, reserved[3]; };
struct vita_kernel_cond { uint32_t uid, mutex; };
struct vita_sync_wait {
    uint32_t owner, mutex, cond, timeout_ptr, result;
    uint32_t event, bits, mode, output;
    int32_t count;
    int kernel;
    uint64_t deadline, order;
};
struct vita_event_flag { uint32_t id, attributes, bits; };
struct vita_mutex_table {
    struct vita_event_flag flags[128];
    struct vita_lwmutex entries[256], conditions[256];
    struct vita_lock_work kernel_locks[128];
    struct vita_kernel_cond kernel_conditions[128];
    struct vita_sync_wait waits[vita_task_limit];
    uint64_t next_order;
};
enum vita_mutex_op { vita_lock, vita_try_lock, vita_unlock, vita_delete };

uint32_t vita_mutex_create(struct vita_mutex_table *table, uc_engine *cpu, uint32_t *next_id,
                           uint32_t thread, uint32_t address, uint32_t attributes, int32_t initial);
uint32_t vita_mutex_change(struct vita_mutex_table *table, uc_engine *cpu, uint32_t thread,
                           uint32_t address, int32_t count, enum vita_mutex_op op, int *would_block);
uint32_t vita_cond_create(struct vita_mutex_table *table, uc_engine *cpu, uint32_t *next_id,
                          uint32_t address, uint32_t attributes, uint32_t mutex_address);
uint32_t vita_cond_action(struct vita_mutex_table *table, uc_engine *cpu, uint32_t address, int remove);
uint32_t vita_mutex_wait(struct vita_mutex_table *table, struct vita_threads *threads, uint32_t owner,
                         uint32_t work, uint32_t timeout, int32_t count, int condition, uint64_t now);
uint32_t vita_cond_signal(struct vita_mutex_table *table, struct vita_threads *threads, uint32_t address,
                          int all, int remove, uint32_t only, uint64_t now);
void vita_mutex_poll(struct vita_mutex_table *table, struct vita_threads *threads, uint64_t now);
uint32_t vita_kernel_sync(struct vita_mutex_table *table, struct vita_threads *threads, uint32_t *next_id,
                          uint32_t owner, uint32_t nid, uint32_t a, uint32_t b, uint32_t c, uint64_t now);

uint32_t vita_flag_create(struct vita_mutex_table *t, uint32_t *next_id, uint32_t attributes, uint32_t initial);
uint32_t vita_flag_signal(struct vita_mutex_table *t, struct vita_threads *s, uint32_t id, uint32_t value, int operation, uint64_t now);
uint32_t vita_flag_wait(struct vita_mutex_table *t, struct vita_threads *s, uint32_t id, uint32_t bits, uint32_t mode,
                        uint32_t output, uint32_t timeout, uint64_t now, int poll);
