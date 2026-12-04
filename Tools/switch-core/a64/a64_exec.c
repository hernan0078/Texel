#include "a64_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#define A64_NEXT() do { A64_PROF_OP(op + 1); A64_MUSTTAIL return (op + 1)->handler(s, op + 1); } while (0)

// ---- Page table & slow memory path ----
static inline uint64_t a64_read_pte(const A64State *s, uint64_t page) {
    const uint64_t *table = s->page_table;
    if (s->leaf_bits) {
        uintptr_t leaf = __atomic_load_n((const uintptr_t *)table + (page >> s->leaf_bits), __ATOMIC_ACQUIRE);
        if (!leaf) return 0;
        table = (const uint64_t *)leaf;
        page &= (UINT64_C(1) << s->leaf_bits) - 1u;
    }
    return __atomic_load_n(table + page, __ATOMIC_ACQUIRE);
}

static bool a64_resolve_page(A64State *s, uint64_t va, bool write, bool exec, uintptr_t *host_page_out, bool *cacheable_out) {
    uint64_t page = va >> 12;
    A64_PROF_COUNT(g_a64_prof_resolves);
    if (page >= s->page_count) {
        s->fault_addr = va;
        s->error = 6; // UC_ERR_READ_UNMAPPED / WRITE_UNMAPPED
        return false;
    }
    uint64_t pte = a64_read_pte(s, page);
    uint64_t tags = pte >> 62;
    if (!exec && (tags & (write ? 3u : 1u))) {
        if (!s->track || !s->track(s->owner, va & ~4095ULL, write ? 1 : 0)) {
            s->fault_addr = va;
            s->error = write ? 7 : 6;
            return false;
        }
        pte = a64_read_pte(s, page);
        tags = pte >> 62;
    }
    uintptr_t host = (uintptr_t)(pte & UINT64_C(0x0000ffffffffffff));
    if (!host) {
        s->fault_addr = va;
        s->error = exec ? 8 : (write ? 7 : 6);
        return false;
    }
#ifdef A64_PROFILE
    if (__builtin_expect(s->rec != NULL, 0)) a64_prof_touch_page(s, va, host);
#endif
    *host_page_out = host;
    *cacheable_out = ((tags & (write ? 3u : 1u)) == 0u);
    return true;
}

#ifdef A64_PROFILE
// Host page behind a guest address, without tracking callbacks (0 when unmapped). For the slice recorder.
uintptr_t a64_peek_host_page(const A64State *s, uint64_t va) {
    uint64_t page = va >> 12;
    if (page >= s->page_count) return 0;
    return (uintptr_t)(a64_read_pte(s, page) & UINT64_C(0x0000ffffffffffff));
}
#endif

bool a64_fetch_insn(A64State *s, uint64_t pc, uint32_t *out) {
    if (pc & 3u) {
        s->fault_addr = pc;
        s->error = 8;
        return false;
    }
    uintptr_t host_page = 0;
    bool cacheable = false;
    if (!a64_resolve_page(s, pc, false, true, &host_page, &cacheable)) return false;
    memcpy(out, (const void *)(host_page + (pc & 4095u)), 4);
    return true;
}

// Diagnostic read watch (nx_cpu_watch): reads of one guest range are never cached in the TLB, and the first read of
// each 512-byte piece is printed. Used to see which parts of the HID shared memory a game reads. Off unless set.
uint64_t g_a64_watch_va;
uint64_t g_a64_watch_size;
static uint8_t g_a64_watch_seen[4096];

static void a64_watch_note(uint64_t va, unsigned size) {
    uint64_t offset = va - g_a64_watch_va;
    uint64_t piece = offset >> 9;
    if (piece >= sizeof(g_a64_watch_seen) || g_a64_watch_seen[piece]) return;
    g_a64_watch_seen[piece] = 1;
    fprintf(stderr, "a64 watch: first read of +0x%llx (piece 0x%llx, %u bytes)\n", (unsigned long long)offset,
            (unsigned long long)(piece << 9), size);
}

bool a64_read_slow(A64State *s, uint64_t va, void *out, unsigned size) {
    uint8_t *dst = (uint8_t *)out;
    unsigned off = (unsigned)(va & 4095u);
    if (off + size <= 4096u) {
        uintptr_t hp = 0;
        bool cacheable = false;
        if (!a64_resolve_page(s, va, false, false, &hp, &cacheable)) return false;
        if (__builtin_expect(va - g_a64_watch_va < g_a64_watch_size, 0)) {
            a64_watch_note(va, size);
            cacheable = false;
        }
        if (cacheable) {
            A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
            e->tag = va & ~4095ULL;
            e->host = hp - (uintptr_t)(va & ~4095ULL);
        }
        memcpy(dst, (const void *)(hp + off), size);
        return true;
    }
    // Cross-page access
    unsigned first = 4096u - off;
    return a64_read_slow(s, va, dst, first) && a64_read_slow(s, va + first, dst + first, size - first);
}

bool a64_write_slow(A64State *s, uint64_t va, const void *val, unsigned size) {
    const uint8_t *src = (const uint8_t *)val;
    unsigned off = (unsigned)(va & 4095u);
    if (off + size <= 4096u) {
        uintptr_t hp = 0;
        bool cacheable = false;
        if (!a64_resolve_page(s, va, true, false, &hp, &cacheable)) return false;
        if (cacheable) {
            A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
            e->tag = va & ~4095ULL;
            e->host = hp - (uintptr_t)(va & ~4095ULL);
        }
        memcpy((void *)(hp + off), src, size);
        return true;
    }
    unsigned first = 4096u - off;
    return a64_write_slow(s, va, src, first) && a64_write_slow(s, va + first, src + first, size - first);
}

bool a64_translate_atomic(A64State *s, uint64_t va, bool write, void **host_out) {
    A64TlbEntry *tbl = write ? s->tlb_w : s->tlb_r;
    A64TlbEntry *e = &tbl[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == (va & ~4095ULL), 1)) {
        *host_out = (void *)(uintptr_t)(va + e->host);
        return true;
    }
    uintptr_t hp = 0;
    bool cacheable = false;
    if (!a64_resolve_page(s, va, write, false, &hp, &cacheable)) return false;
    if (__builtin_expect(!write && va - g_a64_watch_va < g_a64_watch_size, 0)) {
        a64_watch_note(va, 0);
        cacheable = false;
    }
    if (cacheable) {
        e->tag = va & ~4095ULL;
        e->host = hp - (uintptr_t)(va & ~4095ULL);
    }
    *host_out = (void *)(hp + (va & 4095u));
    return true;
}

// ---- Fallback histogram (for data-driven NEON prioritization) ----
#define A64_FB_SLOTS 256u
typedef struct {
    uint32_t key;
    uint32_t sample;
    uint64_t count;
} A64FbSlot;
static A64FbSlot g_fb_hist[A64_FB_SLOTS];
static uint64_t g_fb_total;
static uint64_t g_native_insns;

void a64_record_fallback(uint32_t insn) {
    __atomic_fetch_add(&g_fb_total, 1u, __ATOMIC_RELAXED);
    // Group by major opcode bits (31:21 and 15:10) so similar encodings cluster cleanly
    uint32_t key = insn & 0xFFE0FC00u;
    uint32_t h = (key * 2654435761u) >> 24;
    for (uint32_t i = 0; i < 16u; i++) {
        uint32_t idx = (h + i) & (A64_FB_SLOTS - 1u);
        uint32_t cur = __atomic_load_n(&g_fb_hist[idx].key, __ATOMIC_RELAXED);
        if (cur == key) {
            __atomic_fetch_add(&g_fb_hist[idx].count, 1u, __ATOMIC_RELAXED);
            return;
        }
        if (cur == 0u && __atomic_compare_exchange_n(&g_fb_hist[idx].key, &cur, key, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
            __atomic_store_n(&g_fb_hist[idx].sample, insn, __ATOMIC_RELAXED);
            __atomic_fetch_add(&g_fb_hist[idx].count, 1u, __ATOMIC_RELAXED);
            return;
        }
    }
}

int a64_format_stats(char *buf, int cap) {
    if (!buf || cap <= 0) return 0;
    uint64_t nat = __atomic_load_n(&g_native_insns, __ATOMIC_RELAXED);
    uint64_t fb = __atomic_load_n(&g_fb_total, __ATOMIC_RELAXED);
    double pct = (nat > 0) ? (100.0 * (double)fb / (double)nat) : 0.0;
    int pos = snprintf(buf, (size_t)cap, "A64 insns=%.1fM fb=%llu(%.2f%%)",
                       (double)nat / 1e6, (unsigned long long)fb, pct);
    if (fb == 0 || pos >= cap) return pos;
    // Top 16 fallback encodings
    enum { TOP = 16 };
    uint32_t best_idx[TOP];
    int nb = 0;
    for (uint32_t i = 0; i < A64_FB_SLOTS; i++) {
        uint64_t c = __atomic_load_n(&g_fb_hist[i].count, __ATOMIC_RELAXED);
        if (c == 0) continue;
        int ins = nb;
        while (ins > 0 && c > __atomic_load_n(&g_fb_hist[best_idx[ins - 1]].count, __ATOMIC_RELAXED)) ins--;
        if (ins < TOP) {
            if (nb < TOP) nb++;
            for (int j = nb - 1; j > ins; j--) best_idx[j] = best_idx[j - 1];
            best_idx[ins] = i;
        }
    }
    if (nb > 0 && pos < cap) pos += snprintf(buf + pos, (size_t)(cap - pos), " top=[");
    for (int k = 0; k < nb && pos < cap; k++) {
        uint32_t idx = best_idx[k];
        uint32_t samp = __atomic_load_n(&g_fb_hist[idx].sample, __ATOMIC_RELAXED);
        uint64_t cnt = __atomic_load_n(&g_fb_hist[idx].count, __ATOMIC_RELAXED);
        pos += snprintf(buf + pos, (size_t)(cap - pos), "%s%08X:%llu",
                        k ? "," : "", samp, (unsigned long long)cnt);
    }
    if (nb > 0 && pos < cap) pos += snprintf(buf + pos, (size_t)(cap - pos), "]");
    return pos;
}

// Guest instructions run by the direct engine so far, in all threads (added at the end of each slice).
uint64_t a64_native_insns(void) {
    return __atomic_load_n(&g_native_insns, __ATOMIC_RELAXED);
}

void a64_dump_fallback_stats(void) {
    char buf[512];
    if (a64_format_stats(buf, sizeof(buf)) > 0) fprintf(stderr, "%s\n", buf);
}

// ---- Lifecycle ----
uint32_t g_a64_memory_epoch;
uint32_t g_a64_attention;

// What empty branch-target entries point at: a block at PC 1, which is not an instruction address. A guest that does
// jump to 1 lands in this handler, which hands that PC to a64_run's loop like any other miss (and faults there).
static void a64_op_empty_block(A64State *s, const A64Op *op) {
    s->pc = op[-1].imm;
}
static const A64Op g_a64_empty_block[2] = { { .imm = 1u }, { .handler = a64_op_empty_block } };

void a64_btb_flush(A64State *s) {
    for (uint32_t i = 0; i < A64_BTB_SIZE; i++) s->btb[i] = &g_a64_empty_block[1];
}

// The fault report's block trail costs a store per block, so it is only recorded in builds with -DA64_TRAIL_BLOCKS.
#ifdef A64_TRAIL_BLOCKS
#define A64_TRAIL(s, pc) ((s)->trail[(s)->trail_pos++ & 63u] = (pc))
#else
#define A64_TRAIL(s, pc) ((void)0)
#endif

// Diagnostic builds (-DA64_DIAG): a ring of the thread's recent events for the fault report, one-line notes in the same
// file when an invariant breaks, and a check that each block entered was decoded for the PC it is entered for.
#ifdef A64_DIAG
#include <stdarg.h>
#include <time.h>
#undef A64_TRAIL
#define A64_TRAIL(s, pc) ((void)0)
#define A64_EVENT(s, kind, pc_, info_) do { \
    uint32_t _ei = (s)->ev_pos++ & (A64_DIAG_EVENTS - 1u); \
    (s)->ev[_ei].pc = (pc_); \
    (s)->ev[_ei].info = ((uint64_t)(kind) << 56) | ((uint64_t)(info_) & UINT64_C(0x00FFFFFFFFFFFFFF)); \
} while (0)
void a64_diag_log(const char *fmt, ...) {
    const char *home = getenv("HOME");
    if (!home) return;
    char path[1024];
    snprintf(path, sizeof(path), "%s/Library/Application Support/Switch/Logs/a64-fault.txt", home);
    FILE *f = fopen(path, "a");
    if (!f) return;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    fprintf(f, "--- diag %lld.%03ld thread %p: ", (long long)ts.tv_sec, ts.tv_nsec / 1000000, (void *)pthread_self());
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fprintf(f, "\n");
    fclose(f);
}
// ops: the first record of the block that was about to be entered for npc. Its header (ops[-1]) names the PC and the
// cache epoch it was decoded for.
static __attribute__((noinline)) void a64_diag_guard(A64State *s, const A64Op *ops, uint64_t npc, const char *where) {
    // Snapshot first: the record may be changing under us.
    uint64_t hdr_pc = ops[-1].imm, hdr_epoch = ops[-1].imm2;
    uint32_t count = ops[-1].aux;
    A64_EVENT(s, A64_EV_GUARD, npc, hdr_pc);
    char tail[1400];
    int pos = 0;
    static const char kinds[] = "?LBSFRIMXGK";
    for (uint32_t i = 24u; i > 0u && pos < (int)sizeof(tail) - 40; i--) {
        uint32_t at = (s->ev_pos - i) & (A64_DIAG_EVENTS - 1u);
        uint32_t kind = (uint32_t)(s->ev[at].info >> 56);
        if (kind) pos += snprintf(tail + pos, sizeof(tail) - (size_t)pos, " %c%llx", kinds[kind < sizeof(kinds) - 1u ? kind : 0u],
                                  (unsigned long long)s->ev[at].pc);
    }
    tail[pos] = 0;
    a64_diag_log("GUARD %s: wanted pc 0x%llx, records %p at check: header pc 0x%llx epoch %llu count %u; now: header pc "
                 "0x%llx epoch %llu; thread cache_epoch %u, cache epoch %u; last events:%s", where, (unsigned long long)npc,
                 (const void *)ops, (unsigned long long)hdr_pc, (unsigned long long)hdr_epoch, count,
                 (unsigned long long)ops[-1].imm, (unsigned long long)ops[-1].imm2, s->cache_epoch,
                 a64_cache_epoch(s->cache), tail);
}
#else
#define A64_EVENT(s, kind, pc, info) ((void)0)
#endif

// Drops this thread's TLB entries without touching the exclusive monitor (an LDXR/STXR pair in flight stays valid).
void a64_tlb_invalidate(A64State *s) {
    A64_EVENT(s, A64_EV_MEMORY, s->pc, s->memory_epoch);
    for (uint32_t i = 0; i < A64_TLB_SIZE; i++) {
        s->tlb_r[i].tag = 1u;
        s->tlb_w[i].tag = 1u;
    }
}

// The log of guest memory changes: the change that created epoch e is in slot e % A64_MEM_LOG_SIZE. Writers take
// the lock; readers don't (a64_memory_sync).
#define A64_MEM_LOG_SIZE 256u
static pthread_mutex_t g_mem_log_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_mem_log[A64_MEM_LOG_SIZE][2];

void a64_memory_changed(uint64_t first_page, uint64_t page_count) {
    pthread_mutex_lock(&g_mem_log_lock);
    uint32_t epoch = __atomic_load_n(&g_a64_memory_epoch, __ATOMIC_SEQ_CST) + 1u;
    // The slot first, then the epoch that points at it.
    __atomic_store_n(&g_mem_log[epoch % A64_MEM_LOG_SIZE][0], first_page, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_mem_log[epoch % A64_MEM_LOG_SIZE][1], page_count, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_a64_memory_epoch, epoch, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&g_mem_log_lock);
    __atomic_fetch_add(&g_a64_attention, 1u, __ATOMIC_SEQ_CST); // what running threads check at each block
}

// Drops the read and write entries of the pages in [first, first + count). The exclusive monitor is left alone,
// as in a64_tlb_invalidate.
static void a64_tlb_drop_range(A64State *s, uint64_t first, uint64_t count) {
    if (count <= A64_TLB_SIZE / 8u) { // one probe per page and table
        for (uint64_t page = first; page != first + count; page++) {
            uint64_t tag = page << 12;
            A64TlbEntry *r = &s->tlb_r[page & A64_TLB_MASK], *w = &s->tlb_w[page & A64_TLB_MASK];
            if (r->tag == tag) r->tag = 1u;
            if (w->tag == tag) w->tag = 1u;
        }
        return;
    }
    for (uint32_t i = 0; i < A64_TLB_SIZE; i++) { // a large range: look at every entry
        if ((s->tlb_r[i].tag >> 12) - first < count) s->tlb_r[i].tag = 1u;
        if ((s->tlb_w[i].tag >> 12) - first < count) s->tlb_w[i].tag = 1u;
    }
}

// Brings this thread's TLB up to memory epoch `epoch` (a value it has just loaded): drops the entries of every
// range logged after the epoch it last saw.
void a64_memory_sync(A64State *s, uint32_t epoch) {
    A64_EVENT(s, A64_EV_MEMORY, s->pc, s->memory_epoch);
    uint32_t seen = s->memory_epoch;
    bool all = epoch - seen >= A64_MEM_LOG_SIZE / 2u;
    for (uint32_t e = seen + 1u; !all && e != epoch + 1u; e++) {
        uint64_t first = __atomic_load_n(&g_mem_log[e % A64_MEM_LOG_SIZE][0], __ATOMIC_SEQ_CST);
        uint64_t count = __atomic_load_n(&g_mem_log[e % A64_MEM_LOG_SIZE][1], __ATOMIC_SEQ_CST);
        if (count >= (UINT64_C(1) << 40)) all = true; // "everything", or nothing a guest could map
        else a64_tlb_drop_range(s, first, count);
    }
    // A slot read above belongs to the epoch asked for unless a writer has reused it since, and a writer only
    // reuses the slot of epoch e for epoch e + A64_MEM_LOG_SIZE, after epoch e + A64_MEM_LOG_SIZE - 1 was published.
    // So if the epoch now is still closer than that to the oldest epoch read, every slot read was the right one.
    if (!all && __atomic_load_n(&g_a64_memory_epoch, __ATOMIC_SEQ_CST) - seen >= A64_MEM_LOG_SIZE - 1u) all = true;
    if (all) {
        for (uint32_t i = 0; i < A64_TLB_SIZE; i++) {
            s->tlb_r[i].tag = 1u;
            s->tlb_w[i].tag = 1u;
        }
    }
    s->memory_epoch = epoch;
}

void a64_tlb_flush(A64State *s) {
    for (uint32_t i = 0; i < A64_TLB_SIZE; i++) {
        s->tlb_r[i].tag = 1u;
        s->tlb_w[i].tag = 1u;
    }
    s->excl_size = 0;
}

void a64_state_init(A64State *s, const uint64_t *page_table, uint64_t page_count, unsigned leaf_bits,
                    void *owner, a64_track_fn track, a64_counter_fn counter,
                    a64_fallback_fn fallback, void *fallback_opaque) {
    memset(s, 0, sizeof(*s));
    s->page_table = page_table;
    s->page_count = page_count;
    s->leaf_bits = leaf_bits;
    s->owner = owner;
    s->track = track;
    s->counter = counter;
    s->fallback = fallback;
    s->fallback_opaque = fallback_opaque;
    s->cache = a64_cache_acquire(page_table, page_count, leaf_bits);
    a64_btb_flush(s);
#ifdef A64_PROFILE
    if (s->cache) {
        s->prof_ops = s->cache->ops;
        s->prof_exec = s->cache->prof_exec;
        s->prof_taken = s->cache->prof_taken;
    }
#endif
    a64_tlb_flush(s);
}

void a64_state_destroy(A64State *s) {
    if (s->cache) {
        a64_cache_release(s->cache);
        s->cache = NULL;
    }
}

// ---- Dispatch & Block Execution ----
// Appends a report of a guest CPU fault to Library/Application Support/Switch/Logs/a64-fault.txt: registers, the
// thread's last 64 block entry PCs and the guest code at the fault and at the newest blocks, for offline disassembly.
static void a64_write_fault_report(A64State *s) {
    const char *home = getenv("HOME");
    if (!home) return;
    char path[1024];
    snprintf(path, sizeof(path), "%s/Library/Application Support/Switch/Logs/a64-fault.txt", home);
    FILE *f = fopen(path, "a");
    if (!f) return;
    int32_t error = s->error;
    uint64_t fault = s->fault_addr, pc = s->pc;
    fprintf(f, "=== fault error=%d pc=0x%llx addr=0x%llx nzcv=0x%x sp=0x%llx tpidr=0x%llx\n", error,
            (unsigned long long)pc, (unsigned long long)fault, s->nzcv, (unsigned long long)s->x[A64_REG_SP],
            (unsigned long long)s->tpidr_el0);
    for (int i = 0; i < 31; i++) fprintf(f, "x%d=0x%llx%s", i, (unsigned long long)s->x[i], (i % 4 == 3) ? "\n" : " ");
    fprintf(f, "\ntrail (oldest first):");
    for (uint32_t i = 0; i < 64u; i++) {
        uint64_t t = s->trail[(s->trail_pos + i) & 63u];
        if (t) fprintf(f, " 0x%llx", (unsigned long long)t);
    }
    fprintf(f, "\n");
    uint64_t starts[40];
    int n = 0;
    starts[n++] = (pc & ~3ull) - 64u;
    for (uint32_t i = 0; i < 9u; i++) {
        uint64_t t = s->trail[(s->trail_pos - 1u - i) & 63u];
        if (t) starts[n++] = t;
    }
#ifdef A64_DIAG
    // Oldest first. L = block from the slice loop, B = block through the branch-target table, K = block through a link,
    // S = SVC, F = Unicorn fallback (insn), R = slice start (cache epoch), I = interrupt, M = TLBs dropped,
    // X = slice end (trap, error), G = guard.
    fprintf(f, "x31=0x%llx cache_epoch=%u cache=%u memory_epoch=%u\nevents:", (unsigned long long)s->x[A64_REG_XZR_R],
            s->cache_epoch, a64_cache_epoch(s->cache), s->memory_epoch);
    static const char kinds[] = "?LBSFRIMXGK";
    for (uint32_t i = 0; i < A64_DIAG_EVENTS; i++) {
        uint32_t at = (s->ev_pos + i) & (A64_DIAG_EVENTS - 1u);
        uint32_t kind = (uint32_t)(s->ev[at].info >> 56);
        if (!kind) continue;
        uint64_t info = s->ev[at].info & UINT64_C(0x00FFFFFFFFFFFFFF);
        if (kind == A64_EV_LOOKUP || kind == A64_EV_BTB || kind == A64_EV_LINK) fprintf(f, " %c%llx", kinds[kind], (unsigned long long)s->ev[at].pc);
        else fprintf(f, " %c%llx:%llx", kinds[kind < sizeof(kinds) - 1u ? kind : 0u], (unsigned long long)s->ev[at].pc,
                     (unsigned long long)info);
    }
    fprintf(f, "\n");
    starts[n++] = (s->x[30] & ~3ull) - 96u;
    for (uint32_t i = 0; i < A64_DIAG_EVENTS && n < 40; i++) {
        uint32_t at = (s->ev_pos - 1u - i) & (A64_DIAG_EVENTS - 1u);
        uint32_t kind = (uint32_t)(s->ev[at].info >> 56);
        if (kind != A64_EV_LOOKUP && kind != A64_EV_BTB && kind != A64_EV_LINK) continue;
        bool seen = false;
        for (int k = 0; k < n; k++) if (starts[k] == s->ev[at].pc) seen = true;
        if (!seen) starts[n++] = s->ev[at].pc;
    }
#endif
    for (int k = 0; k < n; k++) {
        fprintf(f, "code 0x%llx:", (unsigned long long)starts[k]);
        for (int i = 0; i < 40; i++) {
            uint32_t insn = 0;
            if (!a64_fetch_insn(s, starts[k] + 4u * (uint64_t)i, &insn)) break;
            fprintf(f, " %08x", insn);
        }
        fprintf(f, "\n");
    }
    fclose(f);
    s->error = error; s->fault_addr = fault; s->pc = pc;
}

int a64_run(A64State *s, uint64_t pc, uint32_t limit, uint32_t *trap, uint64_t *fault) {
    s->pc = pc;
    s->trap = 0;
    s->error = 0;
    s->fault_addr = 0;
    s->x[A64_REG_XZR_R] = 0;

    if (limit == 1u) {
        // Exact single-instruction step
        uint32_t insn = 0;
        if (!a64_fetch_insn(s, pc, &insn)) {
            *trap = s->trap;
            *fault = s->fault_addr;
            return s->error;
        }
        A64Op seq[2];
        bool ended = false;
        a64_decode_single(pc, insn, &seq[0], &ended);
        // The next record: ordinary instructions and conditional branches that aren't taken continue into it.
        memset(&seq[1], 0, sizeof(A64Op));
        seq[1].handler = a64_op_block_end;
        seq[1].imm = pc + 4u;
        s->budget = 0;
        s->single_step = 1;
        seq[0].handler(s, &seq[0]);
        s->single_step = 0;
        *trap = s->trap;
        *fault = s->fault_addr;
        return s->error;
    }

    s->single_step = 0;
    // Test switch TEXEL_A64_SLICE: instructions per slice (the TLB and block cache are refreshed between slices).
    static int32_t slice = 0;
    if (__builtin_expect(slice == 0, 0)) {
        const char *env = getenv("TEXEL_A64_SLICE");
        int32_t v = env ? (int32_t)atoi(env) : 0;
        slice = (v >= 64 && v <= 32768) ? v : 32768;
    }
    int32_t start_budget = (limit == 0u || (limit > 1u && limit < 32768u)) ? slice : (int32_t)limit;
    if (s->test_budget != 0) { // nx_cpu_run_for
        start_budget = s->test_budget;
        s->test_budget = 0;
    }
    s->budget = start_budget;
#ifdef A64_DIAG
    if (__atomic_exchange_n(&s->in_run, 1u, __ATOMIC_ACQ_REL) != 0u)
        a64_diag_log("RUN: a second host thread entered this CPU at pc 0x%llx while %p runs it", (unsigned long long)pc, s->run_thread);
    s->run_thread = (void *)pthread_self();
    A64_EVENT(s, A64_EV_RUN, pc, s->cache_epoch);
#endif
#ifdef A64_PROFILE
    a64_prof_slice_begin(s);
#endif
    a64_cache_enter_read(s->cache);
    while (s->budget > 0 && s->trap == 0 && s->error == 0) {
        // The attention counter first (ordered load), then what it stands for: whoever bumped it set the interrupt
        // flag or the memory epoch before, so a thread that has seen the new counter sees those too.
        s->attention_seen = __atomic_load_n(&g_a64_attention, __ATOMIC_SEQ_CST);
        if (__builtin_expect(__atomic_load_n(&s->interrupt_requested, __ATOMIC_ACQUIRE) != 0u, 0)) {
            __atomic_store_n(&s->interrupt_requested, 0u, __ATOMIC_RELEASE);
            A64_PROF_COUNT(g_a64_prof_interrupts);
            A64_EVENT(s, A64_EV_INTERRUPT, s->pc, 0);
            break;
        }
        a64_check_memory_epoch(s);
        A64_PROF_COUNT(g_a64_prof_lookups);
        A64Block *b = a64_cache_lookup_or_decode(s, s->pc);
        A64_TRAIL(s, s->pc);
        if (!b) break;
#ifdef A64_DIAG
        if (b->start_pc != s->pc || b->ops[-1].imm != s->pc || (uint32_t)b->ops[-1].imm2 != s->cache_epoch)
            a64_diag_guard(s, b->ops, s->pc, "lookup");
        A64_EVENT(s, A64_EV_LOOKUP, s->pc, 0);
#endif
        s->btb[A64_BTB_INDEX(s->pc)] = b->ops;
        s->budget -= (int32_t)b->insn_count;
        A64_PROF_OP(&b->ops[0]);
        A64_PROF_BLOCK(s->pc);
        b->ops[0].handler(s, &b->ops[0]);
    }
    a64_cache_exit_read(s->cache);
#ifdef A64_DIAG
    A64_EVENT(s, A64_EV_EXIT, s->pc, ((uint64_t)s->trap << 32) | (uint32_t)s->error);
    if (s->x[A64_REG_XZR_R] != 0u)
        a64_diag_log("XZR: the zero register holds 0x%llx at the end of a slice, pc 0x%llx", (unsigned long long)s->x[A64_REG_XZR_R], (unsigned long long)s->pc);
    __atomic_store_n(&s->in_run, 0u, __ATOMIC_RELEASE);
#endif
    if (s->error != 0) a64_write_fault_report(s);
    int32_t ran = start_budget - s->budget;
#ifdef A64_PROFILE
    a64_prof_slice_end(s, ran);
#endif
    if (ran > 0) __atomic_fetch_add(&g_native_insns, (uint64_t)ran, __ATOMIC_RELAXED);
    *trap = s->trap;
    *fault = s->fault_addr;
    return s->error;
}

// Diagnostic builds check every block entered through the table or a link: its header must name the PC it is
// entered for and the thread's cache epoch. A failure means a stale pointer was followed (see a64_cache_sync_epoch).
#ifdef A64_DIAG
#define A64_GUARD_CHECK(nt, npc, left, where, kind) do { \
    if (__builtin_expect((nt)[-1].imm != (npc) || (uint32_t)(nt)[-1].imm2 != s->cache_epoch, 0)) { \
        a64_diag_guard(s, nt, npc, where); \
        s->budget = (left); \
        s->pc = (npc); \
        return; \
    } \
    A64_EVENT(s, kind, npc, 0); \
} while (0)
#else
#define A64_GUARD_CHECK(nt, npc, left, where, kind) ((void)0)
#endif

// Block-to-block jump: one table load, then the target block's header (its PC and length) and first record, which
// sit next to each other. Anything else goes back to a64_run's loop, which looks the block up, takes interrupts and
// drops the TLB after a guest memory change:
//   - the slice's instruction budget ran out;
//   - the target isn't the table's block for that index;
//   - g_a64_attention moved (an interrupt was requested for some thread, or guest memory mappings changed).
// With no ordinary call here, the handlers that end a block need no stack frame.
// The table is emptied whenever the thread meets a new cache epoch (a64_cache_sync_epoch), before any handler runs
// again, so an entry never points at a record that a reset has handed out again. The budget is tested first: a
// single step (budget 0) runs a handler without that check, and must not even read through an entry.
// refund: instructions of the current block that were charged to the budget when the block was entered but won't
// run, because a conditional branch in the middle of the block is taken.
#define A64_JUMP_NEXT_AFTER(target_pc, refund) do { \
    uint64_t _npc = (target_pc); \
    int32_t _budget = s->budget + (int32_t)(refund); \
    const A64Op *_nt = s->btb[A64_BTB_INDEX(_npc)]; \
    if (__builtin_expect(_budget > 0 && _nt[-1].imm == _npc && \
                         __atomic_load_n(&g_a64_attention, __ATOMIC_RELAXED) == s->attention_seen, 1)) { \
        A64_GUARD_CHECK(_nt, _npc, _budget, "table", A64_EV_BTB); \
        s->budget = _budget - (int32_t)_nt[-1].aux; \
        A64_TRAIL(s, _npc); \
        A64_PROF_OP(_nt); \
        A64_PROF_BLOCK(_npc); \
        A64_MUSTTAIL return _nt->handler(s, _nt); \
    } \
    s->budget = _budget; \
    s->pc = _npc; \
    return; \
} while (0)
#define A64_JUMP_NEXT(target_pc) A64_JUMP_NEXT_AFTER(target_pc, 0)

// Jump to a fixed target (B, BL, a taken conditional branch, the end of a block that stops without a branch).
// imm = target PC; imm2 = link: the target block's first record once this record has jumped there, else 0.
// A linked jump needs no table lookup and no compare, and touches only this record and the target's.
//
// Links live in the block cache and die with it: records are only reused after a cache reset, which waits until no
// thread is running blocks, and a new record starts unlinked. A link is only ever set to the block the table holds
// for that PC in the current cache epoch, and several threads setting it store the same value.
#define A64_JUMP_LINKED(refund) do { \
    int32_t _budget = s->budget + (int32_t)(refund); \
    const A64Op *_nt = (const A64Op *)(uintptr_t)__atomic_load_n(&op->imm2, __ATOMIC_RELAXED); \
    if (__builtin_expect(_nt == NULL, 0)) { \
        _nt = s->btb[A64_BTB_INDEX(op->imm)]; \
        if (_budget <= 0 || _nt[-1].imm != op->imm) { \
            s->budget = _budget; \
            s->pc = op->imm; \
            return; \
        } \
        __atomic_store_n((uint64_t *)(uintptr_t)&op->imm2, (uint64_t)(uintptr_t)_nt, __ATOMIC_RELEASE); \
    } \
    if (__builtin_expect(_budget > 0 && __atomic_load_n(&g_a64_attention, __ATOMIC_RELAXED) == s->attention_seen, 1)) { \
        A64_GUARD_CHECK(_nt, op->imm, _budget, "link", A64_EV_LINK); \
        s->budget = _budget - (int32_t)_nt[-1].aux; \
        A64_TRAIL(s, op->imm); \
        A64_PROF_OP(_nt); \
        A64_PROF_BLOCK(op->imm); \
        A64_MUSTTAIL return _nt->handler(s, _nt); \
    } \
    s->budget = _budget; \
    s->pc = op->imm; \
    return; \
} while (0)

// Conditional branch. A block doesn't end at one: if the branch isn't taken, execution continues with the next
// record of the same block, like any other instruction (about half of Hollow Knight's conditional branches). If it
// is taken, the block is left early. imm = target; the top byte of aux = the block's instructions after this one
// (A64_AUX_EXIT_SHIFT, filled in by a64_cache_lookup_or_decode), which go back to the budget.
#define A64_BRANCH_IF(c) do { \
    bool _taken = (c); \
    A64_PROF_TAKEN(op, _taken); \
    if (_taken) A64_JUMP_LINKED(op->aux >> A64_AUX_EXIT_SHIFT); \
    A64_NEXT(); \
} while (0)

// ---- Control & Block-End Handlers ----
void a64_op_nop(A64State *s, const A64Op *op) {
    A64_NEXT();
}

void a64_op_block_end(A64State *s, const A64Op *op) {
    A64_JUMP_LINKED(0);
}

void a64_op_b(A64State *s, const A64Op *op) {
    A64_JUMP_LINKED(0);
}

// aux = the return address minus the target (imm2 is the link).
void a64_op_bl(A64State *s, const A64Op *op) {
    s->x[30] = op->imm + (uint64_t)(int64_t)(int32_t)op->aux;
    A64_JUMP_LINKED(0);
}

void a64_op_br(A64State *s, const A64Op *op) {
    A64_JUMP_NEXT(s->x[op->rn]);
}

void a64_op_blr(A64State *s, const A64Op *op) {
    uint64_t target = s->x[op->rn]; // read BEFORE writing X30 (handles BLR X30!)
    s->x[30] = op->imm2;
    A64_JUMP_NEXT(target);
}

void a64_op_ret(A64State *s, const A64Op *op) {
    A64_JUMP_NEXT(s->x[op->rn]);
}

void a64_op_b_cond(A64State *s, const A64Op *op) {
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->ra));
}

void a64_op_cbz64(A64State *s, const A64Op *op) {
    A64_BRANCH_IF((s->x[op->rn] == 0u));
}

void a64_op_cbnz64(A64State *s, const A64Op *op) {
    A64_BRANCH_IF((s->x[op->rn] != 0u));
}

void a64_op_cbz32(A64State *s, const A64Op *op) {
    A64_BRANCH_IF(((uint32_t)s->x[op->rn] == 0u));
}

void a64_op_cbnz32(A64State *s, const A64Op *op) {
    A64_BRANCH_IF(((uint32_t)s->x[op->rn] != 0u));
}

void a64_op_tbz(A64State *s, const A64Op *op) {
    A64_BRANCH_IF((((s->x[op->rn] >> (op->aux & 63u)) & 1u) == 0u));
}

void a64_op_tbnz(A64State *s, const A64Op *op) {
    A64_BRANCH_IF((((s->x[op->rn] >> (op->aux & 63u)) & 1u) != 0u));
}

void a64_op_svc(A64State *s, const A64Op *op) {
    s->pc = op->imm;
    s->trap = 2u;
    A64_EVENT(s, A64_EV_SVC, op->imm - 4u, 0);
}

void a64_op_fallback(A64State *s, const A64Op *op) {
    s->pc = op->imm2;
    a64_record_fallback(op->aux);
#ifdef A64_PROFILE
    a64_prof_poison(s);
#endif
    A64_EVENT(s, A64_EV_FALLBACK, op->imm2, op->aux);
    if (!s->fallback) {
        s->error = 10; // UC_ERR_INSN_INVALID
        return;
    }
    int err = s->fallback(s, op->aux);
    if (err != 0) s->error = err;
}

// ---- Moves ----
void a64_op_movi64(A64State *s, const A64Op *op) {
    s->x[op->rd] = op->imm;
    A64_NEXT();
}

void a64_op_movk64(A64State *s, const A64Op *op) {
    s->x[op->rd] = (s->x[op->rd] & op->imm2) | op->imm;
    A64_NEXT();
}

void a64_op_movk32(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)((s->x[op->rd] & op->imm2) | op->imm);
    A64_NEXT();
}

void a64_op_mov_reg64(A64State *s, const A64Op *op) {
    s->x[op->rd] = s->x[op->rn];
    A64_NEXT();
}

void a64_op_mov_reg32(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)s->x[op->rn];
    A64_NEXT();
}

// ---- Arithmetic Immediate ----
void a64_op_add64_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = s->x[op->rn] + op->imm;
    A64_NEXT();
}
void a64_op_adds64_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_adds64(s->x[op->rn], op->imm, &s->nzcv);
    A64_NEXT();
}
void a64_op_sub64_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = s->x[op->rn] - op->imm;
    A64_NEXT();
}
void a64_op_subs64_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_subs64(s->x[op->rn], op->imm, &s->nzcv);
    A64_NEXT();
}
void a64_op_add32_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] + (uint32_t)op->imm);
    A64_NEXT();
}
void a64_op_adds32_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_adds32((uint32_t)s->x[op->rn], (uint32_t)op->imm, &s->nzcv);
    A64_NEXT();
}
void a64_op_sub32_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] - (uint32_t)op->imm);
    A64_NEXT();
}
void a64_op_subs32_imm(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_subs32((uint32_t)s->x[op->rn], (uint32_t)op->imm, &s->nzcv);
    A64_NEXT();
}

// ---- Arithmetic Shifted Register ----
static inline uint64_t a64_shift64_val(uint64_t v, uint32_t stype, uint32_t amt) {
    if (amt == 0u) return v;
    switch (stype) {
    case 0u: return v << amt;
    case 1u: return v >> amt;
    case 2u: return (uint64_t)((int64_t)v >> amt);
    default: return a64_ror64(v, amt);
    }
}
static inline uint32_t a64_shift32_val(uint32_t v, uint32_t stype, uint32_t amt) {
    if (amt == 0u) return v;
    switch (stype) {
    case 0u: return v << amt;
    case 1u: return v >> amt;
    case 2u: return (uint32_t)((int32_t)v >> amt);
    default: return a64_ror32(v, amt);
    }
}

void a64_op_add64_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = s->x[op->rn] + a64_shift64_val(s->x[op->rm], op->ra, op->aux);
    A64_NEXT();
}
void a64_op_adds64_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_adds64(s->x[op->rn], a64_shift64_val(s->x[op->rm], op->ra, op->aux), &s->nzcv);
    A64_NEXT();
}
void a64_op_sub64_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = s->x[op->rn] - a64_shift64_val(s->x[op->rm], op->ra, op->aux);
    A64_NEXT();
}
void a64_op_subs64_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_subs64(s->x[op->rn], a64_shift64_val(s->x[op->rm], op->ra, op->aux), &s->nzcv);
    A64_NEXT();
}
void a64_op_add32_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] + a64_shift32_val((uint32_t)s->x[op->rm], op->ra, op->aux));
    A64_NEXT();
}
void a64_op_adds32_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_adds32((uint32_t)s->x[op->rn], a64_shift32_val((uint32_t)s->x[op->rm], op->ra, op->aux), &s->nzcv);
    A64_NEXT();
}
void a64_op_sub32_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] - a64_shift32_val((uint32_t)s->x[op->rm], op->ra, op->aux));
    A64_NEXT();
}
void a64_op_subs32_reg(A64State *s, const A64Op *op) {
    s->x[op->rd] = a64_subs32((uint32_t)s->x[op->rn], a64_shift32_val((uint32_t)s->x[op->rm], op->ra, op->aux), &s->nzcv);
    A64_NEXT();
}

// Fused CMP + B.cond (see a64_fuse_compare_branch in a64_decode.c): sets NZCV exactly as the compare does, then
// branches, saving one handler dispatch. rd = condition, imm = taken target; aux holds the compare's immediate or
// shift amount below the exit count in its top byte.
void a64_op_cmp64_imm_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs64(s->x[op->rn], (uint64_t)(op->aux & 0xFFFFFFu), &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}
void a64_op_cmp32_imm_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs32((uint32_t)s->x[op->rn], op->aux & 0xFFFFFFu, &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}
void a64_op_cmp64_reg_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs64(s->x[op->rn], a64_shift64_val(s->x[op->rm], op->ra, op->aux & 63u), &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}
void a64_op_cmp32_reg_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs32((uint32_t)s->x[op->rn], a64_shift32_val((uint32_t)s->x[op->rm], op->ra, op->aux & 63u), &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}

static inline uint64_t a64_extend_val(uint64_t v, uint32_t option, uint32_t shift) {
    uint64_t r;
    switch (option) {
    case 0u: r = (uint8_t)v; break;
    case 1u: r = (uint16_t)v; break;
    case 2u: r = (uint32_t)v; break;
    case 3u: r = v; break;
    case 4u: r = (uint64_t)(int64_t)(int8_t)v; break;
    case 5u: r = (uint64_t)(int64_t)(int16_t)v; break;
    case 6u: r = (uint64_t)(int64_t)(int32_t)v; break;
    default: r = v; break;
    }
    return r << shift;
}

void a64_op_addsub64_ext(A64State *s, const A64Op *op) {
    uint64_t a = s->x[op->rn];
    uint64_t b = a64_extend_val(s->x[op->rm], op->ra & 7u, op->aux);
    bool is_sub = (op->ra & 16u) != 0u;
    bool S = (op->ra & 8u) != 0u;
    if (is_sub) s->x[op->rd] = S ? a64_subs64(a, b, &s->nzcv) : (a - b);
    else        s->x[op->rd] = S ? a64_adds64(a, b, &s->nzcv) : (a + b);
    A64_NEXT();
}

void a64_op_addsub32_ext(A64State *s, const A64Op *op) {
    uint32_t a = (uint32_t)s->x[op->rn];
    uint32_t b = (uint32_t)a64_extend_val(s->x[op->rm], op->ra & 7u, op->aux);
    bool is_sub = (op->ra & 16u) != 0u;
    bool S = (op->ra & 8u) != 0u;
    if (is_sub) s->x[op->rd] = S ? a64_subs32(a, b, &s->nzcv) : (uint32_t)(a - b);
    else        s->x[op->rd] = S ? a64_adds32(a, b, &s->nzcv) : (uint32_t)(a + b);
    A64_NEXT();
}

void a64_op_adc_sbc(A64State *s, const A64Op *op) {
    bool is64 = (op->ra & 4u) != 0u;
    bool is_sub = (op->ra & 2u) != 0u;
    bool S = (op->ra & 1u) != 0u;
    uint32_t f = s->nzcv;
    if (is64) {
        uint64_t a = s->x[op->rn], b = s->x[op->rm];
        uint64_t r = is_sub ? a64_sbcs64(a, b, &f) : a64_adcs64(a, b, &f);
        s->x[op->rd] = r;
    } else {
        uint32_t a = (uint32_t)s->x[op->rn], b = (uint32_t)s->x[op->rm];
        uint32_t r = is_sub ? a64_sbcs32(a, b, &f) : a64_adcs32(a, b, &f);
        s->x[op->rd] = r;
    }
    if (S) s->nzcv = f;
    A64_NEXT();
}

// ---- Logical Immediate & Shifted Reg ----
void a64_op_and64_imm(A64State *s, const A64Op *op) { s->x[op->rd] = s->x[op->rn] & op->imm; A64_NEXT(); }
void a64_op_orr64_imm(A64State *s, const A64Op *op) { s->x[op->rd] = s->x[op->rn] | op->imm; A64_NEXT(); }
void a64_op_eor64_imm(A64State *s, const A64Op *op) { s->x[op->rd] = s->x[op->rn] ^ op->imm; A64_NEXT(); }
void a64_op_ands64_imm(A64State *s, const A64Op *op) {
    uint64_t r = s->x[op->rn] & op->imm;
    s->x[op->rd] = r;
    s->nzcv = a64_flags_nz64(r);
    A64_NEXT();
}
void a64_op_and32_imm(A64State *s, const A64Op *op) { s->x[op->rd] = (uint32_t)s->x[op->rn] & (uint32_t)op->imm; A64_NEXT(); }
void a64_op_orr32_imm(A64State *s, const A64Op *op) { s->x[op->rd] = (uint32_t)s->x[op->rn] | (uint32_t)op->imm; A64_NEXT(); }
void a64_op_eor32_imm(A64State *s, const A64Op *op) { s->x[op->rd] = (uint32_t)s->x[op->rn] ^ (uint32_t)op->imm; A64_NEXT(); }
void a64_op_ands32_imm(A64State *s, const A64Op *op) {
    uint32_t r = (uint32_t)s->x[op->rn] & (uint32_t)op->imm;
    s->x[op->rd] = r;
    s->nzcv = a64_flags_nz32(r);
    A64_NEXT();
}

void a64_op_logic64_reg(A64State *s, const A64Op *op) {
    uint64_t a = s->x[op->rn];
    uint64_t b = a64_shift64_val(s->x[op->rm], op->ra & 3u, op->aux);
    if (op->ra & 4u) b = ~b;
    uint32_t opc = op->ra >> 3;
    uint64_t r;
    switch (opc) {
    case 0u: r = a & b; break;
    case 1u: r = a | b; break;
    case 2u: r = a ^ b; break;
    default: r = a & b; s->nzcv = a64_flags_nz64(r); break;
    }
    s->x[op->rd] = r;
    A64_NEXT();
}

void a64_op_logic32_reg(A64State *s, const A64Op *op) {
    uint32_t a = (uint32_t)s->x[op->rn];
    uint32_t b = a64_shift32_val((uint32_t)s->x[op->rm], op->ra & 3u, op->aux);
    if (op->ra & 4u) b = ~b;
    uint32_t opc = op->ra >> 3;
    uint32_t r;
    switch (opc) {
    case 0u: r = a & b; break;
    case 1u: r = a | b; break;
    case 2u: r = a ^ b; break;
    default: r = a & b; s->nzcv = a64_flags_nz32(r); break;
    }
    s->x[op->rd] = r;
    A64_NEXT();
}

// ---- Shifts, Bitfield, Extract, Mul/Div, CSEL, CCMP, Bitops ----
void a64_op_shift64(A64State *s, const A64Op *op) {
    uint64_t a = s->x[op->rn];
    uint32_t amt = (uint32_t)s->x[op->rm] & 63u;
    uint64_t r;
    switch (op->ra) {
    case 0u: r = a << amt; break;
    case 1u: r = a >> amt; break;
    case 2u: r = (uint64_t)((int64_t)a >> amt); break;
    default: r = a64_ror64(a, amt); break;
    }
    s->x[op->rd] = r;
    A64_NEXT();
}

// CRC32B/H/W/X and CRC32CB/CH/CW/CX: the host's own instructions (every arm64 Apple CPU has them).
// ra = size (0 B, 1 H, 2 W, 3 X) | Castagnoli << 2.
#if defined(__aarch64__)
__attribute__((target("crc")))
void a64_op_crc32(A64State *s, const A64Op *op) {
    uint32_t acc = (uint32_t)s->x[op->rn], r;
    uint64_t v = s->x[op->rm];
    switch (op->ra) {
    case 0u: r = __builtin_arm_crc32b(acc, (uint8_t)v); break;
    case 1u: r = __builtin_arm_crc32h(acc, (uint16_t)v); break;
    case 2u: r = __builtin_arm_crc32w(acc, (uint32_t)v); break;
    case 3u: r = __builtin_arm_crc32d(acc, v); break;
    case 4u: r = __builtin_arm_crc32cb(acc, (uint8_t)v); break;
    case 5u: r = __builtin_arm_crc32ch(acc, (uint16_t)v); break;
    case 6u: r = __builtin_arm_crc32cw(acc, (uint32_t)v); break;
    default: r = __builtin_arm_crc32cd(acc, v); break;
    }
    s->x[op->rd] = r;
    A64_NEXT();
}
#else
void a64_op_crc32(A64State *s, const A64Op *op) {
    uint32_t acc = (uint32_t)s->x[op->rn], poly = (op->ra & 4u) ? 0x82F63B78u : 0xEDB88320u;
    uint64_t v = s->x[op->rm];
    for (uint32_t i = 0; i < (8u << (op->ra & 3u)); i++) {
        acc ^= (uint32_t)((v >> i) & 1u);
        acc = (acc >> 1) ^ ((acc & 1u) ? poly : 0u);
    }
    s->x[op->rd] = acc;
    A64_NEXT();
}
#endif

void a64_op_shift32(A64State *s, const A64Op *op) {
    uint32_t a = (uint32_t)s->x[op->rn];
    uint32_t amt = (uint32_t)s->x[op->rm] & 31u;
    uint32_t r;
    switch (op->ra) {
    case 0u: r = a << amt; break;
    case 1u: r = a >> amt; break;
    case 2u: r = (uint32_t)((int32_t)a >> amt); break;
    default: r = a64_ror32(a, amt); break;
    }
    s->x[op->rd] = r;
    A64_NEXT();
}

void a64_op_bfm64(A64State *s, const A64Op *op) {
    uint64_t src = s->x[op->rn];
    uint32_t immr = op->aux >> 8;
    uint32_t imms = op->aux & 63u;
    uint64_t wmask = op->imm;
    uint64_t tmask = op->imm2;
    uint64_t dst = (op->ra == 1u) ? s->x[op->rd] : 0u;
    uint64_t bot = (a64_ror64(src, immr) & wmask) | (dst & ~wmask);
    uint64_t top = (op->ra == 0u) ? (((src >> imms) & 1u) ? UINT64_MAX : 0u) : dst;
    s->x[op->rd] = (top & ~tmask) | (bot & tmask);
    A64_NEXT();
}

void a64_op_bfm32(A64State *s, const A64Op *op) {
    uint32_t src = (uint32_t)s->x[op->rn];
    uint32_t immr = op->aux >> 8;
    uint32_t imms = op->aux & 31u;
    uint32_t wmask = (uint32_t)op->imm;
    uint32_t tmask = (uint32_t)op->imm2;
    uint32_t dst = (op->ra == 1u) ? (uint32_t)s->x[op->rd] : 0u;
    uint32_t bot = (a64_ror32(src, immr) & wmask) | (dst & ~wmask);
    uint32_t top = (op->ra == 0u) ? (((src >> imms) & 1u) ? 0xFFFFFFFFu : 0u) : dst;
    s->x[op->rd] = (top & ~tmask) | (bot & tmask);
    A64_NEXT();
}

void a64_op_extr64(A64State *s, const A64Op *op) {
    uint32_t lsb = op->aux;
    uint64_t hi = s->x[op->rn], lo = s->x[op->rm];
    s->x[op->rd] = lsb ? ((lo >> lsb) | (hi << (64u - lsb))) : lo;
    A64_NEXT();
}

void a64_op_extr32(A64State *s, const A64Op *op) {
    uint32_t lsb = op->aux;
    uint32_t hi = (uint32_t)s->x[op->rn], lo = (uint32_t)s->x[op->rm];
    s->x[op->rd] = lsb ? ((lo >> lsb) | (hi << (32u - lsb))) : lo;
    A64_NEXT();
}

void a64_op_mul_div(A64State *s, const A64Op *op) {
    bool is64 = (op->ra & 16u) != 0u;
    uint32_t kind = op->ra & 15u;
    uint64_t rn = s->x[op->rn], rm = s->x[op->rm], ra = s->x[op->aux];
    uint64_t res = 0;
    switch (kind) {
    case 0u: res = is64 ? (ra + rn * rm) : (uint32_t)((uint32_t)ra + (uint32_t)rn * (uint32_t)rm); break;
    case 1u: res = is64 ? (ra - rn * rm) : (uint32_t)((uint32_t)ra - (uint32_t)rn * (uint32_t)rm); break;
    case 2u: res = ra + (uint64_t)((int64_t)(int32_t)rn * (int64_t)(int32_t)rm); break;
    case 3u: res = ra - (uint64_t)((int64_t)(int32_t)rn * (int64_t)(int32_t)rm); break;
    case 4u: res = ra + (uint64_t)(uint32_t)rn * (uint64_t)(uint32_t)rm; break;
    case 5u: res = ra - (uint64_t)(uint32_t)rn * (uint64_t)(uint32_t)rm; break;
    case 6u: res = (uint64_t)(((__int128)(int64_t)rn * (__int128)(int64_t)rm) >> 64); break;
    case 7u: res = (uint64_t)(((__uint128_t)rn * (__uint128_t)rm) >> 64); break;
    case 10u: // UDIV
        if (is64) res = rm ? (rn / rm) : 0u;
        else { uint32_t d = (uint32_t)rm; res = d ? ((uint32_t)rn / d) : 0u; }
        break;
    case 11u: // SDIV
        if (is64) {
            int64_t a = (int64_t)rn, b = (int64_t)rm;
            if (b == 0) res = 0;
            else if (a == INT64_MIN && b == -1) res = (uint64_t)INT64_MIN;
            else res = (uint64_t)(a / b);
        } else {
            int32_t a = (int32_t)rn, b = (int32_t)rm;
            if (b == 0) res = 0;
            else if (a == INT32_MIN && b == -1) res = (uint32_t)INT32_MIN;
            else res = (uint32_t)(a / b);
        }
        break;
    }
    s->x[op->rd] = res;
    A64_NEXT();
}

void a64_op_csel64(A64State *s, const A64Op *op) {
    if (a64_cond_ok(s->nzcv, op->aux)) {
        s->x[op->rd] = s->x[op->rn];
    } else {
        uint64_t v = s->x[op->rm];
        if (op->ra == 1u) v += 1u;
        else if (op->ra == 2u) v = ~v;
        else if (op->ra == 3u) v = -v;
        s->x[op->rd] = v;
    }
    A64_NEXT();
}

void a64_op_csel32(A64State *s, const A64Op *op) {
    if (a64_cond_ok(s->nzcv, op->aux)) {
        s->x[op->rd] = (uint32_t)s->x[op->rn];
    } else {
        uint32_t v = (uint32_t)s->x[op->rm];
        if (op->ra == 1u) v += 1u;
        else if (op->ra == 2u) v = ~v;
        else if (op->ra == 3u) v = -v;
        s->x[op->rd] = v;
    }
    A64_NEXT();
}

void a64_op_ccmp(A64State *s, const A64Op *op) {
    uint32_t cond = op->aux >> 4;
    if (a64_cond_ok(s->nzcv, cond)) {
        bool is64 = (op->ra & 8u) != 0u;
        bool is_sub = (op->ra & 4u) != 0u;
        bool is_imm = (op->ra & 2u) != 0u;
        uint64_t a = s->x[op->rn];
        uint64_t b = is_imm ? (uint64_t)op->rm : s->x[op->rm];
        if (is64) {
            if (is_sub) (void)a64_subs64(a, b, &s->nzcv);
            else        (void)a64_adds64(a, b, &s->nzcv);
        } else {
            if (is_sub) (void)a64_subs32((uint32_t)a, (uint32_t)b, &s->nzcv);
            else        (void)a64_adds32((uint32_t)a, (uint32_t)b, &s->nzcv);
        }
    } else {
        s->nzcv = (op->aux & 15u) << 28;
    }
    A64_NEXT();
}

void a64_op_bitops(A64State *s, const A64Op *op) {
    bool is64 = (op->ra & 16u) != 0u;
    uint32_t kind = op->ra & 15u;
    uint64_t v = s->x[op->rn];
    uint64_t r = 0;
    if (is64) {
        switch (kind) {
        case 0u: // RBIT64
            v = ((v & UINT64_C(0x5555555555555555)) << 1) | ((v >> 1) & UINT64_C(0x5555555555555555));
            v = ((v & UINT64_C(0x3333333333333333)) << 2) | ((v >> 2) & UINT64_C(0x3333333333333333));
            v = ((v & UINT64_C(0x0F0F0F0F0F0F0F0F)) << 4) | ((v >> 4) & UINT64_C(0x0F0F0F0F0F0F0F0F));
            r = __builtin_bswap64(v);
            break;
        case 1u: r = ((v & UINT64_C(0x00FF00FF00FF00FF)) << 8) | ((v >> 8) & UINT64_C(0x00FF00FF00FF00FF)); break;
        case 2u: r = ((uint64_t)__builtin_bswap32((uint32_t)(v >> 32)) << 32) | __builtin_bswap32((uint32_t)v); break;
        case 3u: r = __builtin_bswap64(v); break;
        case 4u: r = v ? (uint64_t)__builtin_clzll(v) : 64u; break;
        case 5u: { uint64_t x = v ^ (uint64_t)((int64_t)v >> 63); r = x ? (uint64_t)(__builtin_clzll(x) - 1) : 63u; break; }
        }
    } else {
        uint32_t w = (uint32_t)v;
        switch (kind) {
        case 0u:
            w = ((w & 0x55555555u) << 1) | ((w >> 1) & 0x55555555u);
            w = ((w & 0x33333333u) << 2) | ((w >> 2) & 0x33333333u);
            w = ((w & 0x0F0F0F0Fu) << 4) | ((w >> 4) & 0x0F0F0F0Fu);
            r = __builtin_bswap32(w);
            break;
        case 1u: r = ((w & 0x00FF00FFu) << 8) | ((w >> 8) & 0x00FF00FFu); break;
        case 2u: r = __builtin_bswap32(w); break;
        case 4u: r = w ? (uint32_t)__builtin_clz(w) : 32u; break;
        case 5u: { uint32_t x = w ^ (uint32_t)((int32_t)w >> 31); r = x ? (uint32_t)(__builtin_clz(x) - 1) : 31u; break; }
        }
    }
    s->x[op->rd] = r;
    A64_NEXT();
}

// ---- Loads & Stores ----
// Every handler here has two parts. The handler itself looks the address up in the software TLB and, on a hit,
// accesses host memory directly and tail-calls the next handler: it makes no ordinary call, so the compiler gives it
// no stack frame. Anything else (TLB miss, page crossing, tracked or unmapped page) tail-calls a separate a64_slow_
// function, which does the access the general way. Before this split the slow call sat inside the handler and every
// execution, hit or miss, saved and restored four to six registers around it.
#define A64_NOINLINE __attribute__((noinline))
#define A64_INLINE static inline __attribute__((always_inline))
#define A64_UNLIKELY(x) __builtin_expect(!!(x), 0)
#define A64_GO_SLOW(fn) do { A64_MUSTTAIL return fn(s, op); } while (0)

// True when a guest access of `size` bytes lies inside one page with a cached translation; *p is then its host
// address. One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
A64_INLINE bool a64_tlb_read_hit(const A64State *s, uint64_t va, uint64_t size, const uint8_t **p) {
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    *p = (const uint8_t *)(uintptr_t)(va + e->host);
    return __builtin_expect(e->tag == ((va + (size - 1u)) & ~4095ULL), 1);
}
A64_INLINE bool a64_tlb_write_hit(const A64State *s, uint64_t va, uint64_t size, uint8_t **p) {
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    *p = (uint8_t *)(uintptr_t)(va + e->host);
    return __builtin_expect(e->tag == ((va + (size - 1u)) & ~4095ULL), 1);
}
A64_INLINE bool a64_tlb_hit(const A64State *s, uint64_t va, uint64_t size, bool write, uint8_t **p) {
    const A64TlbEntry *e = write ? &s->tlb_w[(va >> 12) & A64_TLB_MASK] : &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    *p = (uint8_t *)(uintptr_t)(va + e->host);
    return __builtin_expect(e->tag == ((va + (size - 1u)) & ~4095ULL), 1);
}

// LDR/LDUR and STR/STUR of X, W and B registers with an immediate offset. EXPR turns the loaded value v into the
// register value.
#define A64_GPR_LOAD_OP(NAME, TYPE, EXPR) \
A64_NOINLINE static void a64_slow_##NAME(A64State *s, const A64Op *op) { \
    TYPE v = 0; \
    if (!a64_read_slow(s, s->x[op->rn] + op->imm, &v, sizeof(TYPE))) { s->pc = op->imm2; return; } \
    s->x[op->rd] = (EXPR); \
    A64_NEXT(); \
} \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, s->x[op->rn] + op->imm, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_##NAME); \
    TYPE v; \
    memcpy(&v, p, sizeof(TYPE)); \
    s->x[op->rd] = (EXPR); \
    A64_NEXT(); \
}
#define A64_GPR_STORE_OP(NAME, TYPE) \
A64_NOINLINE static void a64_slow_##NAME(A64State *s, const A64Op *op) { \
    TYPE v = (TYPE)s->x[op->rd]; \
    if (!a64_write_slow(s, s->x[op->rn] + op->imm, &v, sizeof(TYPE))) { s->pc = op->imm2; return; } \
    A64_NEXT(); \
} \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, s->x[op->rn] + op->imm, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_##NAME); \
    TYPE v = (TYPE)s->x[op->rd]; \
    memcpy(p, &v, sizeof(TYPE)); \
    A64_NEXT(); \
}
A64_GPR_LOAD_OP(ldr64_uimm, uint64_t, v)
A64_GPR_LOAD_OP(ldr32_uimm, uint32_t, (uint64_t)v)
A64_GPR_LOAD_OP(ldrb_uimm, uint8_t, (uint64_t)v)
A64_GPR_LOAD_OP(ldrsw_uimm, uint32_t, (uint64_t)(int64_t)(int32_t)v)
A64_GPR_STORE_OP(str64_uimm, uint64_t)
A64_GPR_STORE_OP(str32_uimm, uint32_t)
A64_GPR_STORE_OP(strb_uimm, uint8_t)

// General case: through the TLB helpers, with their slow calls (used by the a64_slow_ functions).
static inline __attribute__((always_inline)) bool a64_do_ldst_gpr(A64State *s, uint64_t va, uint8_t rd, uint32_t size, uint32_t opc) {
    if (opc == 0u) { // Store
        uint64_t v = s->x[rd];
        switch (size) {
        case 0u: return a64_store8(s, va, (uint8_t)v);
        case 1u: return a64_store16(s, va, (uint16_t)v);
        case 2u: return a64_store32(s, va, (uint32_t)v);
        default: return a64_store64(s, va, v);
        }
    }
    uint64_t res = 0;
    switch (size) {
    case 0u: { uint8_t v = 0; if (!a64_load8(s, va, &v)) return false;
        res = (opc == 1u) ? (uint64_t)v : (opc == 2u ? (uint64_t)(int64_t)(int8_t)v : (uint64_t)(uint32_t)(int32_t)(int8_t)v); break; }
    case 1u: { uint16_t v = 0; if (!a64_load16(s, va, &v)) return false;
        res = (opc == 1u) ? (uint64_t)v : (opc == 2u ? (uint64_t)(int64_t)(int16_t)v : (uint64_t)(uint32_t)(int32_t)(int16_t)v); break; }
    case 2u: { uint32_t v = 0; if (!a64_load32(s, va, &v)) return false;
        res = (opc == 1u) ? (uint64_t)v : (uint64_t)(int64_t)(int32_t)v; break; }
    default: { if (!a64_load64(s, va, &res)) return false; break; }
    }
    s->x[rd] = res;
    return true;
}

// The same access on host memory the TLB already resolved (p covers 1 << size bytes).
A64_INLINE void a64_ldst_gpr_direct(A64State *s, uint8_t *p, uint8_t rd, uint32_t size, uint32_t opc) {
    if (opc == 0u) { // Store
        uint64_t v = s->x[rd];
        switch (size) {
        case 0u: *p = (uint8_t)v; break;
        case 1u: { uint16_t w = (uint16_t)v; memcpy(p, &w, 2); break; }
        case 2u: { uint32_t w = (uint32_t)v; memcpy(p, &w, 4); break; }
        default: memcpy(p, &v, 8); break;
        }
        return;
    }
    uint64_t res;
    switch (size) {
    case 0u: { uint8_t v = *p;
        res = (opc == 1u) ? (uint64_t)v : (opc == 2u ? (uint64_t)(int64_t)(int8_t)v : (uint64_t)(uint32_t)(int32_t)(int8_t)v); break; }
    case 1u: { uint16_t v; memcpy(&v, p, 2);
        res = (opc == 1u) ? (uint64_t)v : (opc == 2u ? (uint64_t)(int64_t)(int16_t)v : (uint64_t)(uint32_t)(int32_t)(int16_t)v); break; }
    case 2u: { uint32_t v; memcpy(&v, p, 4);
        res = (opc == 1u) ? (uint64_t)v : (uint64_t)(int64_t)(int32_t)v; break; }
    default: memcpy(&res, p, 8); break;
    }
    s->x[rd] = res;
}

A64_NOINLINE static void a64_slow_ldst_gpr(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t opc = (op->ra >> 2) & 3u;
    uint32_t mode = op->ra & 3u; // 0=off, 1=post, 2=pre
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    if (__builtin_expect(!a64_do_ldst_gpr(s, va, op->rd, size, opc), 0)) { s->pc = op->imm2; return; }
    if (mode != 0u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}
void a64_op_ldst_gpr(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t opc = (op->ra >> 2) & 3u;
    uint32_t mode = op->ra & 3u; // 0=off, 1=post, 2=pre
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, UINT64_C(1) << size, opc == 0u, &p))) A64_GO_SLOW(a64_slow_ldst_gpr);
    a64_ldst_gpr_direct(s, p, op->rd, size, opc);
    if (mode != 0u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_ldst_gpr_reg(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t opc = (op->ra >> 2) & 3u;
    uint32_t option = op->aux >> 1;
    uint32_t shift = (op->aux & 1u) ? size : 0u;
    uint64_t va = s->x[op->rn] + a64_extend_val(s->x[op->rm], option, shift);
    if (__builtin_expect(!a64_do_ldst_gpr(s, va, op->rd, size, opc), 0)) { s->pc = op->imm2; return; }
    A64_NEXT();
}
void a64_op_ldst_gpr_reg(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t opc = (op->ra >> 2) & 3u;
    uint32_t option = op->aux >> 1;
    uint32_t shift = (op->aux & 1u) ? size : 0u;
    uint64_t va = s->x[op->rn] + a64_extend_val(s->x[op->rm], option, shift);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, UINT64_C(1) << size, opc == 0u, &p))) A64_GO_SLOW(a64_slow_ldst_gpr_reg);
    a64_ldst_gpr_direct(s, p, op->rd, size, opc);
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_ldp64(A64State *s, const A64Op *op) {
    uint32_t mode = op->ra & 3u; // 0=nt, 1=post, 2=off, 3=pre
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    A64Vec pair;
    if (!a64_read_slow(s, va, &pair, 16)) { s->pc = op->imm2; return; }
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    s->x[op->rd] = pair.lo;
    s->x[op->rm] = pair.hi;
    A64_NEXT();
}
void a64_op_ldp64(A64State *s, const A64Op *op) {
    uint32_t mode = op->ra & 3u; // 0=nt, 1=post, 2=off, 3=pre
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    const uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, 16, &p))) A64_GO_SLOW(a64_slow_ldp64);
    A64Vec pair;
    memcpy(&pair, p, 16);
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    s->x[op->rd] = pair.lo;
    s->x[op->rm] = pair.hi;
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_stp64(A64State *s, const A64Op *op) {
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    A64Vec pair = { s->x[op->rd], s->x[op->rm] };
    if (!a64_write_slow(s, va, &pair, 16)) { s->pc = op->imm2; return; }
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}
void a64_op_stp64(A64State *s, const A64Op *op) {
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, 16, &p))) A64_GO_SLOW(a64_slow_stp64);
    A64Vec pair = { s->x[op->rd], s->x[op->rm] };
    memcpy(p, &pair, 16);
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}

// LDP/STP of W registers and LDPSW. The slow function accesses the two words one after the other.
A64_NOINLINE static void a64_slow_ldst_pair(A64State *s, const A64Op *op) {
    uint32_t opc = (op->ra >> 3) & 3u; // 0=32u, 1=32s
    uint32_t L = (op->ra >> 2) & 1u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    if (L) {
        uint32_t v1 = 0, v2 = 0;
        if (__builtin_expect(!a64_load32(s, va, &v1) || !a64_load32(s, va + 4u, &v2), 0)) { s->pc = op->imm2; return; }
        if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
        if (opc == 1u) { s->x[op->rd] = (uint64_t)(int64_t)(int32_t)v1; s->x[op->rm] = (uint64_t)(int64_t)(int32_t)v2; }
        else           { s->x[op->rd] = v1; s->x[op->rm] = v2; }
    } else {
        if (__builtin_expect(!a64_store32(s, va, (uint32_t)s->x[op->rd]) || !a64_store32(s, va + 4u, (uint32_t)s->x[op->rm]), 0)) { s->pc = op->imm2; return; }
        if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    }
    A64_NEXT();
}
void a64_op_ldst_pair(A64State *s, const A64Op *op) {
    uint32_t opc = (op->ra >> 3) & 3u; // 0=32u, 1=32s
    uint32_t L = (op->ra >> 2) & 1u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, 8, L == 0u, &p))) A64_GO_SLOW(a64_slow_ldst_pair);
    if (L) {
        uint32_t v1, v2;
        memcpy(&v1, p, 4);
        memcpy(&v2, p + 4, 4);
        if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
        if (opc == 1u) { s->x[op->rd] = (uint64_t)(int64_t)(int32_t)v1; s->x[op->rm] = (uint64_t)(int64_t)(int32_t)v2; }
        else           { s->x[op->rd] = v1; s->x[op->rm] = v2; }
    } else {
        uint32_t v1 = (uint32_t)s->x[op->rd], v2 = (uint32_t)s->x[op->rm];
        memcpy(p, &v1, 4);
        memcpy(p + 4, &v2, 4);
        if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    }
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_ldr_lit(A64State *s, const A64Op *op) {
    if (op->ra == 1u) {
        uint64_t v = 0;
        if (!a64_load64(s, op->imm, &v)) { s->pc = op->imm2; return; }
        s->x[op->rd] = v;
    } else {
        uint32_t v = 0;
        if (!a64_load32(s, op->imm, &v)) { s->pc = op->imm2; return; }
        s->x[op->rd] = (op->ra == 2u) ? (uint64_t)(int64_t)(int32_t)v : (uint64_t)v;
    }
    A64_NEXT();
}
void a64_op_ldr_lit(A64State *s, const A64Op *op) {
    const uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, op->imm, op->ra == 1u ? 8u : 4u, &p))) A64_GO_SLOW(a64_slow_ldr_lit);
    if (op->ra == 1u) {
        uint64_t v;
        memcpy(&v, p, 8);
        s->x[op->rd] = v;
    } else {
        uint32_t v;
        memcpy(&v, p, 4);
        s->x[op->rd] = (op->ra == 2u) ? (uint64_t)(int64_t)(int32_t)v : (uint64_t)v;
    }
    A64_NEXT();
}

// ---- Loads & Stores (FP/SIMD) ----
// BYTES is 4 (S), 8 (D) or 16 (Q). A load zeroes the rest of the register.
#define A64_VEC_LOAD_OP(NAME, BYTES, ADDR) \
A64_NOINLINE static void a64_slow_##NAME(A64State *s, const A64Op *op) { \
    A64Vec tmp = {0, 0}; \
    if (!a64_read_slow(s, (ADDR), &tmp, BYTES)) { s->pc = op->imm2; return; } \
    s->v[op->rd] = tmp; \
    A64_NEXT(); \
} \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, (ADDR), BYTES, &p))) A64_GO_SLOW(a64_slow_##NAME); \
    A64Vec tmp = {0, 0}; \
    memcpy(&tmp, p, BYTES); \
    s->v[op->rd] = tmp; \
    A64_NEXT(); \
}
#define A64_VEC_STORE_OP(NAME, BYTES, ADDR) \
A64_NOINLINE static void a64_slow_##NAME(A64State *s, const A64Op *op) { \
    if (!a64_write_slow(s, (ADDR), &s->v[op->rd], BYTES)) { s->pc = op->imm2; return; } \
    A64_NEXT(); \
} \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, (ADDR), BYTES, &p))) A64_GO_SLOW(a64_slow_##NAME); \
    memcpy(p, &s->v[op->rd], BYTES); \
    A64_NEXT(); \
}
A64_VEC_LOAD_OP(ldr_s_uimm, 4, s->x[op->rn] + op->imm)
A64_VEC_STORE_OP(str_s_uimm, 4, s->x[op->rn] + op->imm)
A64_VEC_LOAD_OP(ldr_d_uimm, 8, s->x[op->rn] + op->imm)
A64_VEC_STORE_OP(str_d_uimm, 8, s->x[op->rn] + op->imm)
A64_VEC_LOAD_OP(ldr_q_uimm, 16, s->x[op->rn] + op->imm)
A64_VEC_STORE_OP(str_q_uimm, 16, s->x[op->rn] + op->imm)
// LDR/STR S, D or Q with a plain register offset (LSL #0 or #scale), the common float and vector form: no extend
// switch, and the access size is fixed per handler.
A64_VEC_LOAD_OP(ldr_s_reg, 4, s->x[op->rn] + (s->x[op->rm] << op->aux))
A64_VEC_STORE_OP(str_s_reg, 4, s->x[op->rn] + (s->x[op->rm] << op->aux))
A64_VEC_LOAD_OP(ldr_d_reg, 8, s->x[op->rn] + (s->x[op->rm] << op->aux))
A64_VEC_STORE_OP(str_d_reg, 8, s->x[op->rn] + (s->x[op->rm] << op->aux))
A64_VEC_LOAD_OP(ldr_q_reg, 16, s->x[op->rn] + (s->x[op->rm] << op->aux))
A64_VEC_STORE_OP(str_q_reg, 16, s->x[op->rn] + (s->x[op->rm] << op->aux))

// General case (B, H, S, D or Q; used by the a64_slow_ functions).
static inline __attribute__((always_inline)) bool a64_do_ldst_vec(A64State *s, uint64_t va, uint8_t rt, uint32_t scale, bool is_load) {
    if (is_load) {
        A64Vec tmp = {0, 0};
        switch (scale) {
        case 0u: { uint8_t v = 0; if (!a64_load8(s, va, &v)) return false; tmp.lo = v; break; }
        case 1u: { uint16_t v = 0; if (!a64_load16(s, va, &v)) return false; tmp.lo = v; break; }
        case 2u: { uint32_t v = 0; if (!a64_load32(s, va, &v)) return false; tmp.lo = v; break; }
        case 3u: { if (!a64_load64(s, va, &tmp.lo)) return false; break; }
        default: { if (!a64_load128(s, va, &tmp)) return false; break; }
        }
        s->v[rt] = tmp;
        return true;
    }
    switch (scale) {
    case 0u: return a64_store8(s, va, (uint8_t)s->v[rt].lo);
    case 1u: return a64_store16(s, va, (uint16_t)s->v[rt].lo);
    case 2u: return a64_store32(s, va, (uint32_t)s->v[rt].lo);
    case 3u: return a64_store64(s, va, s->v[rt].lo);
    default: return a64_store128(s, va, &s->v[rt]);
    }
}

// The same access on host memory the TLB already resolved: 1 << scale bytes, the low end of the register.
A64_INLINE void a64_ldst_vec_direct(A64State *s, uint8_t *p, uint8_t rt, uint32_t scale, bool is_load) {
    if (is_load) {
        A64Vec tmp = {0, 0};
        switch (scale) {
        case 0u: tmp.lo = *p; break;
        case 1u: { uint16_t v; memcpy(&v, p, 2); tmp.lo = v; break; }
        case 2u: { uint32_t v; memcpy(&v, p, 4); tmp.lo = v; break; }
        case 3u: memcpy(&tmp.lo, p, 8); break;
        default: memcpy(&tmp, p, 16); break;
        }
        s->v[rt] = tmp;
        return;
    }
    switch (scale) {
    case 0u: *p = (uint8_t)s->v[rt].lo; break;
    case 1u: { uint16_t v = (uint16_t)s->v[rt].lo; memcpy(p, &v, 2); break; }
    case 2u: { uint32_t v = (uint32_t)s->v[rt].lo; memcpy(p, &v, 4); break; }
    case 3u: memcpy(p, &s->v[rt].lo, 8); break;
    default: memcpy(p, &s->v[rt], 16); break;
    }
}

A64_NOINLINE static void a64_slow_ldst_vec(A64State *s, const A64Op *op) {
    uint32_t scale = (op->ra >> 3) & 7u;
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    if (__builtin_expect(!a64_do_ldst_vec(s, va, op->rd, scale, is_load), 0)) { s->pc = op->imm2; return; }
    if (mode != 0u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}
void a64_op_ldst_vec(A64State *s, const A64Op *op) {
    uint32_t scale = (op->ra >> 3) & 7u;
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, UINT64_C(1) << scale, !is_load, &p))) A64_GO_SLOW(a64_slow_ldst_vec);
    a64_ldst_vec_direct(s, p, op->rd, scale, is_load);
    if (mode != 0u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_ldst_vec_reg(A64State *s, const A64Op *op) {
    uint32_t scale = (op->ra >> 3) & 7u;
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t option = op->aux >> 1;
    uint32_t shift = (op->aux & 1u) ? scale : 0u;
    uint64_t va = s->x[op->rn] + a64_extend_val(s->x[op->rm], option, shift);
    if (__builtin_expect(!a64_do_ldst_vec(s, va, op->rd, scale, is_load), 0)) { s->pc = op->imm2; return; }
    A64_NEXT();
}
void a64_op_ldst_vec_reg(A64State *s, const A64Op *op) {
    uint32_t scale = (op->ra >> 3) & 7u;
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t option = op->aux >> 1;
    uint32_t shift = (op->aux & 1u) ? scale : 0u;
    uint64_t va = s->x[op->rn] + a64_extend_val(s->x[op->rm], option, shift);
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, UINT64_C(1) << scale, !is_load, &p))) A64_GO_SLOW(a64_slow_ldst_vec_reg);
    a64_ldst_vec_direct(s, p, op->rd, scale, is_load);
    A64_NEXT();
}

// LDP/STP of S, D or Q registers. The slow function accesses the two registers one after the other.
A64_NOINLINE static void a64_slow_ldst_vec_pair(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 3) & 3u; // 0=S(4), 1=D(8), 2=Q(16)
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    unsigned scale = 2u + size;
    unsigned bytes = 1u << scale;
    if (__builtin_expect(!a64_do_ldst_vec(s, va, op->rd, scale, is_load) ||
                         !a64_do_ldst_vec(s, va + bytes, op->rm, scale, is_load), 0)) {
        s->pc = op->imm2;
        return;
    }
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}
void a64_op_ldst_vec_pair(A64State *s, const A64Op *op) {
    uint32_t size = (op->ra >> 3) & 3u; // 0=S(4), 1=D(8), 2=Q(16)
    bool is_load = ((op->ra >> 2) & 1u) != 0u;
    uint32_t mode = op->ra & 3u;
    uint64_t base = s->x[op->rn];
    uint64_t va = (mode == 1u) ? base : (base + op->imm);
    unsigned scale = 2u + size;
    unsigned bytes = 1u << scale;
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, va, 2u * bytes, !is_load, &p))) A64_GO_SLOW(a64_slow_ldst_vec_pair);
    a64_ldst_vec_direct(s, p, op->rd, scale, is_load);
    a64_ldst_vec_direct(s, p + bytes, op->rm, scale, is_load);
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm;
    A64_NEXT();
}

A64_NOINLINE static void a64_slow_ldr_vec_lit(A64State *s, const A64Op *op) {
    if (!a64_do_ldst_vec(s, op->imm, op->rd, 2u + op->ra, true)) { s->pc = op->imm2; return; }
    A64_NEXT();
}
void a64_op_ldr_vec_lit(A64State *s, const A64Op *op) {
    uint8_t *p;
    if (A64_UNLIKELY(!a64_tlb_hit(s, op->imm, UINT64_C(4) << op->ra, false, &p))) A64_GO_SLOW(a64_slow_ldr_vec_lit);
    a64_ldst_vec_direct(s, p, op->rd, 2u + op->ra, true);
    A64_NEXT();
}


// ---- Global exclusive monitor ----
// LDXR/STXR used to succeed whenever the value was unchanged, so another thread's A -> B -> A went unnoticed. Lock-free
// code written for ARM (Unity's job queues and allocators, Mono, NintendoSDK) relies on the hardware failing the STXR
// after ANY successful exclusive store by another core. Each 64-byte host granule hashes to a cache-line-isolated slot
// packing a write counter (bits 31:1, always even) and a lock bit (bit 0) into one atomic word:
//   - LDXR snapshots the unlocked even tag before reading *hp.
//   - STXR verifies the tag AND acquires bit 0 in one atomic CAS; if another thread already moved the tag, STXR fails
//     immediately without taking the lock or dirtying the line. On success, one release store bumps the tag by 2 and
//     clears bit 0. Padding each slot to 64 bytes eliminates false sharing across guest threads.
#define A64_EXCL_SLOTS 1024u
typedef struct {
    _Alignas(64) uint32_t state;
} A64ExclSlot;
static A64ExclSlot g_excl_slots[A64_EXCL_SLOTS];

static inline uint32_t a64_excl_slot(const void *host) {
    uint64_t granule = (uint64_t)(uintptr_t)host >> 6;
    return (uint32_t)((granule * UINT64_C(0x9E3779B97F4A7C15)) >> 54) & (A64_EXCL_SLOTS - 1u);
}

static inline uint32_t a64_excl_load_tag(uint32_t slot) {
    uint32_t t = __atomic_load_n(&g_excl_slots[slot].state, __ATOMIC_ACQUIRE);
    while (A64_UNLIKELY((t & 1u) != 0u)) {
        __builtin_arm_yield();
        t = __atomic_load_n(&g_excl_slots[slot].state, __ATOMIC_ACQUIRE);
    }
    return t;
}

static inline bool a64_excl_try_lock_tag(uint32_t slot, uint32_t tag) {
    uint32_t exp = tag;
    if (__builtin_expect(__atomic_compare_exchange_n(&g_excl_slots[slot].state, &exp, tag | 1u, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED), 1)) {
        return true;
    }
    while ((exp & ~1u) == tag) {
        if ((exp & 1u) != 0u) {
            __builtin_arm_yield();
            exp = __atomic_load_n(&g_excl_slots[slot].state, __ATOMIC_RELAXED);
        } else if (__atomic_compare_exchange_n(&g_excl_slots[slot].state, &exp, tag | 1u, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            return true;
        }
    }
    return false;
}

// ---- Atomics & Barriers ----
// Like the loads and stores above: the handlers take the host address from the TLB and need no stack frame; a miss
// goes to a separate function that resolves the page first.
//
// An exclusive, ordered or atomic access must be aligned to its size, on the Switch's CPU as on this one. A guest
// that breaks the rule gets a fault (the functions return false); passing the address on would crash the app with
// the host's own alignment exception.
A64_INLINE bool a64_atomic_misaligned(A64State *s, const A64Op *op, const void *hp, uint32_t bytes, bool is_load) {
    if (__builtin_expect(((uintptr_t)hp & (bytes - 1u)) == 0u, 1)) return false;
    s->fault_addr = s->x[op->rn];
    s->error = is_load ? 16 : 17; // UC_ERR_READ_UNALIGNED / UC_ERR_WRITE_UNALIGNED
    s->pc = op->imm2;
    return true;
}

A64_INLINE bool a64_atomic_excl_at(A64State *s, const A64Op *op, void *hp) {
    uint32_t size = (op->aux >> 3) & 3u;
    bool is_load = ((op->aux >> 2) & 1u) != 0u;
    bool is_pair = ((op->aux >> 1) & 1u) != 0u;
    uint64_t va = s->x[op->rn];
    if (a64_atomic_misaligned(s, op, hp, (is_pair ? 2u : 1u) << size, is_load)) return false;
    uint32_t slot = a64_excl_slot(hp);

    if (is_load) {
        // Take the slot's write count before the value, so a store that lands in between fails our STXR.
        s->excl_slot = slot;
        s->excl_tag = a64_excl_load_tag(slot);
        if (!is_pair) {
            uint64_t v = 0;
            switch (size) {
            case 0u: v = __atomic_load_n((uint8_t *)hp, __ATOMIC_ACQUIRE); break;
            case 1u: v = __atomic_load_n((uint16_t *)hp, __ATOMIC_ACQUIRE); break;
            case 2u: v = __atomic_load_n((uint32_t *)hp, __ATOMIC_ACQUIRE); break;
            default: v = __atomic_load_n((uint64_t *)hp, __ATOMIC_ACQUIRE); break;
            }
            s->excl_va = va; s->excl_val_lo = v; s->excl_size = (uint8_t)(1u << size);
            s->x[op->rd] = v;
        } else if (size == 2u) { // LDXP W
            uint64_t v = __atomic_load_n((uint64_t *)hp, __ATOMIC_ACQUIRE);
            s->excl_va = va; s->excl_val_lo = v; s->excl_size = 8u;
            s->x[op->rd] = (uint32_t)v;
            s->x[op->rm] = (uint32_t)(v >> 32);
        } else { // LDXP X (128-bit)
            __uint128_t v = __atomic_load_n((__uint128_t *)hp, __ATOMIC_ACQUIRE);
            s->excl_va = va; s->excl_val_lo = (uint64_t)v; s->excl_val_hi = (uint64_t)(v >> 64); s->excl_size = 16u;
            s->x[op->rd] = s->excl_val_lo;
            s->x[op->rm] = s->excl_val_hi;
        }
    } else {
        uint8_t want = is_pair ? (uint8_t)(2u << size) : (uint8_t)(1u << size);
        bool ok = false;
        if (s->excl_size == want && s->excl_va == va && s->excl_slot == slot && a64_excl_try_lock_tag(slot, s->excl_tag)) {
            if (!is_pair) {
                switch (size) {
                case 0u: { uint8_t exp = (uint8_t)s->excl_val_lo; ok = __atomic_compare_exchange_n((uint8_t *)hp, &exp, (uint8_t)s->x[op->rd], false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED); break; }
                case 1u: { uint16_t exp = (uint16_t)s->excl_val_lo; ok = __atomic_compare_exchange_n((uint16_t *)hp, &exp, (uint16_t)s->x[op->rd], false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED); break; }
                case 2u: { uint32_t exp = (uint32_t)s->excl_val_lo; ok = __atomic_compare_exchange_n((uint32_t *)hp, &exp, (uint32_t)s->x[op->rd], false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED); break; }
                default: { uint64_t exp = s->excl_val_lo; ok = __atomic_compare_exchange_n((uint64_t *)hp, &exp, s->x[op->rd], false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED); break; }
                }
            } else if (size == 2u) {
                uint64_t exp = s->excl_val_lo;
                uint64_t nv = ((uint64_t)(uint32_t)s->x[op->rm] << 32) | (uint32_t)s->x[op->rd];
                ok = __atomic_compare_exchange_n((uint64_t *)hp, &exp, nv, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
            } else {
                __uint128_t exp = ((__uint128_t)s->excl_val_hi << 64) | s->excl_val_lo;
                __uint128_t nv = ((__uint128_t)s->x[op->rm] << 64) | s->x[op->rd];
                ok = __atomic_compare_exchange_n((__uint128_t *)hp, &exp, nv, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
            }
            __atomic_store_n(&g_excl_slots[slot].state, ok ? (s->excl_tag + 2u) : s->excl_tag, __ATOMIC_RELEASE);
        }
        s->excl_size = 0;
        s->x[op->ra] = ok ? 0u : 1u;
    }
    return true;
}
A64_NOINLINE static void a64_slow_atomic_excl(A64State *s, const A64Op *op) {
    bool is_load = ((op->aux >> 2) & 1u) != 0u;
    void *hp = NULL;
    if (!a64_translate_atomic(s, s->x[op->rn], !is_load, &hp)) { s->pc = op->imm2; return; }
    if (!a64_atomic_excl_at(s, op, hp)) return;
    A64_NEXT();
}
void a64_op_atomic_excl(A64State *s, const A64Op *op) {
    bool is_load = ((op->aux >> 2) & 1u) != 0u;
    uint8_t *hp;
    if (A64_UNLIKELY(!a64_tlb_hit(s, s->x[op->rn], 1, !is_load, &hp))) A64_GO_SLOW(a64_slow_atomic_excl);
    if (A64_UNLIKELY(!a64_atomic_excl_at(s, op, hp))) return;
    A64_NEXT();
}

A64_INLINE bool a64_atomic_ord_at(A64State *s, const A64Op *op, void *hp) {
    uint32_t size = (op->aux >> 1) & 3u;
    bool is_load = (op->aux & 1u) != 0u;
    if (a64_atomic_misaligned(s, op, hp, 1u << size, is_load)) return false;
    if (is_load) {
        switch (size) {
        case 0u: s->x[op->rd] = __atomic_load_n((uint8_t *)hp, __ATOMIC_ACQUIRE); break;
        case 1u: s->x[op->rd] = __atomic_load_n((uint16_t *)hp, __ATOMIC_ACQUIRE); break;
        case 2u: s->x[op->rd] = __atomic_load_n((uint32_t *)hp, __ATOMIC_ACQUIRE); break;
        default: s->x[op->rd] = __atomic_load_n((uint64_t *)hp, __ATOMIC_ACQUIRE); break;
        }
    } else {
        switch (size) {
        case 0u: __atomic_store_n((uint8_t *)hp, (uint8_t)s->x[op->rd], __ATOMIC_RELEASE); break;
        case 1u: __atomic_store_n((uint16_t *)hp, (uint16_t)s->x[op->rd], __ATOMIC_RELEASE); break;
        case 2u: __atomic_store_n((uint32_t *)hp, (uint32_t)s->x[op->rd], __ATOMIC_RELEASE); break;
        default: __atomic_store_n((uint64_t *)hp, s->x[op->rd], __ATOMIC_RELEASE); break;
        }
    }
    return true;
}
A64_NOINLINE static void a64_slow_atomic_ord(A64State *s, const A64Op *op) {
    void *hp = NULL;
    if (!a64_translate_atomic(s, s->x[op->rn], (op->aux & 1u) == 0u, &hp)) { s->pc = op->imm2; return; }
    if (!a64_atomic_ord_at(s, op, hp)) return;
    A64_NEXT();
}
void a64_op_atomic_ord(A64State *s, const A64Op *op) {
    uint8_t *hp;
    if (A64_UNLIKELY(!a64_tlb_hit(s, s->x[op->rn], 1, (op->aux & 1u) == 0u, &hp))) A64_GO_SLOW(a64_slow_atomic_ord);
    if (A64_UNLIKELY(!a64_atomic_ord_at(s, op, hp))) return;
    A64_NEXT();
}

A64_INLINE bool a64_atomic_lse_at(A64State *s, const A64Op *op, void *hp) {
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t kind = op->ra & 15u; // 0=ADD, 1=CLR, 2=EOR, 3=SET, 4=SMAX, 5=SMIN, 6=UMAX, 7=UMIN, 8=SWP, 9=CAS
    if (a64_atomic_misaligned(s, op, hp, 1u << size, false)) return false;
    uint64_t arg = s->x[op->rm];
    uint64_t old = 0;
#define LSE_DO(T, S) do { \
    T *p = (T *)hp; T v = (T)arg; \
    switch (kind) { \
    case 0u: old = __atomic_fetch_add(p, v, __ATOMIC_ACQ_REL); break; \
    case 1u: old = __atomic_fetch_and(p, (T)(~v), __ATOMIC_ACQ_REL); break; \
    case 2u: old = __atomic_fetch_xor(p, v, __ATOMIC_ACQ_REL); break; \
    case 3u: old = __atomic_fetch_or(p, v, __ATOMIC_ACQ_REL); break; \
    case 4u: case 5u: case 6u: case 7u: { \
        T cur = __atomic_load_n(p, __ATOMIC_ACQUIRE), nv; \
        do { \
            bool keep; \
            if (kind == 4u) keep = (S)cur > (S)v; \
            else if (kind == 5u) keep = (S)cur < (S)v; \
            else if (kind == 6u) keep = cur > v; \
            else keep = cur < v; \
            nv = keep ? cur : v; \
        } while (!__atomic_compare_exchange_n(p, &cur, nv, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)); \
        old = cur; break; } \
    case 8u: old = __atomic_exchange_n(p, v, __ATOMIC_ACQ_REL); break; \
    default: { T exp = (T)s->x[op->rd]; __atomic_compare_exchange_n(p, &exp, v, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE); old = exp; break; } \
    } \
} while (0)
    switch (size) {
    case 0u: LSE_DO(uint8_t, int8_t); break;
    case 1u: LSE_DO(uint16_t, int16_t); break;
    case 2u: LSE_DO(uint32_t, int32_t); break;
    default: LSE_DO(uint64_t, int64_t); break;
    }
#undef LSE_DO
    s->x[op->rd] = old;
    return true;
}
A64_NOINLINE static void a64_slow_atomic_lse(A64State *s, const A64Op *op) {
    void *hp = NULL;
    if (!a64_translate_atomic(s, s->x[op->rn], true, &hp)) { s->pc = op->imm2; return; }
    if (!a64_atomic_lse_at(s, op, hp)) return;
    A64_NEXT();
}
void a64_op_atomic_lse(A64State *s, const A64Op *op) {
    uint8_t *hp;
    if (A64_UNLIKELY(!a64_tlb_hit(s, s->x[op->rn], 1, true, &hp))) A64_GO_SLOW(a64_slow_atomic_lse);
    if (A64_UNLIKELY(!a64_atomic_lse_at(s, op, hp))) return;
    A64_NEXT();
}

void a64_op_barrier(A64State *s, const A64Op *op) {
    if (op->ra == 2u) s->excl_size = 0; // CLREX
    else __atomic_thread_fence(__ATOMIC_SEQ_CST);
    A64_NEXT();
}

// ---- System ----
// The counter registers call back into the kernel, so they have their own function: reading TPIDR_EL0 (thread-local
// storage, by far the most frequent MRS) then needs no stack frame.
A64_NOINLINE static void a64_slow_mrs(A64State *s, const A64Op *op) {
    uint64_t v = 0;
    switch (op->aux) {
    case 0xDE82u: v = s->tpidr_el0; break;
    case 0xDE83u: v = s->tpidrro_el0; break;
    case 0xDF01u:
    case 0xDF02u: v = s->counter ? s->counter(s->owner, 0) : 0u; break;
    case 0xDF00u: v = s->counter ? s->counter(s->owner, 1) : 19200000u; break;
    case 0xD801u: v = 0x8444C004u; break; // CTR_EL0 (64B lines)
    case 0xD807u: v = 4u; break;          // DCZID_EL0 (64B DC ZVA block)
    case 0xDA10u: v = s->nzcv; break;
    case 0xDA20u: v = s->fpcr; break;
    case 0xDA21u: v = s->fpsr; break;
    }
    s->x[op->rd] = v;
    A64_NEXT();
}
void a64_op_mrs(A64State *s, const A64Op *op) {
    if (A64_UNLIKELY(op->aux != 0xDE82u && op->aux != 0xDE83u)) A64_GO_SLOW(a64_slow_mrs);
    s->x[op->rd] = (op->aux == 0xDE82u) ? s->tpidr_el0 : s->tpidrro_el0;
    A64_NEXT();
}

void a64_op_msr(A64State *s, const A64Op *op) {
    uint64_t v = s->x[op->rn];
    switch (op->aux) {
    case 0xDE82u: s->tpidr_el0 = v; break;
    case 0xDA10u: s->nzcv = (uint32_t)(v & 0xF0000000u); break;
    case 0xDA20u: s->fpcr = (uint32_t)(v & 0x07F79F00u); break;
    case 0xDA21u: s->fpsr = (uint32_t)(v & 0xF800009Fu); break;
    }
    A64_NEXT();
}

void a64_op_dczva(A64State *s, const A64Op *op) {
    uint64_t va = s->x[op->rn] & ~63ULL;
    static const uint8_t zeros[64] = {0};
    if (!a64_write_slow(s, va, zeros, 64)) { s->pc = op->imm2; return; }
    A64_NEXT();
}

// ---- Scalar Floating-Point (native ARM64 hardware instructions!) ----
static inline float a64_get_s(const A64State *s, uint8_t r) {
    float f; memcpy(&f, &s->v[r].lo, 4); return f;
}
static inline void a64_set_s(A64State *s, uint8_t r, float f) {
    uint32_t u; memcpy(&u, &f, 4); s->v[r].lo = u; s->v[r].hi = 0;
}
static inline double a64_get_d(const A64State *s, uint8_t r) {
    double d; memcpy(&d, &s->v[r].lo, 8); return d;
}
static inline void a64_set_d(A64State *s, uint8_t r, double d) {
    memcpy(&s->v[r].lo, &d, 8); s->v[r].hi = 0;
}

void a64_op_fadd_s(A64State *s, const A64Op *op) {
    a64_set_s(s, op->rd, a64_get_s(s, op->rn) + a64_get_s(s, op->rm));
    A64_NEXT();
}
void a64_op_fsub_s(A64State *s, const A64Op *op) {
    a64_set_s(s, op->rd, a64_get_s(s, op->rn) - a64_get_s(s, op->rm));
    A64_NEXT();
}
void a64_op_fmul_s(A64State *s, const A64Op *op) {
    a64_set_s(s, op->rd, a64_get_s(s, op->rn) * a64_get_s(s, op->rm));
    A64_NEXT();
}
void a64_op_fdiv_s(A64State *s, const A64Op *op) {
    a64_set_s(s, op->rd, a64_get_s(s, op->rn) / a64_get_s(s, op->rm));
    A64_NEXT();
}

void a64_op_fp_arith_s(A64State *s, const A64Op *op) {
    float a = a64_get_s(s, op->rn), b = a64_get_s(s, op->rm), r = 0.0f;
    switch (op->ra) {
    case 0u: r = a * b; break;
    case 1u: r = a / b; break;
    case 2u: r = a + b; break;
    case 3u: r = a - b; break;
#if defined(__aarch64__)
    case 4u: __asm__("fmax %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 5u: __asm__("fmin %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 6u: __asm__("fmaxnm %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 7u: __asm__("fminnm %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
#else
    case 4u: r = (isnan(a) || isnan(b)) ? (a + b) : fmaxf(a, b); break;
    case 5u: r = (isnan(a) || isnan(b)) ? (a + b) : fminf(a, b); break;
    case 6u: r = fmaxf(a, b); break;
    case 7u: r = fminf(a, b); break;
#endif
    default: r = -(a * b); break;
    }
    a64_set_s(s, op->rd, r);
    A64_NEXT();
}

void a64_op_fp_arith_d(A64State *s, const A64Op *op) {
    double a = a64_get_d(s, op->rn), b = a64_get_d(s, op->rm), r = 0.0;
    switch (op->ra) {
    case 0u: r = a * b; break;
    case 1u: r = a / b; break;
    case 2u: r = a + b; break;
    case 3u: r = a - b; break;
#if defined(__aarch64__)
    case 4u: __asm__("fmax %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 5u: __asm__("fmin %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 6u: __asm__("fmaxnm %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
    case 7u: __asm__("fminnm %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
#else
    case 4u: r = (isnan(a) || isnan(b)) ? (a + b) : fmax(a, b); break;
    case 5u: r = (isnan(a) || isnan(b)) ? (a + b) : fmin(a, b); break;
    case 6u: r = fmax(a, b); break;
    case 7u: r = fmin(a, b); break;
#endif
    default: r = -(a * b); break;
    }
    a64_set_d(s, op->rd, r);
    A64_NEXT();
}

void a64_op_fp_fma_s(A64State *s, const A64Op *op) {
    float n = a64_get_s(s, op->rn), m = a64_get_s(s, op->rm), a = a64_get_s(s, op->ra), r = 0.0f;
    switch (op->aux) {
    case 0u: r = fmaf(n, m, a); break;
    case 1u: r = fmaf(-n, m, a); break;
    case 2u: r = fmaf(-n, m, -a); break;
    default: r = fmaf(n, m, -a); break;
    }
    a64_set_s(s, op->rd, r);
    A64_NEXT();
}

void a64_op_fp_fma_d(A64State *s, const A64Op *op) {
    double n = a64_get_d(s, op->rn), m = a64_get_d(s, op->rm), a = a64_get_d(s, op->ra), r = 0.0;
    switch (op->aux) {
    case 0u: r = fma(n, m, a); break;
    case 1u: r = fma(-n, m, a); break;
    case 2u: r = fma(-n, m, -a); break;
    default: r = fma(n, m, -a); break;
    }
    a64_set_d(s, op->rd, r);
    A64_NEXT();
}

static inline __attribute__((always_inline)) uint32_t a64_fcmp_nzcv(const A64State *s, const A64Op *op) {
    bool is_d = (op->ra & 4u) != 0u;
    bool zero = (op->ra & 1u) != 0u;
    if (is_d) {
        double a = a64_get_d(s, op->rn), b = zero ? 0.0 : a64_get_d(s, op->rm);
        if (isnan(a) || isnan(b)) return 0x30000000u; // C=1, V=1
        if (a == b) return 0x60000000u;               // Z=1, C=1
        return a < b ? 0x80000000u : 0x20000000u;     // N=1 : C=1
    }
    float a = a64_get_s(s, op->rn), b = zero ? 0.0f : a64_get_s(s, op->rm);
    if (isnan(a) || isnan(b)) return 0x30000000u;
    if (a == b) return 0x60000000u;
    return a < b ? 0x80000000u : 0x20000000u;
}

void a64_op_fp_cmp(A64State *s, const A64Op *op) {
    s->nzcv = a64_fcmp_nzcv(s, op);
    A64_NEXT();
}

// FCMP/FCMPE; B.cond in one handler (a64_fuse_compare_branch). Audio mixers (FMOD) branch on float compares.
void a64_op_fp_cmp_bcond(A64State *s, const A64Op *op) {
    uint32_t nzcv = a64_fcmp_nzcv(s, op);
    s->nzcv = nzcv;
    A64_BRANCH_IF(a64_cond_ok(nzcv, op->rd));
}

void a64_op_fp_csel(A64State *s, const A64Op *op) {
    uint8_t src = a64_cond_ok(s->nzcv, op->aux) ? op->rn : op->rm;
    if (op->ra == 0u) s->v[op->rd].lo = (uint32_t)s->v[src].lo;
    else              s->v[op->rd].lo = s->v[src].lo;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

void a64_op_fp_mov_imm(A64State *s, const A64Op *op) {
    s->v[op->rd].lo = op->imm;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

void a64_op_fp_cvt(A64State *s, const A64Op *op) {
    bool is_d = (op->ra >> 6) != 0u;
    uint32_t opc = op->ra & 0x3Fu;
    if (!is_d) {
        float a = a64_get_s(s, op->rn);
        if (opc == 5u) { a64_set_d(s, op->rd, (double)a); A64_NEXT(); }
        float r = a;
        switch (opc) {
        case 0u: r = a; break;
        case 1u: { uint32_t u = (uint32_t)s->v[op->rn].lo & 0x7FFFFFFFu; s->v[op->rd].lo = u; s->v[op->rd].hi = 0; A64_NEXT(); }
        case 2u: { uint32_t u = (uint32_t)s->v[op->rn].lo ^ 0x80000000u; s->v[op->rd].lo = u; s->v[op->rd].hi = 0; A64_NEXT(); }
        case 3u: r = sqrtf(a); break;
#if defined(__aarch64__)
        case 8u:  __asm__("frintn %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 9u:  __asm__("frintp %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 10u: __asm__("frintm %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 11u: __asm__("frintz %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 12u: __asm__("frinta %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 14u: __asm__("frintx %s0, %s1" : "=w"(r) : "w"(a)); break;
        case 15u: __asm__("frinti %s0, %s1" : "=w"(r) : "w"(a)); break;
#else
        case 8u: case 14u: case 15u: r = rintf(a); break;
        case 9u:  r = ceilf(a); break;
        case 10u: r = floorf(a); break;
        case 11u: r = truncf(a); break;
        case 12u: r = roundf(a); break;
#endif
        }
        a64_set_s(s, op->rd, r);
    } else {
        double a = a64_get_d(s, op->rn);
        if (opc == 4u) { a64_set_s(s, op->rd, (float)a); A64_NEXT(); }
        double r = a;
        switch (opc) {
        case 0u: r = a; break;
        case 1u: s->v[op->rd].lo = s->v[op->rn].lo & UINT64_C(0x7FFFFFFFFFFFFFFF); s->v[op->rd].hi = 0; A64_NEXT();
        case 2u: s->v[op->rd].lo = s->v[op->rn].lo ^ UINT64_C(0x8000000000000000); s->v[op->rd].hi = 0; A64_NEXT();
        case 3u: r = sqrt(a); break;
#if defined(__aarch64__)
        case 8u:  __asm__("frintn %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 9u:  __asm__("frintp %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 10u: __asm__("frintm %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 11u: __asm__("frintz %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 12u: __asm__("frinta %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 14u: __asm__("frintx %d0, %d1" : "=w"(r) : "w"(a)); break;
        case 15u: __asm__("frinti %d0, %d1" : "=w"(r) : "w"(a)); break;
#else
        case 8u: case 14u: case 15u: r = rint(a); break;
        case 9u:  r = ceil(a); break;
        case 10u: r = floor(a); break;
        case 11u: r = trunc(a); break;
        case 12u: r = round(a); break;
#endif
        }
        a64_set_d(s, op->rd, r);
    }
    A64_NEXT();
}

void a64_op_fp_gpr(A64State *s, const A64Op *op) {
    bool is64 = (op->ra >> 5) != 0u;
    uint32_t ftype = (op->ra >> 3) & 3u;
    uint32_t opcode = op->ra & 7u;
    uint32_t rmode = op->aux;

    // FMOV GPR <-> FPR
    if (opcode == 6u) { // FPR -> GPR
        uint64_t val = (ftype == 2u) ? s->v[op->rn].hi : (ftype == 0u ? (uint32_t)s->v[op->rn].lo : s->v[op->rn].lo);
        s->x[a64_rd_zr(op->rd)] = is64 ? val : (uint32_t)val;
        A64_NEXT();
    }
    if (opcode == 7u) { // GPR -> FPR
        uint64_t val = s->x[a64_rn_zr(op->rn)];
        if (ftype == 2u) { s->v[op->rd].hi = val; }
        else { s->v[op->rd].lo = is64 ? val : (uint32_t)val; s->v[op->rd].hi = 0; }
        A64_NEXT();
    }
    // SCVTF / UCVTF (opcode 2=signed, 3=unsigned, rmode=0)
    if ((opcode == 2u || opcode == 3u) && rmode == 0u) {
        uint64_t v = s->x[a64_rn_zr(op->rn)];
        if (ftype == 0u) {
            float f = (opcode == 2u) ? (is64 ? (float)(int64_t)v : (float)(int32_t)v)
                                     : (is64 ? (float)v : (float)(uint32_t)v);
            a64_set_s(s, op->rd, f);
        } else {
            double d = (opcode == 2u) ? (is64 ? (double)(int64_t)v : (double)(int32_t)v)
                                      : (is64 ? (double)v : (double)(uint32_t)v);
            a64_set_d(s, op->rd, d);
        }
        A64_NEXT();
    }
    // FCVT* (FPR -> GPR): opcode 0=signed, 1=unsigned (rmode 0=N,1=P,2=M,3=Z), opcode 4=AS, 5=AU (rmode=0)
#if defined(__aarch64__)
    uint64_t res = 0;
    uint32_t key = (rmode << 3) | opcode;
    if (ftype == 0u) {
        float a = a64_get_s(s, op->rn);
        if (is64) {
            switch (key) {
            case 0x00u: __asm__("fcvtns %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x01u: __asm__("fcvtnu %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x08u: __asm__("fcvtps %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x09u: __asm__("fcvtpu %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x10u: __asm__("fcvtms %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x11u: __asm__("fcvtmu %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x18u: __asm__("fcvtzs %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x19u: __asm__("fcvtzu %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x04u: __asm__("fcvtas %0, %s1" : "=r"(res) : "w"(a)); break;
            case 0x05u: __asm__("fcvtau %0, %s1" : "=r"(res) : "w"(a)); break;
            }
        } else {
            uint32_t r32 = 0;
            switch (key) {
            case 0x00u: __asm__("fcvtns %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x01u: __asm__("fcvtnu %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x08u: __asm__("fcvtps %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x09u: __asm__("fcvtpu %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x10u: __asm__("fcvtms %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x11u: __asm__("fcvtmu %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x18u: __asm__("fcvtzs %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x19u: __asm__("fcvtzu %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x04u: __asm__("fcvtas %w0, %s1" : "=r"(r32) : "w"(a)); break;
            case 0x05u: __asm__("fcvtau %w0, %s1" : "=r"(r32) : "w"(a)); break;
            }
            res = r32;
        }
    } else {
        double a = a64_get_d(s, op->rn);
        if (is64) {
            switch (key) {
            case 0x00u: __asm__("fcvtns %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x01u: __asm__("fcvtnu %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x08u: __asm__("fcvtps %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x09u: __asm__("fcvtpu %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x10u: __asm__("fcvtms %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x11u: __asm__("fcvtmu %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x18u: __asm__("fcvtzs %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x19u: __asm__("fcvtzu %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x04u: __asm__("fcvtas %0, %d1" : "=r"(res) : "w"(a)); break;
            case 0x05u: __asm__("fcvtau %0, %d1" : "=r"(res) : "w"(a)); break;
            }
        } else {
            uint32_t r32 = 0;
            switch (key) {
            case 0x00u: __asm__("fcvtns %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x01u: __asm__("fcvtnu %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x08u: __asm__("fcvtps %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x09u: __asm__("fcvtpu %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x10u: __asm__("fcvtms %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x11u: __asm__("fcvtmu %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x18u: __asm__("fcvtzs %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x19u: __asm__("fcvtzu %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x04u: __asm__("fcvtas %w0, %d1" : "=r"(r32) : "w"(a)); break;
            case 0x05u: __asm__("fcvtau %w0, %d1" : "=r"(r32) : "w"(a)); break;
            }
            res = r32;
        }
    }
    s->x[a64_rd_zr(op->rd)] = res;
#else
    (void)rmode;
#endif
    A64_NEXT();
}

// ---- Specialised forms of the general handlers above ----
// The decoder (a64_decode_single) picks one of these when an instruction has a common shape: no shift on the
// register operand, a plain shift or extract, one kind of multiply, one size of load. Each computes exactly what
// the general handler computes for that shape, without the general handler's switches. Loads and stores keep the
// general record layout, so a TLB miss tail-calls the general slow function.

// Add, subtract and logic with an unshifted register operand.
A64_INLINE uint64_t a64_set_nz64(A64State *s, uint64_t r) { s->nzcv = a64_flags_nz64(r); return r; }
A64_INLINE uint32_t a64_set_nz32(A64State *s, uint32_t r) { s->nzcv = a64_flags_nz32(r); return r; }
#define A64_RR64(NAME, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t a = s->x[op->rn], b = s->x[op->rm]; \
    s->x[op->rd] = (EXPR); \
    A64_NEXT(); \
}
#define A64_RR32(NAME, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint32_t a = (uint32_t)s->x[op->rn], b = (uint32_t)s->x[op->rm]; \
    s->x[op->rd] = (uint32_t)(EXPR); \
    A64_NEXT(); \
}
A64_RR64(add64_rr, a + b)
A64_RR64(sub64_rr, a - b)
A64_RR64(adds64_rr, a64_adds64(a, b, &s->nzcv))
A64_RR64(subs64_rr, a64_subs64(a, b, &s->nzcv))
A64_RR32(add32_rr, a + b)
A64_RR32(sub32_rr, a - b)
A64_RR32(adds32_rr, a64_adds32(a, b, &s->nzcv))
A64_RR32(subs32_rr, a64_subs32(a, b, &s->nzcv))
A64_RR64(and64_rr, a & b)
A64_RR64(bic64_rr, a & ~b)
A64_RR64(orr64_rr, a | b)
A64_RR64(orn64_rr, a | ~b)
A64_RR64(eor64_rr, a ^ b)
A64_RR64(eon64_rr, a ^ ~b)
A64_RR64(ands64_rr, a64_set_nz64(s, a & b))
A64_RR64(bics64_rr, a64_set_nz64(s, a & ~b))
A64_RR32(and32_rr, a & b)
A64_RR32(bic32_rr, a & ~b)
A64_RR32(orr32_rr, a | b)
A64_RR32(orn32_rr, a | ~b)
A64_RR32(eor32_rr, a ^ b)
A64_RR32(eon32_rr, a ^ ~b)
A64_RR32(ands32_rr, a64_set_nz32(s, a & b))
A64_RR32(bics32_rr, a64_set_nz32(s, a & ~b))

// CMP Xn, Xm ; B.cond (fused, like a64_op_cmp64_reg_bcond, for the unshifted compare).
void a64_op_cmp64_rr_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs64(s->x[op->rn], s->x[op->rm], &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}
void a64_op_cmp32_rr_bcond(A64State *s, const A64Op *op) {
    (void)a64_subs32((uint32_t)s->x[op->rn], (uint32_t)s->x[op->rm], &s->nzcv);
    A64_BRANCH_IF(a64_cond_ok(s->nzcv, op->rd));
}

// UBFM and SBFM (LSL, LSR, ASR, UBFX, SBFX, UBFIZ, SBFIZ, UXTB, SXTW, ...) are all "shift left by rm, then right by
// ra", logically or arithmetically: the left shift puts the field's top bit at the register's top bit.
void a64_op_ubfm64(A64State *s, const A64Op *op) {
    s->x[op->rd] = (s->x[op->rn] << op->rm) >> op->ra;
    A64_NEXT();
}
void a64_op_sbfm64(A64State *s, const A64Op *op) {
    s->x[op->rd] = (uint64_t)((int64_t)(s->x[op->rn] << op->rm) >> op->ra);
    A64_NEXT();
}
void a64_op_ubfm32(A64State *s, const A64Op *op) {
    uint32_t v = (uint32_t)s->x[op->rn];
    s->x[op->rd] = (uint32_t)(v << op->rm) >> op->ra;
    A64_NEXT();
}
void a64_op_sbfm32(A64State *s, const A64Op *op) {
    uint32_t v = (uint32_t)s->x[op->rn];
    s->x[op->rd] = (uint32_t)((int32_t)(v << op->rm) >> op->ra);
    A64_NEXT();
}

// CSEL, CSINC, CSINV, CSNEG: both values are computed and one is selected, without a branch on the guest's flags.
#define A64_CSEL(NAME, TYPE, OTHERWISE) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    TYPE a = (TYPE)s->x[op->rn], b = (TYPE)s->x[op->rm]; \
    TYPE otherwise = (TYPE)(OTHERWISE); \
    s->x[op->rd] = a64_cond_ok(s->nzcv, op->aux) ? a : otherwise; \
    A64_NEXT(); \
}
A64_CSEL(csel64_plain, uint64_t, b)
A64_CSEL(csinc64, uint64_t, b + 1u)
A64_CSEL(csinv64, uint64_t, ~b)
A64_CSEL(csneg64, uint64_t, 0u - b)
A64_CSEL(csel32_plain, uint32_t, b)
A64_CSEL(csinc32, uint32_t, b + 1u)
A64_CSEL(csinv32, uint32_t, ~b)
A64_CSEL(csneg32, uint32_t, 0u - b)

// Multiply and divide, one handler per kind (aux = the addend's register, as in a64_op_mul_div).
A64_INLINE uint64_t a64_sdiv64(uint64_t n, uint64_t m) {
    int64_t a = (int64_t)n, b = (int64_t)m;
    if (b == 0) return 0;
    if (a == INT64_MIN && b == -1) return (uint64_t)INT64_MIN;
    return (uint64_t)(a / b);
}
A64_INLINE uint64_t a64_sdiv32(uint64_t n, uint64_t m) {
    int32_t a = (int32_t)n, b = (int32_t)m;
    if (b == 0) return 0;
    if (a == INT32_MIN && b == -1) return (uint32_t)INT32_MIN;
    return (uint32_t)(a / b);
}
#define A64_MUL(NAME, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t rn = s->x[op->rn], rm = s->x[op->rm], ra = s->x[op->aux]; \
    (void)ra; \
    s->x[op->rd] = (EXPR); \
    A64_NEXT(); \
}
A64_MUL(madd64, ra + rn * rm)
A64_MUL(msub64, ra - rn * rm)
A64_MUL(madd32, (uint32_t)((uint32_t)ra + (uint32_t)rn * (uint32_t)rm))
A64_MUL(msub32, (uint32_t)((uint32_t)ra - (uint32_t)rn * (uint32_t)rm))
A64_MUL(smaddl, ra + (uint64_t)((int64_t)(int32_t)rn * (int64_t)(int32_t)rm))
A64_MUL(smsubl, ra - (uint64_t)((int64_t)(int32_t)rn * (int64_t)(int32_t)rm))
A64_MUL(umaddl, ra + (uint64_t)(uint32_t)rn * (uint64_t)(uint32_t)rm)
A64_MUL(umsubl, ra - (uint64_t)(uint32_t)rn * (uint64_t)(uint32_t)rm)
A64_MUL(smulh, (uint64_t)(((__int128)(int64_t)rn * (__int128)(int64_t)rm) >> 64))
A64_MUL(umulh, (uint64_t)(((__uint128_t)rn * (__uint128_t)rm) >> 64))
A64_MUL(udiv64, rm ? (rn / rm) : 0u)
A64_MUL(udiv32, (uint32_t)rm ? (uint64_t)((uint32_t)rn / (uint32_t)rm) : 0u)
A64_MUL(sdiv64, a64_sdiv64(rn, rm))
A64_MUL(sdiv32, a64_sdiv32(rn, rm))

// Scalar FP: fused multiply-add by kind, double-precision arithmetic and FNMUL by operation.
#define A64_FMA(NAME, TYPE, GET, SET, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    TYPE n = GET(s, op->rn), m = GET(s, op->rm), a = GET(s, op->ra); \
    SET(s, op->rd, (EXPR)); \
    A64_NEXT(); \
}
A64_FMA(fmadd_s, float, a64_get_s, a64_set_s, fmaf(n, m, a))
A64_FMA(fmsub_s, float, a64_get_s, a64_set_s, fmaf(-n, m, a))
A64_FMA(fnmadd_s, float, a64_get_s, a64_set_s, fmaf(-n, m, -a))
A64_FMA(fnmsub_s, float, a64_get_s, a64_set_s, fmaf(n, m, -a))
A64_FMA(fmadd_d, double, a64_get_d, a64_set_d, fma(n, m, a))
A64_FMA(fmsub_d, double, a64_get_d, a64_set_d, fma(-n, m, a))
A64_FMA(fnmadd_d, double, a64_get_d, a64_set_d, fma(-n, m, -a))
A64_FMA(fnmsub_d, double, a64_get_d, a64_set_d, fma(n, m, -a))
#define A64_FP2(NAME, TYPE, GET, SET, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    TYPE a = GET(s, op->rn), b = GET(s, op->rm); \
    SET(s, op->rd, (EXPR)); \
    A64_NEXT(); \
}
A64_FP2(fnmul_s, float, a64_get_s, a64_set_s, -(a * b))
A64_FP2(fmul_d, double, a64_get_d, a64_set_d, a * b)
A64_FP2(fdiv_d, double, a64_get_d, a64_set_d, a / b)
A64_FP2(fadd_d, double, a64_get_d, a64_set_d, a + b)
A64_FP2(fsub_d, double, a64_get_d, a64_set_d, a - b)
A64_FP2(fnmul_d, double, a64_get_d, a64_set_d, -(a * b))

// FCSEL by size.
void a64_op_fcsel_s(A64State *s, const A64Op *op) {
    uint32_t a = (uint32_t)s->v[op->rn].lo, b = (uint32_t)s->v[op->rm].lo;
    s->v[op->rd].lo = a64_cond_ok(s->nzcv, op->aux) ? a : b;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}
void a64_op_fcsel_d(A64State *s, const A64Op *op) {
    uint64_t a = s->v[op->rn].lo, b = s->v[op->rm].lo;
    s->v[op->rd].lo = a64_cond_ok(s->nzcv, op->aux) ? a : b;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

// One-operand scalar FP, by operation. FMOV, FABS and FNEG work on the bits, as the general handler does.
void a64_op_fmov_s(A64State *s, const A64Op *op) { s->v[op->rd].lo = (uint32_t)s->v[op->rn].lo; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fabs_s(A64State *s, const A64Op *op) { s->v[op->rd].lo = (uint32_t)s->v[op->rn].lo & 0x7FFFFFFFu; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fneg_s(A64State *s, const A64Op *op) { s->v[op->rd].lo = (uint32_t)s->v[op->rn].lo ^ 0x80000000u; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fmov_d(A64State *s, const A64Op *op) { s->v[op->rd].lo = s->v[op->rn].lo; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fabs_d(A64State *s, const A64Op *op) { s->v[op->rd].lo = s->v[op->rn].lo & UINT64_C(0x7FFFFFFFFFFFFFFF); s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fneg_d(A64State *s, const A64Op *op) { s->v[op->rd].lo = s->v[op->rn].lo ^ UINT64_C(0x8000000000000000); s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fcvt_s_to_d(A64State *s, const A64Op *op) { a64_set_d(s, op->rd, (double)a64_get_s(s, op->rn)); A64_NEXT(); }
void a64_op_fcvt_d_to_s(A64State *s, const A64Op *op) { a64_set_s(s, op->rd, (float)a64_get_d(s, op->rn)); A64_NEXT(); }

// FMOV between a general and an FP register, and integer to FP conversion. rd/rn already name the x[] slots.
void a64_op_fmov_w_to_s(A64State *s, const A64Op *op) { s->v[op->rd].lo = (uint32_t)s->x[op->rn]; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fmov_x_to_d(A64State *s, const A64Op *op) { s->v[op->rd].lo = s->x[op->rn]; s->v[op->rd].hi = 0; A64_NEXT(); }
void a64_op_fmov_s_to_w(A64State *s, const A64Op *op) { s->x[op->rd] = (uint32_t)s->v[op->rn].lo; A64_NEXT(); }
void a64_op_fmov_d_to_x(A64State *s, const A64Op *op) { s->x[op->rd] = s->v[op->rn].lo; A64_NEXT(); }
void a64_op_scvtf_s_w(A64State *s, const A64Op *op) { a64_set_s(s, op->rd, (float)(int32_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_scvtf_s_x(A64State *s, const A64Op *op) { a64_set_s(s, op->rd, (float)(int64_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_scvtf_d_w(A64State *s, const A64Op *op) { a64_set_d(s, op->rd, (double)(int32_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_scvtf_d_x(A64State *s, const A64Op *op) { a64_set_d(s, op->rd, (double)(int64_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_ucvtf_s_w(A64State *s, const A64Op *op) { a64_set_s(s, op->rd, (float)(uint32_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_ucvtf_s_x(A64State *s, const A64Op *op) { a64_set_s(s, op->rd, (float)s->x[op->rn]); A64_NEXT(); }
void a64_op_ucvtf_d_w(A64State *s, const A64Op *op) { a64_set_d(s, op->rd, (double)(uint32_t)s->x[op->rn]); A64_NEXT(); }
void a64_op_ucvtf_d_x(A64State *s, const A64Op *op) { a64_set_d(s, op->rd, (double)s->x[op->rn]); A64_NEXT(); }

#if defined(__aarch64__)
// FCMP and FCVTZS/FCVTZU with the host's own instructions (the flags and the saturation are the guest's).
A64_INLINE uint32_t a64_fcmp_host_s(float a, float b) {
    uint64_t f;
    __asm__("fcmp %s1, %s2\n\tmrs %0, nzcv" : "=r"(f) : "w"(a), "w"(b) : "cc");
    return (uint32_t)f;
}
A64_INLINE uint32_t a64_fcmp_host_d(double a, double b) {
    uint64_t f;
    __asm__("fcmp %d1, %d2\n\tmrs %0, nzcv" : "=r"(f) : "w"(a), "w"(b) : "cc");
    return (uint32_t)f;
}
void a64_op_fcmp_s(A64State *s, const A64Op *op) { s->nzcv = a64_fcmp_host_s(a64_get_s(s, op->rn), a64_get_s(s, op->rm)); A64_NEXT(); }
void a64_op_fcmp_s_zero(A64State *s, const A64Op *op) { s->nzcv = a64_fcmp_host_s(a64_get_s(s, op->rn), 0.0f); A64_NEXT(); }
void a64_op_fcmp_d(A64State *s, const A64Op *op) { s->nzcv = a64_fcmp_host_d(a64_get_d(s, op->rn), a64_get_d(s, op->rm)); A64_NEXT(); }
void a64_op_fcmp_d_zero(A64State *s, const A64Op *op) { s->nzcv = a64_fcmp_host_d(a64_get_d(s, op->rn), 0.0); A64_NEXT(); }
// ... followed by B.cond (rd = condition, like a64_op_fp_cmp_bcond).
#define A64_FCMP_BCOND(NAME, EXPR) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint32_t nzcv = (EXPR); \
    s->nzcv = nzcv; \
    A64_BRANCH_IF(a64_cond_ok(nzcv, op->rd)); \
}
A64_FCMP_BCOND(fcmp_s_bcond, a64_fcmp_host_s(a64_get_s(s, op->rn), a64_get_s(s, op->rm)))
A64_FCMP_BCOND(fcmp_s_zero_bcond, a64_fcmp_host_s(a64_get_s(s, op->rn), 0.0f))
A64_FCMP_BCOND(fcmp_d_bcond, a64_fcmp_host_d(a64_get_d(s, op->rn), a64_get_d(s, op->rm)))
A64_FCMP_BCOND(fcmp_d_zero_bcond, a64_fcmp_host_d(a64_get_d(s, op->rn), 0.0))

#define A64_FCVTZ(NAME, INSN, RESULT_TYPE, GET, FP_TYPE) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    FP_TYPE a = GET(s, op->rn); \
    RESULT_TYPE r; \
    __asm__(INSN : "=r"(r) : "w"(a)); \
    s->x[op->rd] = r; \
    A64_NEXT(); \
}
A64_FCVTZ(fcvtzs_w_s, "fcvtzs %w0, %s1", uint32_t, a64_get_s, float)
A64_FCVTZ(fcvtzs_x_s, "fcvtzs %0, %s1", uint64_t, a64_get_s, float)
A64_FCVTZ(fcvtzs_w_d, "fcvtzs %w0, %d1", uint32_t, a64_get_d, double)
A64_FCVTZ(fcvtzs_x_d, "fcvtzs %0, %d1", uint64_t, a64_get_d, double)
A64_FCVTZ(fcvtzu_w_s, "fcvtzu %w0, %s1", uint32_t, a64_get_s, float)
A64_FCVTZ(fcvtzu_x_s, "fcvtzu %0, %s1", uint64_t, a64_get_s, float)
A64_FCVTZ(fcvtzu_w_d, "fcvtzu %w0, %d1", uint32_t, a64_get_d, double)
A64_FCVTZ(fcvtzu_x_d, "fcvtzu %0, %d1", uint64_t, a64_get_d, double)
#endif

// LDRH/STRH with an immediate offset (the X, W and B forms are further up).
A64_GPR_LOAD_OP(ldrh_uimm, uint16_t, (uint64_t)v)
A64_GPR_STORE_OP(strh_uimm, uint16_t)

// Pre- and post-indexed loads and stores of one size (record as a64_op_ldst_gpr: mode 1 = post, 2 = pre).
#define A64_GPR_INDEXED_LOAD(NAME, TYPE) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_ldst_gpr); \
    TYPE v; \
    memcpy(&v, p, sizeof(TYPE)); \
    s->x[op->rd] = v; \
    s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
}
#define A64_GPR_INDEXED_STORE(NAME, TYPE) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_ldst_gpr); \
    TYPE v = (TYPE)s->x[op->rd]; \
    memcpy(p, &v, sizeof(TYPE)); \
    s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
}
A64_GPR_INDEXED_LOAD(ldr64_idx, uint64_t)
A64_GPR_INDEXED_LOAD(ldr32_idx, uint32_t)
A64_GPR_INDEXED_LOAD(ldrh_idx, uint16_t)
A64_GPR_INDEXED_LOAD(ldrb_idx, uint8_t)
A64_GPR_INDEXED_STORE(str64_idx, uint64_t)
A64_GPR_INDEXED_STORE(str32_idx, uint32_t)
A64_GPR_INDEXED_STORE(strh_idx, uint16_t)
A64_GPR_INDEXED_STORE(strb_idx, uint8_t)

// Register-offset loads and stores of one size and one kind of index (record as a64_op_ldst_gpr_reg, plus
// imm = the index's left shift): _x = 64-bit index (LSL/SXTX), _sw = sign-extended W, _uw = zero-extended W.
#define A64_GPR_REG_LOAD(NAME, TYPE, EXPR, INDEX) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t va = s->x[op->rn] + ((uint64_t)(INDEX) << op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_ldst_gpr_reg); \
    TYPE v; \
    memcpy(&v, p, sizeof(TYPE)); \
    s->x[op->rd] = (EXPR); \
    A64_NEXT(); \
}
#define A64_GPR_REG_STORE(NAME, TYPE, INDEX) \
void a64_op_##NAME(A64State *s, const A64Op *op) { \
    uint64_t va = s->x[op->rn] + ((uint64_t)(INDEX) << op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, sizeof(TYPE), &p))) A64_GO_SLOW(a64_slow_ldst_gpr_reg); \
    TYPE v = (TYPE)s->x[op->rd]; \
    memcpy(p, &v, sizeof(TYPE)); \
    A64_NEXT(); \
}
#define A64_GPR_REG_OPS(SUFFIX, INDEX) \
A64_GPR_REG_LOAD(ldr64_reg_##SUFFIX, uint64_t, v, INDEX) \
A64_GPR_REG_LOAD(ldr32_reg_##SUFFIX, uint32_t, (uint64_t)v, INDEX) \
A64_GPR_REG_LOAD(ldrsw_reg_##SUFFIX, uint32_t, (uint64_t)(int64_t)(int32_t)v, INDEX) \
A64_GPR_REG_LOAD(ldrh_reg_##SUFFIX, uint16_t, (uint64_t)v, INDEX) \
A64_GPR_REG_LOAD(ldrb_reg_##SUFFIX, uint8_t, (uint64_t)v, INDEX) \
A64_GPR_REG_STORE(str64_reg_##SUFFIX, uint64_t, INDEX) \
A64_GPR_REG_STORE(str32_reg_##SUFFIX, uint32_t, INDEX) \
A64_GPR_REG_STORE(strh_reg_##SUFFIX, uint16_t, INDEX) \
A64_GPR_REG_STORE(strb_reg_##SUFFIX, uint8_t, INDEX)
A64_GPR_REG_OPS(x, s->x[op->rm])
A64_GPR_REG_OPS(sw, (int64_t)(int32_t)s->x[op->rm])
A64_GPR_REG_OPS(uw, (uint32_t)s->x[op->rm])

// LDP/STP of S, D or Q registers (record as a64_op_ldst_vec_pair) and pre/post-indexed LDR/STR of one of them
// (record as a64_op_ldst_vec).
#define A64_VEC_PAIR_OPS(SUFFIX, BYTES) \
void a64_op_ldp_##SUFFIX(A64State *s, const A64Op *op) { \
    uint32_t mode = op->ra & 3u; \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = (mode == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, 2u * BYTES, &p))) A64_GO_SLOW(a64_slow_ldst_vec_pair); \
    A64Vec first = {0, 0}, second = {0, 0}; \
    memcpy(&first, p, BYTES); \
    memcpy(&second, p + BYTES, BYTES); \
    s->v[op->rd] = first; \
    s->v[op->rm] = second; \
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
} \
void a64_op_stp_##SUFFIX(A64State *s, const A64Op *op) { \
    uint32_t mode = op->ra & 3u; \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = (mode == 1u) ? base : (base + op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, 2u * BYTES, &p))) A64_GO_SLOW(a64_slow_ldst_vec_pair); \
    memcpy(p, &s->v[op->rd], BYTES); \
    memcpy(p + BYTES, &s->v[op->rm], BYTES); \
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
} \
void a64_op_ldr_##SUFFIX##_idx(A64State *s, const A64Op *op) { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, BYTES, &p))) A64_GO_SLOW(a64_slow_ldst_vec); \
    A64Vec tmp = {0, 0}; \
    memcpy(&tmp, p, BYTES); \
    s->v[op->rd] = tmp; \
    s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
} \
void a64_op_str_##SUFFIX##_idx(A64State *s, const A64Op *op) { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, BYTES, &p))) A64_GO_SLOW(a64_slow_ldst_vec); \
    memcpy(p, &s->v[op->rd], BYTES); \
    s->x[op->rn] = base + op->imm; \
    A64_NEXT(); \
}
A64_VEC_PAIR_OPS(s, 4)
A64_VEC_PAIR_OPS(d, 8)
A64_VEC_PAIR_OPS(q, 16)

// ---- Pairs of frequent instructions in one handler ----
// When two of these instructions follow each other in a block, the first one's record gets a handler that does
// both (a64_fuse_pairs in a64_decode.c, from the list A64_FUSED_PAIRS): one dispatch less, and what the first
// produces is at hand for the second. The second record stays as it was: a TLB miss in the first half tail-calls
// the first instruction's slow function, which then continues with the second record's own handler, and a miss in
// the second half tail-calls the second's slow function with its own record.
//
// A64_DO_<name> is the body of a64_op_<name>, without the dispatch. Keep the two in step.
#if defined(__aarch64__)
#define A64_BRANCH_OUT_IF(c) do { \
    bool _taken = (c); \
    A64_PROF_TAKEN(op, _taken); \
    if (_taken) A64_JUMP_LINKED(op->aux >> A64_AUX_EXIT_SHIFT); \
} while (0)

#define A64_DO_mov_reg64 { s->x[op->rd] = s->x[op->rn]; }
#define A64_DO_mov_reg32 { s->x[op->rd] = (uint32_t)s->x[op->rn]; }
#define A64_DO_movi64 { s->x[op->rd] = op->imm; }
#define A64_DO_add64_imm { s->x[op->rd] = s->x[op->rn] + op->imm; }
#define A64_DO_sub64_imm { s->x[op->rd] = s->x[op->rn] - op->imm; }
#define A64_DO_add32_imm { s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] + (uint32_t)op->imm); }
#define A64_DO_sub32_imm { s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] - (uint32_t)op->imm); }
#define A64_DO_subs32_imm { s->x[op->rd] = a64_subs32((uint32_t)s->x[op->rn], (uint32_t)op->imm, &s->nzcv); }
#define A64_DO_add64_rr { s->x[op->rd] = s->x[op->rn] + s->x[op->rm]; }
#define A64_DO_add32_rr { s->x[op->rd] = (uint32_t)((uint32_t)s->x[op->rn] + (uint32_t)s->x[op->rm]); }
#define A64_DO_and32_rr { s->x[op->rd] = (uint32_t)s->x[op->rn] & (uint32_t)s->x[op->rm]; }

#define A64_DO_GPR_LOAD(TYPE, EXPR, SLOW) { \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, s->x[op->rn] + op->imm, sizeof(TYPE), &p))) A64_GO_SLOW(SLOW); \
    TYPE v; \
    memcpy(&v, p, sizeof(TYPE)); \
    s->x[op->rd] = (EXPR); \
}
#define A64_DO_GPR_STORE(TYPE, SLOW) { \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, s->x[op->rn] + op->imm, sizeof(TYPE), &p))) A64_GO_SLOW(SLOW); \
    TYPE v = (TYPE)s->x[op->rd]; \
    memcpy(p, &v, sizeof(TYPE)); \
}
#define A64_DO_ldr64_uimm A64_DO_GPR_LOAD(uint64_t, v, a64_slow_ldr64_uimm)
#define A64_DO_ldr32_uimm A64_DO_GPR_LOAD(uint32_t, (uint64_t)v, a64_slow_ldr32_uimm)
#define A64_DO_ldrb_uimm A64_DO_GPR_LOAD(uint8_t, (uint64_t)v, a64_slow_ldrb_uimm)
#define A64_DO_str64_uimm A64_DO_GPR_STORE(uint64_t, a64_slow_str64_uimm)
#define A64_DO_str32_uimm A64_DO_GPR_STORE(uint32_t, a64_slow_str32_uimm)
#define A64_DO_ldp64 { \
    uint32_t mode = op->ra & 3u; \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = (mode == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, 16, &p))) A64_GO_SLOW(a64_slow_ldp64); \
    A64Vec pair; \
    memcpy(&pair, p, 16); \
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm; \
    s->x[op->rd] = pair.lo; \
    s->x[op->rm] = pair.hi; \
}
#define A64_DO_stp64 { \
    uint32_t mode = op->ra & 3u; \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = (mode == 1u) ? base : (base + op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, 16, &p))) A64_GO_SLOW(a64_slow_stp64); \
    A64Vec pair = { s->x[op->rd], s->x[op->rm] }; \
    memcpy(p, &pair, 16); \
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm; \
}
#define A64_DO_ldr_s_uimm { \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, s->x[op->rn] + op->imm, 4, &p))) A64_GO_SLOW(a64_slow_ldr_s_uimm); \
    A64Vec tmp = {0, 0}; \
    memcpy(&tmp, p, 4); \
    s->v[op->rd] = tmp; \
}
#define A64_DO_str_s_uimm { \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, s->x[op->rn] + op->imm, 4, &p))) A64_GO_SLOW(a64_slow_str_s_uimm); \
    memcpy(p, &s->v[op->rd], 4); \
}
#define A64_DO_ldp_s { \
    uint32_t mode = op->ra & 3u; \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = (mode == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, 8, &p))) A64_GO_SLOW(a64_slow_ldst_vec_pair); \
    A64Vec first = {0, 0}, second = {0, 0}; \
    memcpy(&first, p, 4); \
    memcpy(&second, p + 4, 4); \
    s->v[op->rd] = first; \
    s->v[op->rm] = second; \
    if (mode == 1u || mode == 3u) s->x[op->rn] = base + op->imm; \
}
#define A64_DO_ldr_s_idx { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    const uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_read_hit(s, va, 4, &p))) A64_GO_SLOW(a64_slow_ldst_vec); \
    A64Vec tmp = {0, 0}; \
    memcpy(&tmp, p, 4); \
    s->v[op->rd] = tmp; \
    s->x[op->rn] = base + op->imm; \
}
#define A64_DO_str_s_idx { \
    uint64_t base = s->x[op->rn]; \
    uint64_t va = ((op->ra & 3u) == 1u) ? base : (base + op->imm); \
    uint8_t *p; \
    if (A64_UNLIKELY(!a64_tlb_write_hit(s, va, 4, &p))) A64_GO_SLOW(a64_slow_ldst_vec); \
    memcpy(p, &s->v[op->rd], 4); \
    s->x[op->rn] = base + op->imm; \
}
#define A64_DO_fmul_s { a64_set_s(s, op->rd, a64_get_s(s, op->rn) * a64_get_s(s, op->rm)); }
#define A64_DO_fadd_s { a64_set_s(s, op->rd, a64_get_s(s, op->rn) + a64_get_s(s, op->rm)); }
#define A64_DO_fsub_s { a64_set_s(s, op->rd, a64_get_s(s, op->rn) - a64_get_s(s, op->rm)); }
#define A64_DO_fmadd_s { \
    float n = a64_get_s(s, op->rn), m = a64_get_s(s, op->rm), a = a64_get_s(s, op->ra); \
    a64_set_s(s, op->rd, fmaf(n, m, a)); \
}
#define A64_DO_fcmp_s { s->nzcv = a64_fcmp_host_s(a64_get_s(s, op->rn), a64_get_s(s, op->rm)); }
#define A64_DO_fcmp_s_zero { s->nzcv = a64_fcmp_host_s(a64_get_s(s, op->rn), 0.0f); }
#define A64_DO_fcsel_s { \
    uint32_t a = (uint32_t)s->v[op->rn].lo, b = (uint32_t)s->v[op->rm].lo; \
    s->v[op->rd].lo = a64_cond_ok(s->nzcv, op->aux) ? a : b; \
    s->v[op->rd].hi = 0; \
}
#define A64_DO_fmov_w_to_s { s->v[op->rd].lo = (uint32_t)s->x[op->rn]; s->v[op->rd].hi = 0; }
// Branches. Not taken, execution continues after the macro; taken, the handler returns from inside it.
#define A64_DO_cbz64 { A64_BRANCH_OUT_IF(s->x[op->rn] == 0u); }
#define A64_DO_cbz32 { A64_BRANCH_OUT_IF((uint32_t)s->x[op->rn] == 0u); }
#define A64_DO_b_cond { A64_BRANCH_OUT_IF(a64_cond_ok(s->nzcv, op->ra)); }
#define A64_DO_cmp64_rr_bcond { \
    (void)a64_subs64(s->x[op->rn], s->x[op->rm], &s->nzcv); \
    A64_BRANCH_OUT_IF(a64_cond_ok(s->nzcv, op->rd)); \
}
// Block ends: these return, so nothing after them runs.
#define A64_DO_bl { s->x[30] = op->imm + (uint64_t)(int64_t)(int32_t)op->aux; A64_JUMP_LINKED(0); }
#define A64_DO_ret { A64_JUMP_NEXT(s->x[op->rn]); }

#define A64_DEFINE_PAIR(first, second) \
void a64_op_##first##_then_##second(A64State *s, const A64Op *op) { \
    A64_DO_##first \
    op++; \
    A64_PROF_OP(op); \
    A64_DO_##second \
    A64_NEXT(); \
}
A64_FUSED_PAIRS(A64_DEFINE_PAIR)
#endif
