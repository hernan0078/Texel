// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_threads.h"
#include <stdlib.h>

enum { main_stack = 0x100000, stack_stride = 0x400000 };
static const uint32_t bad_address = 0x80020006, no_memory = 0x8002710b, invalid_argument = 0x80020005;
static const uint32_t unknown_thread = 0x80028021, not_dormant = 0x80028028, timeout_error = 0x80028005;
static uint32_t stack_top(unsigned i) { return 0x70100000u - i * stack_stride; }
static uint32_t tls_base(const struct vita_threads *s, unsigned i) { return 0x60000000u + (uint32_t)(s->tls_pages * i); }
static void put(uc_engine *cpu, int reg, uint32_t value) { uc_reg_write(cpu, reg, &value); }

int vita_map_stack(struct vita_threads *s, uint32_t id, uint32_t requested)
{
    unsigned i = 0;
    while (i < vita_stack_limit && s->stacks[i].size) ++i;
    if (i == vita_stack_limit || !requested || requested > stack_stride - 4096) return -1;
    uint32_t size = (requested + 4095) & ~4095u;
    uint32_t top = stack_top(i), base = top - size, tls = tls_base(s, i);
    if (size + s->tls_pages > s->limit - *s->used) return -1;
    if (uc_mem_map(s->cpu, tls, s->tls_pages, UC_PROT_READ | UC_PROT_WRITE) != UC_ERR_OK) return -1;
    // vita_start_cpu already maps the main thread's stack.
    if (i && uc_mem_map(s->cpu, base, size, UC_PROT_READ | UC_PROT_WRITE) != UC_ERR_OK) {
        uc_mem_unmap(s->cpu, tls, s->tls_pages);
        return -1;
    }
    s->stacks[i] = (struct vita_stack){.base = base, .size = size};
    *s->used += size + s->tls_pages;
    uint32_t header[10] = {0x10001, id, base, top, 0, 0, 0, 0, 0x10000100, 0x70000};
    if (uc_mem_write(s->cpu, tls, header, sizeof(header)) != UC_ERR_OK) goto failure;
    uint8_t chunk[4096];
    for (uint32_t at = 0; at < s->process->tls_file;) {
        uint32_t count = s->process->tls_file - at;
        if (count > sizeof(chunk)) count = sizeof(chunk);
        if (!s->process->tls || uc_mem_read(s->cpu, (uint64_t)s->process->tls + at, chunk, count) != UC_ERR_OK ||
            uc_mem_write(s->cpu, (uint64_t)tls + vita_kernel_tls_size + at, chunk, count) != UC_ERR_OK) goto failure;
        at += count;
    }
    return (int)i;
failure:
    vita_unmap_stack(s, i);
    return -1;
}

void vita_unmap_stack(struct vita_threads *s, unsigned i)
{
    struct vita_stack *stack = &s->stacks[i];
    uc_mem_unmap(s->cpu, tls_base(s, i), s->tls_pages);
    if (i) uc_mem_unmap(s->cpu, stack->base, stack->size);
    *s->used -= stack->size + s->tls_pages;
    *stack = (struct vita_stack){0};
}

void vita_enter_stack(struct vita_threads *s, unsigned i)
{
    put(s->cpu, UC_ARM_REG_C13_C0_3, tls_base(s, i) + vita_kernel_tls_size);
    put(s->cpu, UC_ARM_REG_SP, stack_top(i) - 16);
}

int vita_threads_init(struct vita_threads *s, uc_engine *cpu, const struct vita_image *process,
                      size_t *used, size_t limit, uint32_t *next_id)
{
    s->cpu = cpu; s->process = process; s->used = used; s->limit = limit; s->next_id = next_id;
    uint64_t pages = ((uint64_t)vita_kernel_tls_size + process->tls_size + 4095) & ~UINT64_C(4095);
    if (process->tls_file > process->tls_size || 0x60000000u + vita_stack_limit * pages > stack_top(vita_stack_limit)) return 0;
    s->tls_pages = (size_t)pages;
    if (uc_context_alloc(cpu, &s->initial) != UC_ERR_OK || uc_context_save(cpu, s->initial) != UC_ERR_OK ||
        vita_map_stack(s, 0x20001, main_stack) != 0) return 0;
    s->tasks[0] = (struct vita_task){.state = task_ready, .id = 0x20001, .entry = process->entry};
    s->running = 1;
    vita_enter_stack(s, 0);
    return 1;
}

void vita_threads_close(struct vita_threads *s)
{
    for (unsigned i = 0; i < vita_task_limit; ++i) if (s->tasks[i].context) uc_context_free(s->tasks[i].context);
    if (s->initial) uc_context_free(s->initial);
}

static struct vita_task *lookup(struct vita_threads *s, uint32_t id)
{
    for (unsigned i = 0; i < vita_task_limit; ++i)
        if (s->tasks[i].state != task_free && s->tasks[i].id == id) return &s->tasks[i];
    return NULL;
}

uint32_t vita_thread_create(struct vita_threads *s, uint32_t entry, uint32_t stack)
{
    if (!entry) return bad_address;
    if (!stack || stack > stack_stride - 4096) return 0x80028024;
    for (unsigned i = 1; i < vita_task_limit; ++i) {
        if (s->tasks[i].state != task_free) continue;
        int mem = vita_map_stack(s, *s->next_id, stack);
        if (mem < 0) return no_memory;
        s->tasks[i] = (struct vita_task){.state = task_dormant, .id = (*s->next_id)++, .memory = (unsigned)mem,
            .entry = entry, .status = 0x80028027};
        return s->tasks[i].id;
    }
    return no_memory;
}

uint32_t vita_thread_start(struct vita_threads *s, uint32_t id, uint32_t length, uint32_t args)
{
    struct vita_task *t = lookup(s, id);
    if (!t) return unknown_thread;
    if (t->state != task_dormant && t->state != task_exited) return not_dormant;
    if (length > s->stacks[t->memory].size) return invalid_argument;
    if (!args) length = 0;
    uint32_t dest = length ? stack_top(t->memory) - ((length + 15) & ~15u) : 0;
    if (length) {
        if ((uint64_t)args + length > UINT64_C(0x100000000)) return bad_address;
        // Copy through a private buffer so overlapping guest ranges have memcpy-from-caller semantics.
        void *copy = malloc(length);
        if (!copy) return no_memory;
        int ok = uc_mem_read(s->cpu, args, copy, length) == UC_ERR_OK && uc_mem_write(s->cpu, dest, copy, length) == UC_ERR_OK;
        free(copy);
        if (!ok) return bad_address;
    }
    t->state = task_ready; t->fresh = 1; t->callback=0; t->set_result = 0; t->arg_size = length; t->args = dest;
    ++s->running;
    return 0;
}

uint32_t vita_thread_start_callback(struct vita_threads *s, uint32_t id, uint32_t length, uint32_t args)
{
    uint32_t result = vita_thread_start(s,id,length,args);
    if (!result) lookup(s,id)->callback=1;
    return result;
}

uint32_t vita_thread_delete(struct vita_threads *s, uint32_t id)
{
    struct vita_task *t = lookup(s, id);
    if (!t) return unknown_thread;
    if (t->state != task_dormant && t->state != task_exited) return not_dormant;
    // The initial stack is reserved for the lifetime of the process.
    if (t->memory) vita_unmap_stack(s, t->memory);
    if (t->context) uc_context_free(t->context);
    *t = (struct vita_task){0};
    return 0;
}

static uint32_t write_word(struct vita_threads *s, uint32_t addr, uint32_t value)
{
    return !addr || uc_mem_write(s->cpu, addr, &value, sizeof(value)) == UC_ERR_OK ? 0 : bad_address;
}

uint32_t vita_thread_join(struct vita_threads *s, uint32_t id, uint32_t status, uint32_t timeout, uint64_t now)
{
    struct vita_task *self = &s->tasks[s->active], *t = lookup(s, id);
    if (!t) return unknown_thread;
    if (self == t) return 0x80028022;
    if (t->state == task_dormant || t->state == task_exited) return write_word(s, status, t->status);
    uint32_t time = 0;
    if (timeout && uc_mem_read(s->cpu, timeout, &time, sizeof(time)) != UC_ERR_OK) return bad_address;
    if (timeout && !time) return timeout_error;
    self->state = task_joining; self->target = id; self->status_ptr = status; self->timeout_ptr = timeout;
    self->wake = timeout ? now + time : UINT64_MAX;
    return 0;
}

static void finish_join(struct vita_threads *s, struct vita_task *t, uint32_t status, uint32_t result, uint64_t now)
{
    if (!result) result = write_word(s, t->status_ptr, status);
    if (t->timeout_ptr) {
        uint32_t remaining = t->wake > now ? (uint32_t)(t->wake - now) : 0;
        if (write_word(s, t->timeout_ptr, remaining)) result = bad_address;
    }
    t->state = task_ready; t->set_result = 1; t->result = result;
}

void vita_thread_exit(struct vita_threads *s, uint32_t status, uint64_t now, int remove)
{
    struct vita_task *self = &s->tasks[s->active];
    self->state = task_exited; self->status = status; --s->running;
    for (unsigned i = 0; i < vita_task_limit; ++i) {
        struct vita_task *t = &s->tasks[i];
        if (t->state == task_joining && t->target == self->id) finish_join(s, t, status, 0, now);
    }
    if (remove) vita_thread_delete(s, self->id);
}

void vita_thread_sleep(struct vita_threads *s, uint64_t wake)
{
    struct vita_task *t = &s->tasks[s->active];
    t->state = task_sleeping; t->wake = wake;
}

void vita_threads_wake(struct vita_threads *s, uint64_t now)
{
    for (unsigned i = 0; i < vita_task_limit; ++i) {
        struct vita_task *t = &s->tasks[i];
        if (t->state == task_sleeping && t->wake <= now) t->state = task_ready;
        else if (t->state == task_joining && t->wake <= now) finish_join(s, t, 0, timeout_error, now);
    }
}

static int save_registers(struct vita_threads *s, struct vita_task *t, uint32_t pc)
{
    t->pc = pc;
    return (t->context || uc_context_alloc(s->cpu, &t->context) == UC_ERR_OK) &&
           uc_reg_read(s->cpu, UC_ARM_REG_C13_C0_3, &t->tls) == UC_ERR_OK &&
           uc_context_save(s->cpu, t->context) == UC_ERR_OK;
}

int vita_threads_schedule(struct vita_threads *s, uint32_t *pc, int rotate)
{
    struct vita_task *previous = &s->tasks[s->active];
    unsigned next = s->active;
    if (rotate || previous->state != task_ready) {
        for (unsigned n = 1; n <= vita_task_limit; ++n) {
            next = (s->active + n) % vita_task_limit;
            if (s->tasks[next].state == task_ready) break;
        }
    }
    struct vita_task *t = &s->tasks[next];
    if (t->state != task_ready) return 0;
    if (next != s->active || t->fresh) {
        if (next != s->active && (previous->state == task_ready || previous->state == task_sleeping || previous->state == task_joining || previous->state == task_sync)) {
            if (!save_registers(s, previous, *pc)) return -1;
        }
        s->active = next;
        if (t->fresh) {
            if (uc_context_restore(s->cpu, s->initial) != UC_ERR_OK) return -1;
            for (int r = UC_ARM_REG_R2; r <= UC_ARM_REG_R12; ++r) put(s->cpu, r, 0xdeadbeef);
            vita_enter_stack(s, t->memory);
            put(s->cpu, UC_ARM_REG_SP, t->args ? t->args : stack_top(t->memory));
            put(s->cpu, UC_ARM_REG_R0, t->callback ? t->args : t->arg_size);
            put(s->cpu, UC_ARM_REG_R1, t->callback ? 0 : t->args);
            *pc = t->entry; t->fresh = 0;
        } else {
            if (!t->context || uc_context_restore(s->cpu, t->context) != UC_ERR_OK) return -1;
            put(s->cpu, UC_ARM_REG_C13_C0_3, t->tls);
            *pc = t->pc;
        }
    }
    if (t->set_result) { put(s->cpu, UC_ARM_REG_R0, t->result); t->set_result = 0; }
    return 1;
}
