// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_mutex.h"
#include "guest_memory.h"
#include <limits.h>

_Static_assert(sizeof(struct vita_lock_work) == 32, "SceKernelLwMutexWork ABI");
static const uint32_t bad_address = 0x80020006u, bad_count = 0x8002000fu;
static const uint32_t unknown_id = 0x80028181u, not_owned = 0x80028186u;
static const unsigned recursive = 2;

uint32_t vita_mutex_create(struct vita_mutex_table *table, uc_engine *cpu, uint32_t *next_id,
                           uint32_t thread, uint32_t address, uint32_t attributes, int32_t initial)
{
    if (!address) return bad_address;
    if (attributes & ~(recursive | 0x2000u)) return 0x8002000eu;
    if (initial < 0 || (initial > 1 && !(attributes & recursive))) return bad_count;
    struct vita_lwmutex *slot = NULL;
    for (size_t i = 0; i < sizeof(table->entries)/sizeof(table->entries[0]); ++i) {
        struct vita_lwmutex *m = &table->entries[i];
        if (m->address == address) return 0x80020005u;
        if (!m->address && !slot) slot = m;
    }
    if (!slot) return 0x8002710bu;
    struct vita_lock_work w = {initial ? thread : 0, 0, (uint32_t)initial, attributes, *next_id, {0}};
    if (uc_mem_write(cpu, address, &w, sizeof(w)) != UC_ERR_OK) return bad_address;
    *slot = (struct vita_lwmutex){address, (*next_id)++};
    return 0;
}

static uint32_t change_lock(struct vita_lock_work *w, uint32_t thread, int32_t count,
                            enum vita_mutex_op op, int *would_block, uint32_t base)
{
    if (count <= 0 || (count > 1 && !(w->attributes & recursive))) return bad_count;
    if (op == vita_unlock) {
        if (w->owner != thread) return base + 6;
        if ((uint32_t)count > w->count) return base + 4;
        w->count -= (uint32_t)count;
        if (!w->count) w->owner = 0;
    } else {
        if (w->owner && w->owner != thread) {
            *would_block = op != vita_try_lock;
            return base + 5;
        }
        if (w->owner == thread && !(w->attributes & recursive)) return base + 2;
        if (w->count > INT_MAX || (uint32_t)count > INT_MAX - w->count) return base + 3;
        w->owner = thread;
        w->count += (uint32_t)count;
    }
    return 0;
}

uint32_t vita_mutex_change(struct vita_mutex_table *table, uc_engine *cpu, uint32_t thread,
                           uint32_t address, int32_t count, enum vita_mutex_op op, int *would_block)
{
    struct vita_lock_work w;
    if (!address || uc_mem_read(cpu, address, &w, sizeof(w)) != UC_ERR_OK) return bad_address;
    struct vita_lwmutex *slot = NULL;
    for (size_t i = 0; i < sizeof(table->entries)/sizeof(table->entries[0]); ++i) {
        if (table->entries[i].address == address && table->entries[i].id == w.uid) { slot = &table->entries[i]; break; }
    }
    if (!slot) return op == vita_unlock && !w.owner ? not_owned : unknown_id;
    if (op == vita_delete) w = (struct vita_lock_work){.uid = UINT32_MAX};
    else {
        uint32_t status = change_lock(&w, thread, count, op, would_block, 0x80028180u);
        if (status) return status;
    }
    if (uc_mem_write(cpu, address, &w, sizeof(w)) != UC_ERR_OK) return bad_address;
    if (op == vita_delete) *slot = (struct vita_lwmutex){0};
    return 0;
}

struct cond_work { uint32_t uid, mutex_uid, reserved[2]; };
uint32_t vita_cond_create(struct vita_mutex_table *table, uc_engine *cpu, uint32_t *next_id,
                          uint32_t address, uint32_t attributes, uint32_t mutex_address)
{
    if (!address || !mutex_address) return bad_address;
    if (attributes & ~0x2000u) return 0x8002000eu;
    struct vita_lock_work mutex;
    if (uc_mem_read(cpu, mutex_address, &mutex, sizeof(mutex)) != UC_ERR_OK) return bad_address;
    unsigned n = sizeof(table->entries)/sizeof(table->entries[0]), i = 0;
    while (i < n && (table->entries[i].address != mutex_address || table->entries[i].id != mutex.uid)) ++i;
    if (i == n) return unknown_id;
    struct vita_lwmutex *slot = NULL;
    for (i = 0; i < sizeof(table->conditions)/sizeof(table->conditions[0]); ++i) {
        struct vita_lwmutex *entry = &table->conditions[i];
        if (entry->address == address) return 0x80020005u;
        if (!entry->address && !slot) slot = entry;
    }
    if (!slot) return 0x8002710bu;
    struct cond_work cond = {.uid = *next_id, .mutex_uid = mutex.uid};
    if (uc_mem_write(cpu, address, &cond, sizeof(cond)) != UC_ERR_OK) return bad_address;
    *slot = (struct vita_lwmutex){address, (*next_id)++};
    return 0;
}

uint32_t vita_cond_action(struct vita_mutex_table *table, uc_engine *cpu, uint32_t address, int remove)
{
    struct cond_work work;
    if (!address || uc_mem_read(cpu, address, &work, sizeof(work)) != UC_ERR_OK) return bad_address;
    for (unsigned i = 0; i < sizeof(table->conditions)/sizeof(table->conditions[0]); ++i) {
        struct vita_lwmutex *entry = &table->conditions[i];
        if (entry->address != address || entry->id != work.uid) continue;
        if (remove) {
            work = (struct cond_work){.uid = UINT32_MAX};
            if (uc_mem_write(cpu, address, &work, sizeof(work)) != UC_ERR_OK) return bad_address;
            *entry = (struct vita_lwmutex){0};
        }
        return 0;
    }
    return 0x800281c1u;
}

static void change_waiter_count(uc_engine *cpu, uint32_t address, int add)
{
    struct vita_lock_work w;
    if (uc_mem_read(cpu, address, &w, sizeof(w)) != UC_ERR_OK || w.uid == UINT32_MAX) return;
    if (add) ++w.waiters;
    else if (w.waiters) --w.waiters;
    uc_mem_write(cpu, (uint64_t)address + offsetof(struct vita_lock_work, waiters), &w.waiters, sizeof(w.waiters));
}

static void stop_timer(struct vita_sync_wait *w, uc_engine *cpu, uint64_t now)
{
    if (!w->timeout_ptr) return;
    uint32_t left = w->deadline > now ? (uint32_t)(w->deadline - now) : 0;
    if (uc_mem_write(cpu, w->timeout_ptr, &left, sizeof(left)) != UC_ERR_OK) w->result = bad_address;
    w->timeout_ptr = 0;
    w->deadline = UINT64_MAX;
}

static void complete(struct vita_sync_wait *w, struct vita_task *t, uc_engine *cpu, uint64_t now)
{
    stop_timer(w, cpu, now);
    t->state = task_ready; t->set_result = 1; t->result = w->result;
    *w = (struct vita_sync_wait){0};
}

static void reacquire(struct vita_sync_wait *w, uc_engine *cpu, uint64_t now)
{
    stop_timer(w, cpu, now);
    w->cond = 0;
    if (!w->kernel) change_waiter_count(cpu, w->mutex, 1);
}

uint32_t vita_mutex_wait(struct vita_mutex_table *table, struct vita_threads *s, uint32_t owner,
                         uint32_t address, uint32_t timeout, int32_t count, int condition, uint64_t now)
{
    uint32_t duration = 0, mutex = address;
    if (timeout && uc_mem_read(s->cpu, timeout, &duration, sizeof(duration)) != UC_ERR_OK) return bad_address;
    if (condition) {
        uint32_t error = vita_cond_action(table, s->cpu, address, 0);
        if (error) return error;
        struct cond_work c;
        if (uc_mem_read(s->cpu, address, &c, sizeof(c)) != UC_ERR_OK) return bad_address;
        mutex = 0;
        for (unsigned i = 0; i < sizeof(table->entries)/sizeof(table->entries[0]); ++i)
            if (table->entries[i].id == c.mutex_uid) { mutex = table->entries[i].address; break; }
        if (!mutex) return unknown_id;
        int blocked = 0;
        error = vita_mutex_change(table, s->cpu, owner, mutex, 1, vita_unlock, &blocked);
        if (error) return error;
    } else if (timeout && !duration) return 0x80028005;
    else change_waiter_count(s->cpu, mutex, 1);
    s->tasks[s->active].state = task_sync;
    table->waits[s->active] = (struct vita_sync_wait){.owner = owner, .mutex = mutex, .cond = condition ? address : 0,
        .count = count, .timeout_ptr = timeout, .deadline = timeout ? now + duration : UINT64_MAX, .order = ++table->next_order};
    return 0;
}

static void signal_waiters(struct vita_mutex_table *table, struct vita_threads *s, uint32_t address,
                           int all, int remove, uint32_t only, uint64_t now, int kernel)
{
    unsigned oldest = vita_task_limit;
    for (unsigned i = 0; i < vita_task_limit; ++i) {
        struct vita_sync_wait *w = &table->waits[i];
        if (w->kernel != kernel || w->cond != address || (only && w->owner != only)) continue;
        if (remove) { w->result = kernel ? 0x800281a4u : 0x800281c3u; complete(w, &s->tasks[i], s->cpu, now); }
        else if (all) reacquire(w, s->cpu, now);
        else if (oldest == vita_task_limit || w->order < table->waits[oldest].order) oldest = i;
    }
    if (oldest < vita_task_limit) reacquire(&table->waits[oldest], s->cpu, now);
}

uint32_t vita_cond_signal(struct vita_mutex_table *table, struct vita_threads *s, uint32_t address,
                          int all, int remove, uint32_t only, uint64_t now)
{
    uint32_t error = vita_cond_action(table, s->cpu, address, remove);
    if (error) return error;
    signal_waiters(table, s, address, all, remove, only, now, 0);
    return 0;
}


static struct vita_lock_work *kernel_mutex(struct vita_mutex_table *table, uint32_t uid)
{
    for (size_t i = 0; i < sizeof(table->kernel_locks) / sizeof(*table->kernel_locks); ++i)
        if (table->kernel_locks[i].uid == uid) return &table->kernel_locks[i];
    return NULL;
}

static struct vita_kernel_cond *kernel_cond(struct vita_mutex_table *table, uint32_t uid)
{
    for (size_t i = 0; i < sizeof(table->kernel_conditions) / sizeof(*table->kernel_conditions); ++i)
        if (table->kernel_conditions[i].uid == uid) return &table->kernel_conditions[i];
    return NULL;
}

uint32_t vita_kernel_sync(struct vita_mutex_table *table, struct vita_threads *s, uint32_t *next_id,
                          uint32_t owner, uint32_t nid, uint32_t a, uint32_t b, uint32_t c, uint64_t now)
{
    const uint32_t unknown_mutex = 0x80028141u, unknown_cond = 0x800281a1u;
    if (nid == 0xed53334a || nid == 0x50572fda) {
        char name[256];
        if (a && !vita_read_string(s->cpu, a, name, sizeof(name))) return bad_address;
        if (nid == 0xed53334a) {
            if (b & ~(recursive | 0x2000u)) return 0x8002000eu;
            if ((int32_t)c < 0 || (c > 1 && !(b & recursive))) return bad_count;
            struct vita_lock_work *lock = kernel_mutex(table, 0);
            if (!lock) return 0x8002710bu;
            *lock = (struct vita_lock_work){.uid = (*next_id)++, .owner = c ? owner : 0, .attributes = b, .count = c};
            return lock->uid;
        }
        if (b & ~0x2000u) return 0x8002000eu;
        if (!c || !kernel_mutex(table, c)) return unknown_mutex;
        struct vita_kernel_cond *cond = kernel_cond(table, 0);
        if (!cond) return 0x8002710bu;
        *cond = (struct vita_kernel_cond){.uid = (*next_id)++, .mutex = c};
        return cond->uid;
    }
    int condition = nid == 0xc88d44ad || nid == 0x4ce42ce2;
    if (nid == 0x879e6ebd || nid == 0x6ed2e2dc || nid == 0xc2e7ac22 || nid == 0x1269f4ec || condition) {
        struct vita_kernel_cond *cond = a ? kernel_cond(table, a) : NULL;
        if (!cond) return unknown_cond;
        if (!condition) {
            int remove = nid == 0x879e6ebd;
            signal_waiters(table, s, a, nid == 0xc2e7ac22, remove, nid == 0x1269f4ec ? b : 0, now, 1);
            if (remove) *cond = (struct vita_kernel_cond){0};
            vita_mutex_poll(table, s, now);
            return 0;
        }
    }
    uint32_t uid = condition ? kernel_cond(table, a)->mutex : a;
    struct vita_lock_work *lock = uid ? kernel_mutex(table, uid) : NULL;
    if (!lock) return unknown_mutex;
    if (nid == 0x03e23af6) return 0; // Closing a reference leaves the creating UID valid.
    if (nid == 0xcb78710d) {
        *lock = (struct vita_lock_work){0};
        for (unsigned i = 0; i < vita_task_limit; ++i) {
            struct vita_sync_wait *w = &table->waits[i];
            if (w->kernel && w->mutex == uid) {
                w->result = w->cond ? 0x800281a2u : 0x80028006u;
                complete(w, &s->tasks[i], s->cpu, now);
            }
        }
        return 0;
    }
    int blocked = 0;
    int32_t count = condition ? (int32_t)lock->count : (int32_t)b;
    uint32_t timeout = condition ? b : c, duration = 0;
    if (condition) {
        if (lock->owner != owner) return 0x80028146u;
    } else {
        enum vita_mutex_op op = nid == 0x1a372ec8 ? vita_unlock : nid == 0x72fc1f54 ? vita_try_lock : vita_lock;
        uint32_t status = change_lock(lock, owner, count, op, &blocked, 0x80028140u);
        if (!blocked) {
            if (!status && op == vita_unlock) vita_mutex_poll(table, s, now);
            return status;
        }
    }
    if (timeout && uc_mem_read(s->cpu, timeout, &duration, sizeof(duration)) != UC_ERR_OK) return bad_address;
    if (!condition && timeout && !duration) return 0x80028005u;
    if (condition) {
        lock->owner = 0;
        lock->count = 0;
    }
    s->tasks[s->active].state = task_sync;
    table->waits[s->active] = (struct vita_sync_wait){.owner = owner, .mutex = uid, .cond = condition ? a : 0,
        .kernel = 1, .count = count, .timeout_ptr = timeout, .deadline = timeout ? now + duration : UINT64_MAX,
        .order = ++table->next_order};
    vita_mutex_poll(table, s, now);
    return 0;
}

static struct vita_event_flag *flag_for(struct vita_mutex_table *t, uint32_t id)
{
    for (unsigned i=0;i<sizeof(t->flags)/sizeof(*t->flags);++i)
        if (t->flags[i].id==id) return &t->flags[i];
    return NULL;
}

uint32_t vita_flag_create(struct vita_mutex_table *t, uint32_t *next_id, uint32_t attributes, uint32_t initial)
{
    struct vita_event_flag *f=flag_for(t,0);
    if (!f) return 0x8002710b;
    *f=(struct vita_event_flag){(*next_id)++,attributes,initial};
    return f->id;
}

static uint32_t poll_flag(struct vita_mutex_table *table, uc_engine *cpu, const struct vita_sync_wait *w)
{
    struct vita_event_flag *f=flag_for(table,w->event);
    if (!f) return 0x80028006;
    const uint32_t match=f->bits & w->bits;
    if ((w->mode&1) ? !match : match!=w->bits) return 0x800280e3;
    if (w->output && uc_mem_write(cpu,w->output,&f->bits,4)!=UC_ERR_OK) return bad_address;
    if (w->mode & 2) f->bits=0;
    else if (w->mode & 4) f->bits &= ~w->bits;
    return 0;
}

uint32_t vita_flag_wait(struct vita_mutex_table *t, struct vita_threads *s, uint32_t id, uint32_t bits, uint32_t mode,
                        uint32_t output, uint32_t timeout, uint64_t now, int poll)
{
    if (!id || !flag_for(t,id)) return 0x800280e1;
    if (!bits || (mode&~7u) || (mode&6u)==6u) return 0x80020005;
    if (output && !vita_guest_access(s->cpu,output,4,UC_PROT_WRITE)) return bad_address;
    uint32_t usec=0;
    if (timeout && (!vita_guest_access(s->cpu,timeout,4,UC_PROT_READ|UC_PROT_WRITE) ||
        uc_mem_read(s->cpu,timeout,&usec,4)!=UC_ERR_OK)) return bad_address;
    struct vita_sync_wait w={.event=id,.bits=bits,.mode=mode,.output=output,.timeout_ptr=timeout,
                             .deadline=timeout?now+usec:UINT64_MAX};
    uint32_t r=poll_flag(t,s->cpu,&w);
    if (r!=0x800280e3 || poll) return r;
    if (timeout && !usec) return 0x80028005;
    if (!(flag_for(t,id)->attributes & 0x1000))
        for (unsigned i=0;i<vita_task_limit;++i) if (t->waits[i].event==id) return 0x800280e2;
    w.order=++t->next_order;
    t->waits[s->active]=w;
    s->tasks[s->active].state=task_sync;
    return 0;
}

uint32_t vita_flag_signal(struct vita_mutex_table *t, struct vita_threads *s, uint32_t id, uint32_t value, int operation, uint64_t now)
{
    struct vita_event_flag *f=flag_for(t,id);
    if (!id || !f) return 0x800280e1;
    if (operation==2) *f=(struct vita_event_flag){0};
    else if (operation==1) f->bits &= value;
    else f->bits |= value;
    vita_mutex_poll(t,s,now);
    return 0;
}
void vita_mutex_poll(struct vita_mutex_table *table, struct vita_threads *s, uint64_t now)
{
    // Each guest wait gets one attempt in arrival order, including after a condition signal.
    uint64_t last = 0;
    for (;;) {
        unsigned selected = vita_task_limit;
        for (unsigned i = 0; i < vita_task_limit; ++i) {
            struct vita_sync_wait *w = &table->waits[i];
            if (w->order > last && (selected == vita_task_limit || w->order < table->waits[selected].order)) selected = i;
        }
        if (selected == vita_task_limit) break;
        struct vita_sync_wait *w = &table->waits[selected];
        last = w->order;
        if (w->event) {
            uint32_t r=poll_flag(table,s->cpu,w);
            if (r==0x800280e3 && w->deadline>now) continue;
            w->result=r==0x800280e3 ? 0x80028005 : r;
            complete(w,&s->tasks[selected],s->cpu,now);
            continue;
        }
        if (w->deadline <= now) {
            w->result = 0x80028005;
            if (w->cond) reacquire(w, s->cpu, now);
            else {
                if (!w->kernel) change_waiter_count(s->cpu, w->mutex, 0);
                complete(w, &s->tasks[selected], s->cpu, now);
                continue;
            }
        }
        if (w->cond) continue;
        int blocked = 0;
        uint32_t r;
        if (w->kernel) {
            struct vita_lock_work *lock = kernel_mutex(table, w->mutex);
            r = lock ? change_lock(lock, w->owner, w->count, vita_lock, &blocked, 0x80028140u) : 0x80028006u;
        } else r = vita_mutex_change(table, s->cpu, w->owner, w->mutex, w->count, vita_lock, &blocked);
        if (blocked) continue;
        if (r) w->result = r == unknown_id ? 0x800281c2 : r;
        if (!w->kernel) change_waiter_count(s->cpu, w->mutex, 0);
        complete(w, &s->tasks[selected], s->cpu, now);
    }
}
