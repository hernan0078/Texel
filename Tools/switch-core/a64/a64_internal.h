#ifndef TEXEL_SWITCH_A64_INTERNAL_H
#define TEXEL_SWITCH_A64_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <pthread.h>

#if defined(__clang__)
#define A64_MUSTTAIL __attribute__((musttail))
#else
#define A64_MUSTTAIL
#endif

// Register index conventions inside A64State.x[34]:
//   0..30 : X0..X30
//   31    : XZR (always 0, read-only)
//   32    : XZR write sink (discarded on write, never read)
//   33    : SP
#define A64_REG_XZR_R  31u
#define A64_REG_XZR_W  32u
#define A64_REG_SP     33u

static inline uint8_t a64_rd_zr(uint32_t r) { return r == 31u ? A64_REG_XZR_W : (uint8_t)r; }
static inline uint8_t a64_rd_sp(uint32_t r) { return r == 31u ? A64_REG_SP : (uint8_t)r; }
static inline uint8_t a64_rn_zr(uint32_t r) { return (uint8_t)r; } // 31 is XZR_R (always 0)
static inline uint8_t a64_rn_sp(uint32_t r) { return r == 31u ? A64_REG_SP : (uint8_t)r; }

// Software TLB: direct-mapped 4096 entries (16 MiB reach per table, 64 KiB total).
// tag == (va & ~4095ULL) when valid, or 1 when invalid.
// host == host_page_base - (va & ~4095ULL), so host_ptr = (void *)(va + entry->host).
#define A64_TLB_BITS 12u
#define A64_TLB_SIZE (1u << A64_TLB_BITS)
#define A64_TLB_MASK (A64_TLB_SIZE - 1u)

typedef struct {
    uint64_t tag;
    uintptr_t host;
} A64TlbEntry;

// Per-thread branch-target table (see A64_JUMP_NEXT in a64_exec.c). Since jumps with a fixed target are linked, it
// mostly serves RET, BR and BLR. 16,384 entries (128 KiB per guest thread): in Hollow Knight gameplay a thread has
// several thousand live return addresses, and with 4,096 entries 1.7% of block entries still fell back to the hash
// lookup (0.8% with this size, most of the rest being the first jump of each slice).
#ifndef A64_BTB_BITS
#define A64_BTB_BITS 14u
#endif
#define A64_BTB_SIZE (1u << A64_BTB_BITS)
#define A64_BTB_INDEX(pc) (((pc) >> 2) & (A64_BTB_SIZE - 1u))

typedef struct A64Op A64Op;
typedef struct A64Block A64Block;
typedef struct A64BlockCache A64BlockCache;
typedef struct A64State A64State;

typedef void (*A64Handler)(A64State *s, const A64Op *op);

// 32-byte pre-decoded instruction record (pure read-write data, zero generated code).
struct A64Op {
    A64Handler handler; // 8 bytes
    uint8_t rd;         // 1 byte
    uint8_t rn;         // 1 byte
    uint8_t rm;         // 1 byte
    uint8_t ra;         // 1 byte (4th reg / shift / cond / subop)
    uint32_t aux;       // 4 bytes (extra shift/mask/cond/raw insn)
    uint64_t imm;       // 8 bytes (immediate / mask / branch target / offset)
    uint64_t imm2;      // 8 bytes (linked A64Block* / link_pc / current pc / secondary imm)
};

_Static_assert(sizeof(A64Op) == 32, "A64Op must be 32 bytes");

#define A64_MAX_BLOCK_INSNS 64u
// Conditional branch records keep, in the top byte of aux, how many instructions of their block follow them
// (see A64_BRANCH_IF in a64_exec.c).
#define A64_AUX_EXIT_SHIFT 24u

// A block's records sit together in the op arena: one header record, then the instructions.
//   ops[-1]: header. imm = the block's first guest PC, aux = its instruction count. Never executed.
//   ops[0..]: one record per instruction, and a64_op_block_end last if the block stops without a branch.
// A jump between blocks needs only this header and ops[0], which are neighbours in memory.
struct A64Block {
    uint64_t start_pc;
    uint32_t insn_count;
    uint32_t epoch;
    A64Op *ops; // points into A64BlockCache op arena (ops[-1] is the header)
#ifdef A64_PROFILE
    uint32_t op_total; // records in ops[], including a trailing a64_op_block_end
#endif
};

// ---- Process-shared block cache (a64_decode.c) ----
#define A64_CACHE_HT_BITS   18u // 262,144 block slots (~4 MiB hash table)
#define A64_CACHE_HT_SIZE   (1u << A64_CACHE_HT_BITS)
#define A64_CACHE_HT_MASK   (A64_CACHE_HT_SIZE - 1u)
#define A64_CACHE_MAX_BLOCKS (1u << 17) // 131,072 blocks (~3 MiB)
#define A64_CACHE_MAX_OPS    (1u << 20) // 1,048,576 ops = 32 MiB

struct A64BlockCache {
    const uint64_t *page_table;
    uint64_t page_count;
    unsigned leaf_bits;
    int refcount;
    pthread_mutex_t lock;
    int32_t active_readers;
    int32_t reset_pending;
    uint32_t epoch;
    int64_t flushed_mapping; // newest guest mapping/code generations already covered by a reset
    int64_t flushed_code;
    uint32_t block_used;
    uint32_t op_used;
    A64Block *blocks;
    A64Op *ops;
    A64Block **ht; // open-addressed table of A64Block* (published with atomic release)
#ifdef A64_PROFILE
    uint64_t *prof_exec;  // times each op record ran (a64_profile.c)
    uint64_t *prof_taken; // times each conditional branch record was taken
#endif
};

typedef bool (*a64_track_fn)(void *, uint64_t, int);
typedef uint64_t (*a64_counter_fn)(void *, int);
// Fallback: execute exactly 1 instruction at s->pc via Unicorn (returns 0 on OK, nonzero on error).
typedef int (*a64_fallback_fn)(A64State *s, uint32_t insn);

typedef struct {
    uint64_t lo;
    uint64_t hi;
} A64Vec;

// Diagnostic builds (-DA64_DIAG) keep a ring of each thread's recent events and check invariants that normal builds
// assume: see A64_EVENT, a64_diag_guard and a64_diag_log in a64_exec.c.
#define A64_DIAG_EVENTS 1024u
enum {
    A64_EV_LOOKUP = 1,   // block entered from the slice loop
    A64_EV_BTB,          // block entered through the branch target buffer
    A64_EV_SVC,          // slice ended at a supervisor call (pc: the SVC)
    A64_EV_FALLBACK,     // one instruction ran in Unicorn (info: the instruction)
    A64_EV_RUN,          // slice started (info: cache epoch)
    A64_EV_INTERRUPT,    // slice ended by an interrupt request
    A64_EV_MEMORY,       // TLBs dropped after a memory epoch change
    A64_EV_EXIT,         // slice ended (info: trap, error)
    A64_EV_GUARD,        // a block's ops didn't belong to the PC it was entered for (info: the PC they belong to)
    A64_EV_LINK,         // block entered through a link in the jumping record
};

struct A64State {
    // Hot execution state first (L1 cache friendly)
    uint64_t x[34];       // 0..30 = X0..X30, 31 = 0 (XZR), 32 = sink, 33 = SP
    uint64_t pc;
    uint32_t nzcv;        // bits 31:28 (N, Z, C, V)
    uint32_t fpcr;
    uint32_t fpsr;
    int32_t budget;       // remaining instruction budget for this nx_cpu_run slice
    uint64_t tpidr_el0;
    uint64_t tpidrro_el0;
    uint32_t trap;        // 0 = normal, 2 = SVC, 1 = fault/error
    int32_t error;        // uc_err-compatible error code (0 = OK)
    uint64_t fault_addr;
    uint32_t single_step; // 1 when running single-instruction step
    int32_t test_budget;  // instruction budget for the next a64_run call instead of the usual slice (nx_cpu_run_for)
    uint32_t cache_epoch; // local snapshot of shared cache epoch
    uint32_t attention_seen; // g_a64_attention when this thread last looked at its interrupt flag and the memory epoch

    // 128-bit SIMD/FP registers (16-byte aligned)
    _Alignas(16) A64Vec v[32];

    // Exclusive monitor for LDXR/LDAXR/STXR/STLXR/LDXP/STXP
    uint64_t excl_va;
    uint64_t excl_val_lo;
    uint64_t excl_val_hi;
    uint8_t excl_size; // 0 = invalid, 1/2/4/8/16 = active
    uint32_t excl_slot; // global monitor slot of the reserved host granule (a64_op_atomic_excl)
    uint32_t excl_tag;  // that slot's write count when the reservation was taken

    // Memory table & callbacks (from Horizon MemoryManager)
    const uint64_t *page_table;
    uint64_t page_count;
    unsigned leaf_bits;
    void *owner;
    a64_track_fn track;
    a64_counter_fn counter;

    // Fallback hook (Unicorn 1-step)
    a64_fallback_fn fallback;
    void *fallback_opaque;

    // Shared block cache
    A64BlockCache *cache;

    // Snapshot of g_a64_memory_epoch this thread's TLBs were filled under (a64_check_memory_epoch).
    uint32_t memory_epoch;
    // Set from another host thread (nx_cpu_request_interrupt) to end the current slice at the next block, so a
    // thread the kernel pauses or reschedules really stops before its registers and stack are read.
    uint32_t interrupt_requested;

#ifdef A64_PROFILE
    // Opt-in profiling build (a64_profile.c): per-op counters of the shared cache, and the slice recorder.
    const A64Op *prof_ops;
    uint64_t *prof_exec;
    uint64_t *prof_taken;
    struct A64Recording *rec; // non-NULL while this slice is being recorded
    uint64_t rec_slices;
#endif

    // Last block entry PCs of this thread, written to the fault report (a64_run).
    uint64_t trail[64];
    uint32_t trail_pos;

#ifdef A64_DIAG
    // Diagnostic builds (-DA64_DIAG): this thread's recent events, written to the fault report, and what is needed to
    // notice another host thread reading or writing the registers while this one runs guest code.
    struct { uint64_t pc; uint64_t info; } ev[A64_DIAG_EVENTS];
    uint32_t ev_pos;
    uint32_t in_run;
    void *run_thread;
#endif

    // Fast per-thread direct-mapped TLBs & BTB (placed at end to keep hot regs compact)
    A64TlbEntry tlb_r[A64_TLB_SIZE];
    A64TlbEntry tlb_w[A64_TLB_SIZE];
    // Branch-target table: first record of the block last entered at a PC with this index, or the empty block.
    const A64Op *btb[A64_BTB_SIZE];
};

// Condition check lookup table: bit i set iff cond passes for (nzcv >> 28) == i.
// N=bit3(8), Z=bit2(4), C=bit1(2), V=bit0(1).
static inline bool a64_cond_ok(uint32_t nzcv, uint32_t cond) {
    static const uint16_t lut[16] = {
        0xF0F0u, // 0x0 EQ: Z==1
        0x0F0Fu, // 0x1 NE: Z==0
        0xCCCCu, // 0x2 CS/HS: C==1
        0x3333u, // 0x3 CC/LO: C==0
        0xFF00u, // 0x4 MI: N==1
        0x00FFu, // 0x5 PL: N==0
        0xAAAAu, // 0x6 VS: V==1
        0x5555u, // 0x7 VC: V==0
        0x0C0Cu, // 0x8 HI: C==1 && Z==0
        0xF3F3u, // 0x9 LS: !(C==1 && Z==0)
        0xAA55u, // 0xA GE: N==V
        0x55AAu, // 0xB LT: N!=V
        0x0A05u, // 0xC GT: Z==0 && N==V
        0xF5FAu, // 0xD LE: Z==1 || N!=V
        0xFFFFu, // 0xE AL
        0xFFFFu, // 0xF NV (treated as always in A64)
    };
    return ((lut[cond & 15u] >> (nzcv >> 28)) & 1u) != 0;
}

// Host-accelerated exact AArch64 flag computation on Apple Silicon ARM64.
#if defined(__aarch64__)
static inline uint64_t a64_adds64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t res, f;
    __asm__("adds %0, %2, %3\n\tmrs %1, nzcv" : "=&r"(res), "=r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint64_t a64_subs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t res, f;
    __asm__("subs %0, %2, %3\n\tmrs %1, nzcv" : "=&r"(res), "=r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint32_t a64_adds32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t res;
    uint64_t f;
    __asm__("adds %w0, %w2, %w3\n\tmrs %1, nzcv" : "=&r"(res), "=r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint32_t a64_subs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t res;
    uint64_t f;
    __asm__("subs %w0, %w2, %w3\n\tmrs %1, nzcv" : "=&r"(res), "=r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint64_t a64_adcs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t res, f = *nzcv;
    __asm__("msr nzcv, %1\n\tadcs %0, %2, %3\n\tmrs %1, nzcv" : "=&r"(res), "+r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint64_t a64_sbcs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t res, f = *nzcv;
    __asm__("msr nzcv, %1\n\tsbcs %0, %2, %3\n\tmrs %1, nzcv" : "=&r"(res), "+r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint32_t a64_adcs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t res;
    uint64_t f = *nzcv;
    __asm__("msr nzcv, %1\n\tadcs %w0, %w2, %w3\n\tmrs %1, nzcv" : "=&r"(res), "+r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
static inline uint32_t a64_sbcs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t res;
    uint64_t f = *nzcv;
    __asm__("msr nzcv, %1\n\tsbcs %w0, %w2, %w3\n\tmrs %1, nzcv" : "=&r"(res), "+r"(f) : "r"(a), "r"(b) : "cc");
    *nzcv = (uint32_t)f;
    return res;
}
#else
static inline uint64_t a64_adds64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t r = a + b;
    uint32_t n = (uint32_t)(r >> 63) << 31;
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (r < a) ? (1u << 29) : 0;
    uint32_t v = (((~(a ^ b)) & (a ^ r)) >> 63) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint64_t a64_subs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    uint64_t r = a - b;
    uint32_t n = (uint32_t)(r >> 63) << 31;
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (a >= b) ? (1u << 29) : 0;
    uint32_t v = (((a ^ b) & (a ^ r)) >> 63) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint32_t a64_adds32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t r = a + b;
    uint32_t n = (r & 0x80000000u);
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (r < a) ? (1u << 29) : 0;
    uint32_t v = (((~(a ^ b)) & (a ^ r)) >> 31) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint32_t a64_subs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    uint32_t r = a - b;
    uint32_t n = (r & 0x80000000u);
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (a >= b) ? (1u << 29) : 0;
    uint32_t v = (((a ^ b) & (a ^ r)) >> 31) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint64_t a64_adcs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    unsigned cin = (*nzcv >> 29) & 1u;
    __uint128_t sum = (__uint128_t)a + (__uint128_t)b + cin;
    uint64_t r = (uint64_t)sum;
    uint32_t n = (uint32_t)(r >> 63) << 31;
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (sum >> 64) ? (1u << 29) : 0;
    uint32_t v = (((~(a ^ b)) & (a ^ r)) >> 63) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint64_t a64_sbcs64(uint64_t a, uint64_t b, uint32_t *nzcv) {
    return a64_adcs64(a, ~b, nzcv);
}
static inline uint32_t a64_adcs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    unsigned cin = (*nzcv >> 29) & 1u;
    uint64_t sum = (uint64_t)a + (uint64_t)b + cin;
    uint32_t r = (uint32_t)sum;
    uint32_t n = (r & 0x80000000u);
    uint32_t z = (r == 0) ? (1u << 30) : 0;
    uint32_t c = (sum >> 32) ? (1u << 29) : 0;
    uint32_t v = (((~(a ^ b)) & (a ^ r)) >> 31) ? (1u << 28) : 0;
    *nzcv = n | z | c | v;
    return r;
}
static inline uint32_t a64_sbcs32(uint32_t a, uint32_t b, uint32_t *nzcv) {
    return a64_adcs32(a, ~b, nzcv);
}
#endif

static inline uint32_t a64_flags_nz64(uint64_t r) {
    return ((uint32_t)(r >> 63) << 31) | (r == 0 ? (1u << 30) : 0u);
}
static inline uint32_t a64_flags_nz32(uint32_t r) {
    return (r & 0x80000000u) | (r == 0 ? (1u << 30) : 0u);
}

static inline uint64_t a64_ror64(uint64_t v, unsigned s) {
    s &= 63u;
    return s ? ((v >> s) | (v << (64u - s))) : v;
}
static inline uint32_t a64_ror32(uint32_t v, unsigned s) {
    s &= 31u;
    return s ? ((v >> s) | (v << (32u - s))) : v;
}

static inline int64_t a64_sext(uint64_t val, unsigned bits) {
    unsigned shift = 64u - bits;
    return (int64_t)(val << shift) >> shift;
}

// Page-table & slow memory helpers (implemented in a64_exec.c)
bool a64_fetch_insn(A64State *s, uint64_t pc, uint32_t *out);
bool a64_read_slow(A64State *s, uint64_t va, void *out, unsigned size);
bool a64_write_slow(A64State *s, uint64_t va, const void *val, unsigned size);
bool a64_translate_atomic(A64State *s, uint64_t va, bool write, void **host_out);

static inline bool a64_load8(A64State *s, uint64_t va, uint8_t *out) {
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == (va & ~4095ULL), 1)) {
        *out = *(const uint8_t *)(uintptr_t)(va + e->host);
        return true;
    }
    return a64_read_slow(s, va, out, 1);
}
static inline bool a64_load16(A64State *s, uint64_t va, uint16_t *out) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 1u) & ~4095ULL), 1)) {
        memcpy(out, (const void *)(uintptr_t)(va + e->host), 2);
        return true;
    }
    return a64_read_slow(s, va, out, 2);
}
static inline bool a64_load32(A64State *s, uint64_t va, uint32_t *out) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 3u) & ~4095ULL), 1)) {
        memcpy(out, (const void *)(uintptr_t)(va + e->host), 4);
        return true;
    }
    return a64_read_slow(s, va, out, 4);
}
static inline bool a64_load64(A64State *s, uint64_t va, uint64_t *out) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 7u) & ~4095ULL), 1)) {
        memcpy(out, (const void *)(uintptr_t)(va + e->host), 8);
        return true;
    }
    return a64_read_slow(s, va, out, 8);
}
static inline bool a64_load128(A64State *s, uint64_t va, A64Vec *out) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 15u) & ~4095ULL), 1)) {
        memcpy(out, (const void *)(uintptr_t)(va + e->host), 16);
        return true;
    }
    return a64_read_slow(s, va, out, 16);
}

static inline bool a64_store8(A64State *s, uint64_t va, uint8_t val) {
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == (va & ~4095ULL), 1)) {
        *(uint8_t *)(uintptr_t)(va + e->host) = val;
        return true;
    }
    return a64_write_slow(s, va, &val, 1);
}
static inline bool a64_store16(A64State *s, uint64_t va, uint16_t val) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 1u) & ~4095ULL), 1)) {
        memcpy((void *)(uintptr_t)(va + e->host), &val, 2);
        return true;
    }
    return a64_write_slow(s, va, &val, 2);
}
static inline bool a64_store32(A64State *s, uint64_t va, uint32_t val) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 3u) & ~4095ULL), 1)) {
        memcpy((void *)(uintptr_t)(va + e->host), &val, 4);
        return true;
    }
    return a64_write_slow(s, va, &val, 4);
}
static inline bool a64_store64(A64State *s, uint64_t va, uint64_t val) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 7u) & ~4095ULL), 1)) {
        memcpy((void *)(uintptr_t)(va + e->host), &val, 8);
        return true;
    }
    return a64_write_slow(s, va, &val, 8);
}
static inline bool a64_store128(A64State *s, uint64_t va, const A64Vec *val) {
    // One compare covers the page and the crossing: an access that runs into the next page can't match this tag.
    const A64TlbEntry *e = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
    if (__builtin_expect(e->tag == ((va + 15u) & ~4095ULL), 1)) {
        memcpy((void *)(uintptr_t)(va + e->host), val, 16);
        return true;
    }
    return a64_write_slow(s, va, val, 16);
}

// Guest memory epoch: bumped (nx_cpu_memory_changed_range) whenever any guest page is mapped, unmapped or
// reprotected for tracking. Each thread compares it at every block entry and, when it moved, drops its TLB entries
// for the pages that changed, so no thread keeps using a host page or a tracking-free fast path that another
// thread has just changed. Before this, a thread only refreshed its TLB between 32,768-instruction slices: Mono's
// garbage collector in TMNT: Shredder's Revenge remaps heap pages while other threads run, and those threads read
// zeros through stale entries (null vtables).
//
// Which pages: every change is logged with its page range under the epoch it creates (a64_memory_changed), and a
// thread that finds a new epoch drops the entries inside the ranges logged since the epoch it last saw
// (a64_memory_sync). An entry outside every one of those ranges was filled from a page-table entry that has not
// been written since (the three writers, Map, Unmap and TrackingReprotect in MemoryManager.cs, each log the pages
// they write), so filling it again would produce the same entry: keeping it is the same as the full drop this
// replaced. A thread too far behind for the log drops everything. Hollow Knight changes tracking 480 times a
// second, a few pages at a time; each of those used to cost every thread its whole TLB twice (here and at the
// start of its next slice).
// Hidden: handlers then read these with one load instead of going through the dynamic library's symbol table.
#define A64_HIDDEN __attribute__((visibility("hidden")))
extern A64_HIDDEN uint32_t g_a64_memory_epoch;
// Bumped after anything a running thread must notice at its next block: an interrupt request for any thread
// (nx_cpu_request_interrupt, after setting that thread's flag) and a guest memory change (nx_cpu_memory_changed, after
// bumping the memory epoch). A block-to-block jump compares it with the thread's attention_seen: one load covers
// both conditions, and a64_run's loop then looks at the thread's own flag and the memory epoch.
extern A64_HIDDEN uint32_t g_a64_attention;
void a64_tlb_invalidate(A64State *s);
void a64_btb_flush(A64State *s);
// Logs a change to guest pages [first_page, first_page + page_count), starts a new memory epoch and bumps the
// attention counter. page_count = UINT64_MAX: everything.
void a64_memory_changed(uint64_t first_page, uint64_t page_count);
void a64_memory_sync(A64State *s, uint32_t epoch);
static inline void a64_check_memory_epoch(A64State *s) {
    uint32_t epoch = __atomic_load_n(&g_a64_memory_epoch, __ATOMIC_ACQUIRE);
    if (__builtin_expect(epoch != s->memory_epoch, 0)) a64_memory_sync(s, epoch);
}

// ---- Opt-in profiling (-DA64_PROFILE; nothing is compiled in otherwise). See a64_profile.c. ----
#ifdef A64_PROFILE
#define A64_PROF_OP(o) do { size_t _pi = (size_t)((o) - s->prof_ops); if (_pi < A64_CACHE_MAX_OPS) s->prof_exec[_pi]++; } while (0)
#define A64_PROF_TAKEN(o, t) do { size_t _pi = (size_t)((o) - s->prof_ops); if ((t) && _pi < A64_CACHE_MAX_OPS) s->prof_taken[_pi]++; } while (0)
#define A64_PROF_BLOCK(pc) do { if (__builtin_expect(s->rec != NULL, 0)) a64_prof_touch_code(s, (pc)); } while (0)
void a64_prof_cache_init(A64BlockCache *cache);
void a64_prof_cache_free(A64BlockCache *cache);
void a64_prof_fold_locked(A64BlockCache *cache); // cache->lock held; adds the per-op counters to the totals and zeroes them
void a64_prof_slice_begin(A64State *s);
void a64_prof_slice_end(A64State *s, int32_t ran);
void a64_prof_touch_page(A64State *s, uint64_t va, uintptr_t host_page);
void a64_prof_touch_code(A64State *s, uint64_t pc);
void a64_prof_poison(A64State *s);
uintptr_t a64_peek_host_page(const A64State *s, uint64_t va);
void a64_prof_dump_now(A64State *s);
uint64_t a64_prof_now_ns(void);
void a64_prof_decoded(uint32_t instructions, uint64_t ns);       // one block decoded and stored
void a64_prof_cache_reset(uint32_t blocks, uint32_t records);    // the shared cache is about to be emptied
extern uint64_t g_a64_prof_interrupts, g_a64_prof_lookups, g_a64_prof_resolves;
#define A64_PROF_COUNT(counter) ((counter)++)
#else
#define A64_PROF_COUNT(counter) ((void)0)
#define A64_PROF_OP(o) ((void)0)
#define A64_PROF_TAKEN(o, t) ((void)0)
#define A64_PROF_BLOCK(pc) ((void)0)
#endif

// Block cache API (a64_decode.c)
A64BlockCache *a64_cache_acquire(const uint64_t *page_table, uint64_t page_count, unsigned leaf_bits);
void a64_cache_release(A64BlockCache *cache);
void a64_cache_invalidate(A64BlockCache *cache);
void a64_cache_invalidate_generation(A64BlockCache *cache, int64_t mapping, int64_t code);
uint32_t a64_cache_epoch(const A64BlockCache *cache);
A64Block *a64_cache_lookup_or_decode(A64State *s, uint64_t pc);
bool a64_decode_single(uint64_t pc, uint32_t insn, A64Op *op, bool *ends_block);

// Execution API (a64_exec.c)
void a64_state_init(A64State *s, const uint64_t *page_table, uint64_t page_count, unsigned leaf_bits,
                    void *owner, a64_track_fn track, a64_counter_fn counter,
                    a64_fallback_fn fallback, void *fallback_opaque);
void a64_state_destroy(A64State *s);
void a64_tlb_flush(A64State *s);
int a64_run(A64State *s, uint64_t pc, uint32_t limit, uint32_t *trap, uint64_t *fault);
void a64_record_fallback(uint32_t insn);
uint64_t a64_native_insns(void);
void a64_dump_fallback_stats(void);

// ---- Handler declarations (implemented in a64_exec.c) ----
// Control / Block end
void a64_op_nop(A64State *s, const A64Op *op);
void a64_op_block_end(A64State *s, const A64Op *op);
void a64_op_b(A64State *s, const A64Op *op);
void a64_op_bl(A64State *s, const A64Op *op);
void a64_op_br(A64State *s, const A64Op *op);
void a64_op_blr(A64State *s, const A64Op *op);
void a64_op_ret(A64State *s, const A64Op *op);
void a64_op_b_cond(A64State *s, const A64Op *op);
void a64_op_cbz64(A64State *s, const A64Op *op);
void a64_op_cbnz64(A64State *s, const A64Op *op);
void a64_op_cbz32(A64State *s, const A64Op *op);
void a64_op_cbnz32(A64State *s, const A64Op *op);
void a64_op_tbz(A64State *s, const A64Op *op);
void a64_op_tbnz(A64State *s, const A64Op *op);
void a64_op_svc(A64State *s, const A64Op *op);
void a64_op_fallback(A64State *s, const A64Op *op);

// Moves & PC-relative
void a64_op_movi64(A64State *s, const A64Op *op); // rd = imm (ADRP, ADR, MOVZ, MOVN, ORR #imm, etc.)
void a64_op_movk64(A64State *s, const A64Op *op);
void a64_op_movk32(A64State *s, const A64Op *op);
void a64_op_mov_reg64(A64State *s, const A64Op *op);
void a64_op_mov_reg32(A64State *s, const A64Op *op);

// Integer Arithmetic (Immediate)
void a64_op_add64_imm(A64State *s, const A64Op *op);
void a64_op_adds64_imm(A64State *s, const A64Op *op);
void a64_op_sub64_imm(A64State *s, const A64Op *op);
void a64_op_subs64_imm(A64State *s, const A64Op *op);
void a64_op_add32_imm(A64State *s, const A64Op *op);
void a64_op_adds32_imm(A64State *s, const A64Op *op);
void a64_op_sub32_imm(A64State *s, const A64Op *op);
void a64_op_subs32_imm(A64State *s, const A64Op *op);

// Integer Arithmetic (Shifted / Extended Register)
void a64_op_add64_reg(A64State *s, const A64Op *op);
void a64_op_adds64_reg(A64State *s, const A64Op *op);
void a64_op_sub64_reg(A64State *s, const A64Op *op);
void a64_op_subs64_reg(A64State *s, const A64Op *op);
void a64_op_add32_reg(A64State *s, const A64Op *op);
void a64_op_adds32_reg(A64State *s, const A64Op *op);
void a64_op_sub32_reg(A64State *s, const A64Op *op);
void a64_op_subs32_reg(A64State *s, const A64Op *op);
void a64_op_cmp64_imm_bcond(A64State *s, const A64Op *op);
void a64_op_cmp32_imm_bcond(A64State *s, const A64Op *op);
void a64_op_cmp64_reg_bcond(A64State *s, const A64Op *op);
void a64_op_cmp32_reg_bcond(A64State *s, const A64Op *op);
void a64_op_addsub64_ext(A64State *s, const A64Op *op);
void a64_op_addsub32_ext(A64State *s, const A64Op *op);
void a64_op_adc_sbc(A64State *s, const A64Op *op);

// Logical (Immediate & Shifted Register)
void a64_op_and64_imm(A64State *s, const A64Op *op);
void a64_op_ands64_imm(A64State *s, const A64Op *op);
void a64_op_orr64_imm(A64State *s, const A64Op *op);
void a64_op_eor64_imm(A64State *s, const A64Op *op);
void a64_op_and32_imm(A64State *s, const A64Op *op);
void a64_op_ands32_imm(A64State *s, const A64Op *op);
void a64_op_orr32_imm(A64State *s, const A64Op *op);
void a64_op_eor32_imm(A64State *s, const A64Op *op);
void a64_op_logic64_reg(A64State *s, const A64Op *op);
void a64_op_logic32_reg(A64State *s, const A64Op *op);

// Shifts, Bitfield, Extract, Misc Data Processing
void a64_op_shift64(A64State *s, const A64Op *op);
void a64_op_crc32(A64State *s, const A64Op *op);
void a64_op_shift32(A64State *s, const A64Op *op);
void a64_op_bfm64(A64State *s, const A64Op *op);
void a64_op_bfm32(A64State *s, const A64Op *op);
void a64_op_extr64(A64State *s, const A64Op *op);
void a64_op_extr32(A64State *s, const A64Op *op);
void a64_op_mul_div(A64State *s, const A64Op *op);
void a64_op_csel64(A64State *s, const A64Op *op);
void a64_op_csel32(A64State *s, const A64Op *op);
void a64_op_ccmp(A64State *s, const A64Op *op);
void a64_op_bitops(A64State *s, const A64Op *op);

// Loads & Stores (GPR)
void a64_op_ldr64_uimm(A64State *s, const A64Op *op);
void a64_op_ldr32_uimm(A64State *s, const A64Op *op);
void a64_op_str64_uimm(A64State *s, const A64Op *op);
void a64_op_str32_uimm(A64State *s, const A64Op *op);
void a64_op_ldrb_uimm(A64State *s, const A64Op *op);
void a64_op_strb_uimm(A64State *s, const A64Op *op);
void a64_op_ldrsw_uimm(A64State *s, const A64Op *op);
void a64_op_ldst_gpr(A64State *s, const A64Op *op);
void a64_op_ldst_gpr_reg(A64State *s, const A64Op *op);
void a64_op_ldp64(A64State *s, const A64Op *op);
void a64_op_stp64(A64State *s, const A64Op *op);
void a64_op_ldst_pair(A64State *s, const A64Op *op);
void a64_op_ldr_lit(A64State *s, const A64Op *op);

// Loads & Stores (FP/SIMD)
void a64_op_ldr_s_uimm(A64State *s, const A64Op *op);
void a64_op_str_s_uimm(A64State *s, const A64Op *op);
void a64_op_ldr_d_uimm(A64State *s, const A64Op *op);
void a64_op_str_d_uimm(A64State *s, const A64Op *op);
void a64_op_ldr_q_uimm(A64State *s, const A64Op *op);
void a64_op_str_q_uimm(A64State *s, const A64Op *op);
void a64_op_ldst_vec(A64State *s, const A64Op *op);
void a64_op_ldst_vec_reg(A64State *s, const A64Op *op);
void a64_op_ldr_s_reg(A64State *s, const A64Op *op);
void a64_op_str_s_reg(A64State *s, const A64Op *op);
void a64_op_ldr_d_reg(A64State *s, const A64Op *op);
void a64_op_str_d_reg(A64State *s, const A64Op *op);
void a64_op_ldr_q_reg(A64State *s, const A64Op *op);
void a64_op_str_q_reg(A64State *s, const A64Op *op);
void a64_op_ldst_vec_pair(A64State *s, const A64Op *op);
void a64_op_ldr_vec_lit(A64State *s, const A64Op *op);

// Atomics & Barriers
void a64_op_atomic_excl(A64State *s, const A64Op *op);
void a64_op_atomic_ord(A64State *s, const A64Op *op);
void a64_op_atomic_lse(A64State *s, const A64Op *op);
void a64_op_barrier(A64State *s, const A64Op *op);

// System
void a64_op_mrs(A64State *s, const A64Op *op);
void a64_op_msr(A64State *s, const A64Op *op);
void a64_op_dczva(A64State *s, const A64Op *op);

// Scalar Floating-Point
void a64_op_fadd_s(A64State *s, const A64Op *op);
void a64_op_fsub_s(A64State *s, const A64Op *op);
void a64_op_fmul_s(A64State *s, const A64Op *op);
void a64_op_fdiv_s(A64State *s, const A64Op *op);
void a64_op_fp_arith_s(A64State *s, const A64Op *op);
void a64_op_fp_arith_d(A64State *s, const A64Op *op);
void a64_op_fp_fma_s(A64State *s, const A64Op *op);
void a64_op_fp_fma_d(A64State *s, const A64Op *op);
void a64_op_fp_cmp(A64State *s, const A64Op *op);
void a64_op_fp_cmp_bcond(A64State *s, const A64Op *op);
void a64_op_fp_csel(A64State *s, const A64Op *op);
void a64_op_fp_cvt(A64State *s, const A64Op *op);
void a64_op_fp_mov_imm(A64State *s, const A64Op *op);
void a64_op_fp_gpr(A64State *s, const A64Op *op);

// Specialised forms (end of a64_exec.c)
#define A64_SPECIALISED_HANDLERS(X) \
    X(add64_rr) X(sub64_rr) X(adds64_rr) X(subs64_rr) X(add32_rr) X(sub32_rr) X(adds32_rr) X(subs32_rr) \
    X(and64_rr) X(bic64_rr) X(orr64_rr) X(orn64_rr) X(eor64_rr) X(eon64_rr) X(ands64_rr) X(bics64_rr) \
    X(and32_rr) X(bic32_rr) X(orr32_rr) X(orn32_rr) X(eor32_rr) X(eon32_rr) X(ands32_rr) X(bics32_rr) \
    X(cmp64_rr_bcond) X(cmp32_rr_bcond) X(ubfm64) X(sbfm64) X(ubfm32) X(sbfm32) \
    X(csel64_plain) X(csinc64) X(csinv64) X(csneg64) X(csel32_plain) X(csinc32) X(csinv32) X(csneg32) \
    X(madd64) X(msub64) X(madd32) X(msub32) X(smaddl) X(smsubl) X(umaddl) X(umsubl) X(smulh) X(umulh) \
    X(udiv64) X(udiv32) X(sdiv64) X(sdiv32) \
    X(fmadd_s) X(fmsub_s) X(fnmadd_s) X(fnmsub_s) X(fmadd_d) X(fmsub_d) X(fnmadd_d) X(fnmsub_d) \
    X(fnmul_s) X(fmul_d) X(fdiv_d) X(fadd_d) X(fsub_d) X(fnmul_d) X(fcsel_s) X(fcsel_d) \
    X(fmov_s) X(fabs_s) X(fneg_s) X(fmov_d) X(fabs_d) X(fneg_d) X(fcvt_s_to_d) X(fcvt_d_to_s) \
    X(fmov_w_to_s) X(fmov_x_to_d) X(fmov_s_to_w) X(fmov_d_to_x) \
    X(scvtf_s_w) X(scvtf_s_x) X(scvtf_d_w) X(scvtf_d_x) X(ucvtf_s_w) X(ucvtf_s_x) X(ucvtf_d_w) X(ucvtf_d_x) \
    X(fcmp_s) X(fcmp_s_zero) X(fcmp_d) X(fcmp_d_zero) \
    X(fcmp_s_bcond) X(fcmp_s_zero_bcond) X(fcmp_d_bcond) X(fcmp_d_zero_bcond) \
    X(fcvtzs_w_s) X(fcvtzs_x_s) X(fcvtzs_w_d) X(fcvtzs_x_d) X(fcvtzu_w_s) X(fcvtzu_x_s) X(fcvtzu_w_d) X(fcvtzu_x_d) \
    X(ldrh_uimm) X(strh_uimm) \
    X(ldr64_idx) X(ldr32_idx) X(ldrh_idx) X(ldrb_idx) X(str64_idx) X(str32_idx) X(strh_idx) X(strb_idx) \
    X(ldr64_reg_x) X(ldr32_reg_x) X(ldrsw_reg_x) X(ldrh_reg_x) X(ldrb_reg_x) X(str64_reg_x) X(str32_reg_x) X(strh_reg_x) X(strb_reg_x) \
    X(ldr64_reg_sw) X(ldr32_reg_sw) X(ldrsw_reg_sw) X(ldrh_reg_sw) X(ldrb_reg_sw) X(str64_reg_sw) X(str32_reg_sw) X(strh_reg_sw) X(strb_reg_sw) \
    X(ldr64_reg_uw) X(ldr32_reg_uw) X(ldrsw_reg_uw) X(ldrh_reg_uw) X(ldrb_reg_uw) X(str64_reg_uw) X(str32_reg_uw) X(strh_reg_uw) X(strb_reg_uw) \
    X(ldp_s) X(stp_s) X(ldr_s_idx) X(str_s_idx) X(ldp_d) X(stp_d) X(ldr_d_idx) X(str_d_idx) X(ldp_q) X(stp_q) X(ldr_q_idx) X(str_q_idx)
#define A64_DECLARE_HANDLER(name) void a64_op_##name(A64State *s, const A64Op *op);
A64_SPECIALISED_HANDLERS(A64_DECLARE_HANDLER)

// Pairs of instructions that run in one handler when they follow each other (end of a64_exec.c). The list comes
// from Hollow Knight gameplay: the first group is ordinary compiled code (moves, prologues and epilogues, pointer
// chasing, null checks), the second scalar float code as in its audio mixer.
#if defined(__aarch64__)
#define A64_FUSED_PAIRS(X) \
    X(mov_reg64, mov_reg64) X(stp64, stp64) X(ldp64, ldp64) X(stp64, add64_imm) \
    X(sub64_imm, stp64) X(str64_uimm, stp64) X(ldp64, ldr64_uimm) X(ldp64, ret) \
    X(ldr64_uimm, ldr64_uimm) X(ldr64_uimm, ldr32_uimm) X(ldr32_uimm, ldr64_uimm) X(ldr64_uimm, cbz64) \
    X(ldrb_uimm, cbz32) X(ldr64_uimm, add64_imm) X(add64_imm, add64_imm) X(add64_imm, ldr64_uimm) \
    X(add64_imm, cmp64_rr_bcond) X(cmp64_rr_bcond, ldr64_uimm) X(add64_rr, add64_rr) X(movi64, ldr64_uimm) \
    X(mov_reg64, bl) X(ldr32_uimm, sub32_imm) X(sub32_imm, and32_rr) X(and32_rr, str32_uimm) \
    X(fcmp_s, fcsel_s) X(fcmp_s_zero, fcsel_s) X(fcsel_s, fcmp_s) X(fadd_s, fcmp_s) \
    X(fmadd_s, str_s_uimm) X(fadd_s, str_s_uimm) X(str_s_uimm, ldr_s_uimm) X(str_s_uimm, ldp_s) \
    X(str_s_uimm, str_s_uimm) X(ldr_s_uimm, ldr_s_uimm) X(ldr_s_uimm, fmul_s) X(ldr_s_uimm, fmadd_s) \
    X(ldp_s, fsub_s) X(ldp_s, fmul_s) X(fmul_s, fmov_w_to_s) X(fmov_w_to_s, fadd_s) \
    X(fadd_s, fadd_s) X(fadd_s, fsub_s) X(fsub_s, fadd_s) X(fsub_s, fmul_s) \
    X(fmul_s, fadd_s) X(fmul_s, fmul_s) X(subs32_imm, fmul_s) X(fmul_s, str_s_idx) \
    X(str_s_idx, b_cond) X(ldr_s_idx, subs32_imm)
#define A64_DECLARE_PAIR(first, second) void a64_op_##first##_then_##second(A64State *s, const A64Op *op);
A64_FUSED_PAIRS(A64_DECLARE_PAIR)
#endif
uint64_t a64_fused_pairs(void);

// NEON / Advanced SIMD + fixed-point FP
bool a64_decode_neon(uint32_t insn, A64Op *op);
bool a64_decode_neon_ldst(uint64_t pc, uint32_t insn, A64Op *op);

// RCU-style cache reader guards & diagnostics
void a64_cache_enter_read(A64BlockCache *cache);
void a64_cache_exit_read(A64BlockCache *cache);
int a64_format_stats(char *buf, int cap);

#endif // TEXEL_SWITCH_A64_INTERNAL_H
