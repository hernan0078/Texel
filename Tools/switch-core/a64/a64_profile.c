// Opt-in profiling for the AArch64 interpreter. Everything here is compiled only with -DA64_PROFILE
// (A64_PROFILE=1 Tools/switch-core/build-cpu.sh ...); a normal build contains none of it and pays nothing.
//
// 1. Counts. Every decoded op record has an execution counter (and conditional branches a taken counter) next to the
//    shared block cache. From those, a64_prof_fold_locked() derives how often each handler ran, each adjacent pair
//    and triple of handlers inside a block, block lengths and how blocks end. TEXEL_A64_PROFILE=<file> rewrites a
//    text report there every 5 s and at exit.
// 2. Slices. TEXEL_A64_RECORD=<file> appends sampled slices of real guest execution: the registers at the start of
//    an a64_run call and every guest page that slice touches, copied at first touch. Tools/switch-interp-test/
//    replay_a64.c runs them again on any build of the interpreter, for timing and for comparing results.
//    TEXEL_A64_RECORD_EVERY=<n> (default 97) records every nth slice of each thread, TEXEL_A64_RECORD_AFTER=<s> and
//    TEXEL_A64_RECORD_UNTIL=<s> bound the time window (seconds since the first slice), TEXEL_A64_RECORD_MAX=<n>
//    (default 3000) the number of slices. The file holds guest code and data: never commit or share it.
#ifdef A64_PROFILE
#include "a64_internal.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

// ---- Totals ----
#define PROF_MAX_CLASSES 1024u
#define PROF_TRIPLE_SLOTS (1u << 19)
#define PROF_MAX_THREADS 128u

typedef struct {
    A64Handler handler;
    uint32_t sub;
} ProfClass;

typedef struct {
    uint32_t key; // class indices packed 10:10:10, +1 so 0 means empty
    uint64_t count;
} ProfTriple;

typedef struct {
    const A64State *state;
    uint64_t insns;
    uint64_t slices;
} ProfThread;

static pthread_mutex_t g_prof_lock = PTHREAD_MUTEX_INITIALIZER;
static ProfClass g_class[PROF_MAX_CLASSES];
static uint32_t g_class_n;
static uint64_t g_class_count[PROF_MAX_CLASSES];
static uint64_t g_class_taken[PROF_MAX_CLASSES];
static uint64_t g_class_last[PROF_MAX_CLASSES]; // times the class was the last op executed in its block
static uint64_t *g_pair;                        // [PROF_MAX_CLASSES * PROF_MAX_CLASSES]
static ProfTriple *g_triple;
static uint64_t g_len_hist[A64_MAX_BLOCK_INSNS + 2u];
static uint64_t g_block_entries, g_ops_run, g_folds, g_triple_dropped;
static ProfThread g_threads[PROF_MAX_THREADS];
static uint64_t g_slices, g_slice_insns, g_slice_end_trap, g_slice_end_error, g_slice_end_other;
static uint64_t g_slice_len_hist[17]; // log2 buckets of instructions per slice
static double g_first_time, g_next_dump;
static const char *g_profile_path;
static int g_env_read;

uint64_t g_a64_prof_interrupts; // slices ended by nx_cpu_request_interrupt (a64_run)
uint64_t g_a64_prof_lookups;    // block entries through the hash table (a64_run), i.e. not through the branch-target table
uint64_t g_a64_prof_resolves;   // TLB misses (a64_resolve_page)

static uint64_t g_decoded_blocks, g_decoded_insns, g_decode_ns, g_cache_resets, g_reset_blocks, g_reset_records;

uint64_t a64_prof_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

void a64_prof_decoded(uint32_t instructions, uint64_t ns) {
    __atomic_fetch_add(&g_decoded_blocks, 1u, __ATOMIC_RELAXED);
    __atomic_fetch_add(&g_decoded_insns, instructions, __ATOMIC_RELAXED);
    __atomic_fetch_add(&g_decode_ns, ns, __ATOMIC_RELAXED);
}

void a64_prof_cache_reset(uint32_t blocks, uint32_t records) {
    g_cache_resets++;
    g_reset_blocks += blocks;
    g_reset_records += records;
}

static double prof_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

// A finer class than the handler where one handler covers several instructions.
static uint32_t prof_subkind(const A64Op *op) {
    A64Handler h = op->handler;
    if (h == a64_op_subs64_imm || h == a64_op_subs32_imm || h == a64_op_adds64_imm || h == a64_op_adds32_imm ||
        h == a64_op_ands64_imm || h == a64_op_ands32_imm)
        return op->rd == A64_REG_XZR_W ? 1u : 0u; // 1 = compare/test form
    if (h == a64_op_subs64_reg || h == a64_op_subs32_reg || h == a64_op_adds64_reg || h == a64_op_adds32_reg)
        return (op->rd == A64_REG_XZR_W ? 1u : 0u) | (op->aux ? 2u : 0u);
    if (h == a64_op_add64_reg || h == a64_op_sub64_reg || h == a64_op_add32_reg || h == a64_op_sub32_reg)
        return op->aux ? (0x10u | op->ra) : 0u; // shifted operand?
    if (h == a64_op_logic64_reg || h == a64_op_logic32_reg)
        return ((uint32_t)op->ra << 2) | (op->aux ? 2u : 0u) | (op->rd == A64_REG_XZR_W ? 1u : 0u);
    if (h == a64_op_bfm64 || h == a64_op_bfm32) {
        uint32_t immr = op->aux >> 8, imms = op->aux & 63u, top = (h == a64_op_bfm64) ? 63u : 31u, pat;
        if (imms == top) pat = 1u;                 // LSR / ASR
        else if (imms + 1u == immr) pat = 2u;      // LSL
        else if (immr == 0u && imms == 7u) pat = 3u;  // xTB
        else if (immr == 0u && imms == 15u) pat = 4u; // xTH
        else if (immr == 0u && imms == 31u) pat = 5u; // xTW
        else if (imms >= immr) pat = 6u;           // xBFX
        else pat = 7u;                             // xBFIZ
        return ((uint32_t)op->ra << 4) | pat;
    }
    if (h == a64_op_mul_div) return ((uint32_t)op->ra << 1) | (op->aux == A64_REG_XZR_R ? 1u : 0u);
    if (h == a64_op_csel64 || h == a64_op_csel32)
        return ((uint32_t)op->ra << 1) | ((op->rn == 31u && op->rm == 31u) ? 1u : 0u);
    if (h == a64_op_ldst_gpr_reg || h == a64_op_ldst_vec_reg) return ((uint32_t)op->ra << 4) | (op->aux & 15u);
    if (h == a64_op_ldp64 || h == a64_op_stp64) return op->ra & 3u;
    if (h == a64_op_atomic_excl || h == a64_op_atomic_ord || h == a64_op_fp_fma_s || h == a64_op_fp_fma_d) return op->aux & 0xFFu;
    if (h == a64_op_fp_gpr) return ((uint32_t)op->ra << 2) | (op->aux & 3u);
    if (h == a64_op_cmp64_imm_bcond || h == a64_op_cmp32_imm_bcond || h == a64_op_cmp64_reg_bcond ||
        h == a64_op_cmp32_reg_bcond || h == a64_op_fp_cmp_bcond)
        return op->rd; // condition
    if (h == a64_op_movi64 || h == a64_op_movk64 || h == a64_op_movk32 || h == a64_op_mov_reg64 || h == a64_op_mov_reg32 ||
        h == a64_op_add64_imm || h == a64_op_sub64_imm || h == a64_op_add32_imm || h == a64_op_sub32_imm ||
        h == a64_op_and64_imm || h == a64_op_orr64_imm || h == a64_op_eor64_imm || h == a64_op_and32_imm ||
        h == a64_op_orr32_imm || h == a64_op_eor32_imm || h == a64_op_extr64 || h == a64_op_extr32 ||
        h == a64_op_ldr64_uimm || h == a64_op_ldr32_uimm || h == a64_op_str64_uimm || h == a64_op_str32_uimm ||
        h == a64_op_ldrb_uimm || h == a64_op_strb_uimm || h == a64_op_ldrsw_uimm ||
        h == a64_op_ldr_s_uimm || h == a64_op_str_s_uimm || h == a64_op_ldr_d_uimm || h == a64_op_str_d_uimm ||
        h == a64_op_ldr_q_uimm || h == a64_op_str_q_uimm || h == a64_op_fp_mov_imm ||
        h == a64_op_b || h == a64_op_bl || h == a64_op_br || h == a64_op_blr || h == a64_op_ret ||
        h == a64_op_cbz64 || h == a64_op_cbnz64 || h == a64_op_cbz32 || h == a64_op_cbnz32 ||
        h == a64_op_tbz || h == a64_op_tbnz || h == a64_op_svc || h == a64_op_fallback || h == a64_op_nop ||
        h == a64_op_block_end || h == a64_op_mrs || h == a64_op_msr || h == a64_op_dczva)
        return 0u;
    return op->ra; // b_cond: condition; generic loads/stores, FP and NEON handlers: their sub-operation
}

static uint32_t prof_class(const A64Op *op) {
    static uint16_t ht[4096];
    uint32_t sub = prof_subkind(op);
    uint32_t h = (uint32_t)((((uintptr_t)op->handler >> 2) * 2654435761u) ^ (sub * 40503u)) & 4095u;
    for (uint32_t probe = 0; probe < 4096u; probe++) {
        uint32_t slot = (h + probe) & 4095u;
        uint32_t idx = ht[slot];
        if (idx == 0u) {
            if (g_class_n >= PROF_MAX_CLASSES - 1u) return PROF_MAX_CLASSES - 1u; // overflow bucket
            g_class[g_class_n].handler = op->handler;
            g_class[g_class_n].sub = sub;
            ht[slot] = (uint16_t)(g_class_n + 1u);
            return g_class_n++;
        }
        if (g_class[idx - 1u].handler == op->handler && g_class[idx - 1u].sub == sub) return idx - 1u;
    }
    return PROF_MAX_CLASSES - 1u;
}

static void prof_add_triple(uint32_t a, uint32_t b, uint32_t c, uint64_t count) {
    uint32_t key = ((a << 20) | (b << 10) | c) + 1u;
    uint32_t h = (key * 2654435761u) >> (32u - 19u);
    for (uint32_t probe = 0; probe < 64u; probe++) {
        ProfTriple *t = &g_triple[(h + probe) & (PROF_TRIPLE_SLOTS - 1u)];
        if (t->key == key || t->key == 0u) {
            t->key = key;
            t->count += count;
            return;
        }
    }
    g_triple_dropped += count;
}

void a64_prof_cache_init(A64BlockCache *cache) {
    cache->prof_exec = calloc(A64_CACHE_MAX_OPS, sizeof(uint64_t));
    cache->prof_taken = calloc(A64_CACHE_MAX_OPS, sizeof(uint64_t));
}

void a64_prof_cache_free(A64BlockCache *cache) {
    pthread_mutex_lock(&cache->lock);
    a64_prof_fold_locked(cache);
    pthread_mutex_unlock(&cache->lock);
    free(cache->prof_exec);
    free(cache->prof_taken);
}

// Adds the per-op counters of every block to the totals and zeroes them. The caller holds cache->lock, so no block
// is added or dropped meanwhile; other threads may still be counting (a few counts can be lost, which is fine here).
void a64_prof_fold_locked(A64BlockCache *cache) {
    if (!cache->prof_exec || !cache->prof_taken) return;
    pthread_mutex_lock(&g_prof_lock);
    if (!g_pair) g_pair = calloc((size_t)PROF_MAX_CLASSES * PROF_MAX_CLASSES, sizeof(uint64_t));
    if (!g_triple) g_triple = calloc(PROF_TRIPLE_SLOTS, sizeof(ProfTriple));
    if (g_pair && g_triple) {
        g_folds++;
        for (uint32_t bi = 0; bi < cache->block_used; bi++) {
            const A64Block *b = &cache->blocks[bi];
            size_t base = (size_t)(b->ops - cache->ops);
            uint64_t entries = cache->prof_exec[base];
            if (entries == 0u) continue;
            g_block_entries += entries;
            uint32_t prev = 0, prev2 = 0;
            uint64_t ran_len = 0; // executed instruction records of this block, summed over entries
            uint32_t last = 0;
            bool have_last = false;
            for (uint32_t i = 0; i < b->op_total; i++) {
                uint64_t n = cache->prof_exec[base + i];
                uint64_t taken = cache->prof_taken[base + i];
                cache->prof_exec[base + i] = 0;
                cache->prof_taken[base + i] = 0;
                if (n == 0u) { prev2 = prev = PROF_MAX_CLASSES; continue; } // fused away or never reached
                uint32_t c = prof_class(&b->ops[i]);
                g_class_count[c] += n;
                g_class_taken[c] += taken;
                if (b->ops[i].handler != a64_op_block_end) { g_ops_run += n; ran_len += n; }
                if (i >= 1u && prev < PROF_MAX_CLASSES) {
                    g_pair[(size_t)prev * PROF_MAX_CLASSES + c] += n;
                    if (i >= 2u && prev2 < PROF_MAX_CLASSES) prof_add_triple(prev2, prev, c, n);
                }
                prev2 = prev;
                prev = c;
                last = c;
                have_last = true;
            }
            if (have_last) g_class_last[last] += entries;
            uint64_t avg = (ran_len + entries / 2u) / entries;
            g_len_hist[avg > A64_MAX_BLOCK_INSNS ? A64_MAX_BLOCK_INSNS + 1u : avg] += entries;
        }
    }
    pthread_mutex_unlock(&g_prof_lock);
}

static const char *prof_class_name(uint32_t c, char *buf, size_t cap) {
    if (c >= g_class_n) { snprintf(buf, cap, "(other)"); return buf; }
    Dl_info info;
    const char *name = NULL;
    if (dladdr((const void *)(uintptr_t)g_class[c].handler, &info) && info.dli_sname &&
        info.dli_saddr == (void *)(uintptr_t)g_class[c].handler) {
        name = info.dli_sname;
        if (name[0] == '_') name++;
        if (strncmp(name, "a64_op_", 7) == 0) name += 7;
    }
    char sub[24] = "";
    if (g_class[c].sub) snprintf(sub, sizeof(sub), ":%x", g_class[c].sub);
    if (name) snprintf(buf, cap, "%s%s", name, sub);
    else snprintf(buf, cap, "fn+0x%lx%s", (unsigned long)((uintptr_t)g_class[c].handler - (uintptr_t)(info.dli_fbase ? info.dli_fbase : 0)), sub);
    return buf;
}

typedef struct {
    uint64_t count;
    uint32_t a, b, c;
} ProfRow;

static int prof_row_cmp(const void *x, const void *y) {
    uint64_t a = ((const ProfRow *)x)->count, b = ((const ProfRow *)y)->count;
    return a < b ? 1 : (a > b ? -1 : 0);
}

static void prof_dump(void) {
    if (!g_profile_path) return;
    char tmp[1100];
    snprintf(tmp, sizeof(tmp), "%s.tmp", g_profile_path);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    pthread_mutex_lock(&g_prof_lock);
    char n1[96], n2[96], n3[96];
    double total = (double)(g_ops_run ? g_ops_run : 1u);
    double seconds = prof_now() - g_first_time;
    fprintf(f, "# a64 profile after %.1f s: %.1fM instructions run, %.1fM block entries (%.2f instructions per block)\n",
            seconds, (double)g_ops_run / 1e6, (double)g_block_entries / 1e6,
            g_block_entries ? (double)g_ops_run / (double)g_block_entries : 0.0);
    fprintf(f, "# block entries through the hash lookup: %.2fM (%.2f%%); TLB misses: %.2fM (%.1f per 1000 instructions)\n",
            (double)g_a64_prof_lookups / 1e6, g_block_entries ? 100.0 * (double)g_a64_prof_lookups / (double)g_block_entries : 0.0,
            (double)g_a64_prof_resolves / 1e6, 1000.0 * (double)g_a64_prof_resolves / total);
    fprintf(f, "# slices: %llu (%.0f instructions each), ended by SVC %llu, by error %llu, by budget or interrupt %llu; interrupts taken %llu\n",
            (unsigned long long)g_slices, g_slices ? (double)g_slice_insns / (double)g_slices : 0.0,
            (unsigned long long)g_slice_end_trap, (unsigned long long)g_slice_end_error,
            (unsigned long long)g_slice_end_other, (unsigned long long)g_a64_prof_interrupts);
    fprintf(f, "# guest memory epoch (map/unmap/retag calls): %u (%.0f per second); folds %llu\n",
            __atomic_load_n(&g_a64_memory_epoch, __ATOMIC_RELAXED),
            seconds > 0 ? (double)__atomic_load_n(&g_a64_memory_epoch, __ATOMIC_RELAXED) / seconds : 0.0,
            (unsigned long long)g_folds);
    fprintf(f, "# block cache: emptied %llu times (%.2f per second), holding %.0f blocks and %.0f records on average; decoded %.2fM blocks, %.2fM instructions in %.2f s (lock waits included)\n",
            (unsigned long long)g_cache_resets, seconds > 0 ? (double)g_cache_resets / seconds : 0.0,
            g_cache_resets ? (double)g_reset_blocks / (double)g_cache_resets : 0.0,
            g_cache_resets ? (double)g_reset_records / (double)g_cache_resets : 0.0,
            (double)g_decoded_blocks / 1e6, (double)g_decoded_insns / 1e6, (double)g_decode_ns / 1e9);
    fprintf(f, "\n[slice length, instructions]\n");
    for (int i = 0; i < 17; i++)
        if (g_slice_len_hist[i]) fprintf(f, "  <%-6u %llu\n", 1u << i, (unsigned long long)g_slice_len_hist[i]);
    fprintf(f, "\n[threads by instructions]\n");
    {
        ProfRow rows[PROF_MAX_THREADS];
        uint32_t n = 0;
        for (uint32_t i = 0; i < PROF_MAX_THREADS; i++)
            if (g_threads[i].state) { rows[n].count = g_threads[i].insns; rows[n].a = i; n++; }
        qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
        for (uint32_t i = 0; i < n && i < 16u; i++)
            fprintf(f, "  %p %6.2f%% %10.1fM instructions %9llu slices\n", (const void *)g_threads[rows[i].a].state,
                    100.0 * (double)rows[i].count / (double)(g_slice_insns ? g_slice_insns : 1u), (double)rows[i].count / 1e6,
                    (unsigned long long)g_threads[rows[i].a].slices);
    }
    fprintf(f, "\n[block length: instructions run per block entry]\n");
    for (uint32_t i = 0; i <= A64_MAX_BLOCK_INSNS + 1u; i++)
        if (g_len_hist[i]) fprintf(f, "  %2u %6.2f%%\n", i, 100.0 * (double)g_len_hist[i] / (double)(g_block_entries ? g_block_entries : 1u));

    ProfRow *rows = malloc(sizeof(ProfRow) * (PROF_MAX_CLASSES > 4096u ? PROF_MAX_CLASSES : 4096u));
    if (rows) {
        uint32_t n = 0;
        for (uint32_t c = 0; c < PROF_MAX_CLASSES; c++)
            if (g_class_count[c]) { rows[n].count = g_class_count[c]; rows[n].a = c; n++; }
        qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
        fprintf(f, "\n[handlers: %% of instructions, name[:sub-kind], and for block ends the %% of block ends and %% taken]\n");
        for (uint32_t i = 0; i < n && i < 160u; i++) {
            uint32_t c = rows[i].a;
            fprintf(f, "  %6.2f%% %-28s", 100.0 * (double)rows[i].count / total, prof_class_name(c, n1, sizeof(n1)));
            if (g_class_last[c])
                fprintf(f, " ends %5.2f%% of blocks, taken %5.1f%%", 100.0 * (double)g_class_last[c] / (double)(g_block_entries ? g_block_entries : 1u),
                        100.0 * (double)g_class_taken[c] / (double)g_class_count[c]);
            fprintf(f, "\n");
        }
        // Handlers summed over sub-kinds.
        {
            A64Handler seen[512];
            uint64_t sums[512];
            uint32_t ns = 0;
            for (uint32_t c = 0; c < g_class_n; c++) {
                uint32_t k = 0;
                while (k < ns && seen[k] != g_class[c].handler) k++;
                if (k == ns) { if (ns >= 512u) continue; seen[ns] = g_class[c].handler; sums[ns] = 0; ns++; }
                sums[k] += g_class_count[c];
            }
            ProfRow hr[512];
            for (uint32_t k = 0; k < ns; k++) { hr[k].count = sums[k]; hr[k].a = k; }
            qsort(hr, ns, sizeof(ProfRow), prof_row_cmp);
            fprintf(f, "\n[handlers summed over sub-kinds]\n");
            for (uint32_t k = 0; k < ns && k < 80u; k++) {
                if (!hr[k].count) break;
                uint32_t c = 0;
                while (c < g_class_n && g_class[c].handler != seen[hr[k].a]) c++;
                uint32_t saved = g_class[c].sub;
                g_class[c].sub = 0;
                fprintf(f, "  %6.2f%% %s\n", 100.0 * (double)hr[k].count / total, prof_class_name(c, n1, sizeof(n1)));
                g_class[c].sub = saved;
            }
        }
        // Pairs
        if (g_pair) {
            n = 0;
            uint64_t floor = 0;
            for (uint32_t a = 0; a < g_class_n; a++) {
                for (uint32_t b = 0; b < g_class_n; b++) {
                    uint64_t cnt = g_pair[(size_t)a * PROF_MAX_CLASSES + b];
                    if (cnt <= floor) continue;
                    if (n < 4096u) { rows[n].count = cnt; rows[n].a = a; rows[n].b = b; n++; }
                    if (n == 4096u) { // keep the larger half
                        qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
                        n = 2048u;
                        floor = rows[n - 1u].count;
                    }
                }
            }
            qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
            fprintf(f, "\n[adjacent pairs inside a block: %% of instructions that are the second of the pair]\n");
            for (uint32_t i = 0; i < n && i < 220u; i++)
                fprintf(f, "  %6.2f%% %s -> %s\n", 100.0 * (double)rows[i].count / total,
                        prof_class_name(rows[i].a, n1, sizeof(n1)), prof_class_name(rows[i].b, n2, sizeof(n2)));
        }
        if (g_triple) {
            n = 0;
            uint64_t floor = 0;
            for (uint32_t i = 0; i < PROF_TRIPLE_SLOTS; i++) {
                if (g_triple[i].key == 0u || g_triple[i].count <= floor) continue;
                uint32_t key = g_triple[i].key - 1u;
                if (n < 4096u) { rows[n].count = g_triple[i].count; rows[n].a = key >> 20; rows[n].b = (key >> 10) & 1023u; rows[n].c = key & 1023u; n++; }
                if (n == 4096u) {
                    qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
                    n = 2048u;
                    floor = rows[n - 1u].count;
                }
            }
            qsort(rows, n, sizeof(ProfRow), prof_row_cmp);
            fprintf(f, "\n[adjacent triples inside a block: %% of instructions that are the third]  (dropped %llu)\n",
                    (unsigned long long)g_triple_dropped);
            for (uint32_t i = 0; i < n && i < 120u; i++)
                fprintf(f, "  %6.2f%% %s -> %s -> %s\n", 100.0 * (double)rows[i].count / total,
                        prof_class_name(rows[i].a, n1, sizeof(n1)), prof_class_name(rows[i].b, n2, sizeof(n2)),
                        prof_class_name(rows[i].c, n3, sizeof(n3)));
        }
        free(rows);
    }
    pthread_mutex_unlock(&g_prof_lock);
    fclose(f);
    rename(tmp, g_profile_path);
}

// ---- Slice recorder ----
#define REC_MAX_PAGES 1024u
#define REC_SET_SIZE 4096u

struct A64Recording {
    uint32_t n_pages;
    uint32_t poisoned;
    uint64_t last_code_page;
    uint64_t set[REC_SET_SIZE]; // page address | 1
    uint64_t vas[REC_MAX_PAGES];
    uint8_t *data;              // REC_MAX_PAGES * 4096
    // Registers at the start of the slice
    uint64_t x[31], sp, pc, tpidr, tpidrro;
    uint32_t nzcv, fpcr, fpsr;
    A64Vec v[32];
};

static struct A64Recording g_rec;
static pthread_mutex_t g_rec_lock = PTHREAD_MUTEX_INITIALIZER;
static const char *g_record_path;
static uint32_t g_record_every = 97u, g_record_max = 3000u, g_recorded;
static double g_record_after, g_record_until = 1e18;

static void rec_add(A64State *s, uint64_t page_va, uintptr_t host_page) {
    struct A64Recording *r = s->rec;
    uint32_t h = (uint32_t)(((page_va >> 12) * UINT64_C(0x9E3779B97F4A7C15)) >> 52) & (REC_SET_SIZE - 1u);
    for (;;) {
        uint64_t e = r->set[h];
        if (e == (page_va | 1u)) return;
        if (e == 0u) break;
        h = (h + 1u) & (REC_SET_SIZE - 1u);
    }
    if (r->n_pages >= REC_MAX_PAGES || !host_page) { r->poisoned = 1; return; }
    r->set[h] = page_va | 1u;
    r->vas[r->n_pages] = page_va;
    memcpy(r->data + (size_t)r->n_pages * 4096u, (const void *)host_page, 4096u);
    r->n_pages++;
}

void a64_prof_touch_page(A64State *s, uint64_t va, uintptr_t host_page) {
    rec_add(s, va & ~4095ULL, host_page);
}

void a64_prof_touch_code(A64State *s, uint64_t pc) {
    uint64_t page = pc & ~4095ULL;
    if (s->rec->last_code_page == page) return;
    s->rec->last_code_page = page;
    rec_add(s, page, a64_peek_host_page(s, page));
}

void a64_prof_poison(A64State *s) {
    if (s->rec) s->rec->poisoned = 1; // the Unicorn fallback reads memory behind the recorder's back
}

static void prof_atexit(void) {
    prof_dump();
}

void a64_prof_slice_begin(A64State *s) {
    if (__builtin_expect(!g_env_read, 0)) {
        pthread_mutex_lock(&g_prof_lock);
        if (!g_env_read) {
            g_first_time = prof_now();
            g_next_dump = g_first_time + 5.0;
            g_profile_path = getenv("TEXEL_A64_PROFILE");
            g_record_path = getenv("TEXEL_A64_RECORD");
            const char *e;
            if ((e = getenv("TEXEL_A64_RECORD_EVERY")) && atoi(e) > 0) g_record_every = (uint32_t)atoi(e);
            if ((e = getenv("TEXEL_A64_RECORD_MAX")) && atoi(e) > 0) g_record_max = (uint32_t)atoi(e);
            if ((e = getenv("TEXEL_A64_RECORD_AFTER"))) g_record_after = atof(e);
            if ((e = getenv("TEXEL_A64_RECORD_UNTIL"))) g_record_until = atof(e);
            if (g_profile_path) atexit(prof_atexit);
            __atomic_store_n(&g_env_read, 1, __ATOMIC_RELEASE);
        }
        pthread_mutex_unlock(&g_prof_lock);
    }
    s->rec = NULL;
    if (!g_record_path || (++s->rec_slices % g_record_every) != 0u || g_recorded >= g_record_max) return;
    double t = prof_now() - g_first_time;
    if (t < g_record_after || t > g_record_until) return;
    if (pthread_mutex_trylock(&g_rec_lock) != 0) return;
    struct A64Recording *r = &g_rec;
    if (!r->data) r->data = malloc((size_t)REC_MAX_PAGES * 4096u);
    if (!r->data) { pthread_mutex_unlock(&g_rec_lock); return; }
    r->n_pages = 0;
    r->poisoned = 0;
    r->last_code_page = 1;
    memset(r->set, 0, sizeof(r->set));
    memcpy(r->x, s->x, sizeof(r->x));
    r->sp = s->x[A64_REG_SP];
    r->pc = s->pc;
    r->tpidr = s->tpidr_el0;
    r->tpidrro = s->tpidrro_el0;
    r->nzcv = s->nzcv;
    r->fpcr = s->fpcr;
    r->fpsr = s->fpsr;
    memcpy(r->v, s->v, sizeof(r->v));
    a64_tlb_invalidate(s); // so the first access to every page takes the slow path, where it is copied
    s->rec = r;
}

void a64_prof_slice_end(A64State *s, int32_t ran) {
    if (s->rec) {
        struct A64Recording *r = s->rec;
        s->rec = NULL;
        if (!r->poisoned && ran > 0 && r->n_pages > 0) {
            FILE *f = fopen(g_record_path, "ab");
            if (f) {
                uint32_t head[4] = {0x53343641u /* "A64S" */, 1u, r->n_pages, (uint32_t)ran};
                uint64_t ids[2] = {(uint64_t)(uintptr_t)s, ((uint64_t)s->trap << 32) | (uint32_t)s->error};
                uint32_t flags[4] = {r->nzcv, r->fpcr, r->fpsr, 0u};
                fwrite(head, sizeof(head), 1, f);
                fwrite(ids, sizeof(ids), 1, f);
                fwrite(r->x, sizeof(r->x), 1, f);
                fwrite(&r->sp, 8, 1, f);
                fwrite(&r->pc, 8, 1, f);
                fwrite(&r->tpidr, 8, 1, f);
                fwrite(&r->tpidrro, 8, 1, f);
                fwrite(flags, sizeof(flags), 1, f);
                fwrite(r->v, sizeof(r->v), 1, f);
                fwrite(r->vas, 8, r->n_pages, f);
                fwrite(r->data, 4096u, r->n_pages, f);
                fclose(f);
                g_recorded++;
            }
        }
        pthread_mutex_unlock(&g_rec_lock);
    }

    // Slice statistics (racy on purpose: these are estimates).
    g_slices++;
    if (ran > 0) g_slice_insns += (uint64_t)ran;
    if (s->error) g_slice_end_error++;
    else if (s->trap) g_slice_end_trap++;
    else g_slice_end_other++;
    uint32_t bucket = 0;
    while (bucket < 16u && (1 << bucket) <= ran) bucket++;
    g_slice_len_hist[bucket]++;
    uint32_t h = (uint32_t)(((uintptr_t)s >> 6) * 2654435761u) % PROF_MAX_THREADS;
    for (uint32_t probe = 0; probe < PROF_MAX_THREADS; probe++) {
        ProfThread *t = &g_threads[(h + probe) % PROF_MAX_THREADS];
        if (t->state == s || t->state == NULL) {
            t->state = s;
            if (ran > 0) t->insns += (uint64_t)ran;
            t->slices++;
            break;
        }
    }

    if (g_profile_path && (g_slices & 63u) == 0u) {
        double now = prof_now();
        if (now >= g_next_dump) {
            bool mine = false;
            pthread_mutex_lock(&g_prof_lock);
            if (now >= g_next_dump) { g_next_dump = now + 5.0; mine = true; }
            pthread_mutex_unlock(&g_prof_lock);
            if (mine && s->cache) {
                pthread_mutex_lock(&s->cache->lock);
                a64_prof_fold_locked(s->cache);
                pthread_mutex_unlock(&s->cache->lock);
                prof_dump();
            }
        }
    }
}

// For tools: fold and write the report now (nx_cpu_profile_dump).
void a64_prof_dump_now(A64State *s) {
    if (s && s->cache) {
        pthread_mutex_lock(&s->cache->lock);
        a64_prof_fold_locked(s->cache);
        pthread_mutex_unlock(&s->cache->lock);
    }
    prof_dump();
}
#else
typedef int a64_profile_unused; // ISO C forbids an empty translation unit
#endif
