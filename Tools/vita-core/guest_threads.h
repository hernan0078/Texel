// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "guest_image.h"

enum { vita_kernel_tls_size = 0x800 };
enum { vita_task_limit = 24, vita_stack_limit = 32 };
enum vita_task_state { task_free, task_dormant, task_ready, task_sleeping, task_joining, task_sync, task_exited };
struct vita_task {
    enum vita_task_state state;
    uc_context *context;
    unsigned memory;
    uint32_t id, entry, pc, tls, arg_size, args, status;
    uint32_t target, status_ptr, timeout_ptr, result;
    uint64_t wake;
    int fresh, set_result, callback;
};
struct vita_stack { uint32_t base, size; int overlays_disabled; };
struct vita_threads {
    struct vita_task tasks[vita_task_limit];
    struct vita_stack stacks[vita_stack_limit];
    uc_engine *cpu;
    uc_context *initial;
    const struct vita_image *process;
    unsigned active, running;
    size_t *used, limit, tls_pages;
    uint32_t *next_id;
};

int vita_threads_init(struct vita_threads *s, uc_engine *cpu, const struct vita_image *process,
                      size_t *used, size_t limit, uint32_t *next_id);
void vita_threads_close(struct vita_threads *s);
int vita_map_stack(struct vita_threads *s, uint32_t id, uint32_t size);
void vita_unmap_stack(struct vita_threads *s, unsigned memory);
void vita_enter_stack(struct vita_threads *s, unsigned memory);
uint32_t vita_thread_create(struct vita_threads *s, uint32_t entry, uint32_t stack);
uint32_t vita_thread_start(struct vita_threads *s, uint32_t id, uint32_t length, uint32_t args);
uint32_t vita_thread_start_callback(struct vita_threads *s, uint32_t id, uint32_t length, uint32_t args);
uint32_t vita_thread_delete(struct vita_threads *s, uint32_t id);
uint32_t vita_thread_join(struct vita_threads *s, uint32_t id, uint32_t status, uint32_t timeout, uint64_t now);
void vita_thread_exit(struct vita_threads *s, uint32_t status, uint64_t now, int remove);
void vita_thread_sleep(struct vita_threads *s, uint64_t wake);
void vita_threads_wake(struct vita_threads *s, uint64_t now);
// Returns zero when every live guest thread is waiting, or -1 on an interpreter error.
int vita_threads_schedule(struct vita_threads *s, uint32_t *pc, int rotate);
