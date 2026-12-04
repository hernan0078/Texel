#include "a64_internal.h"
#include <sched.h>
#include <stdlib.h>
#ifdef A64_DIAG
void a64_diag_log(const char *fmt, ...);
#endif

// ---- Process-shared block cache ----
// All guest threads sharing the same Horizon page_table share one read-only decoded block cache.
// Reads are lock-free (atomic publish on hash slots); misses take cache->lock.

#define A64_MAX_PROCESS_CACHES 16
static pthread_mutex_t g_registry_lock = PTHREAD_MUTEX_INITIALIZER;
static A64BlockCache *g_registry[A64_MAX_PROCESS_CACHES];

static inline uint32_t a64_hash_pc(uint64_t pc) {
    uint64_t h = (pc >> 2) * UINT64_C(0x9E3779B97F4A7C15);
    return (uint32_t)(h >> (64u - A64_CACHE_HT_BITS));
}

A64BlockCache *a64_cache_acquire(const uint64_t *page_table, uint64_t page_count, unsigned leaf_bits) {
    pthread_mutex_lock(&g_registry_lock);
    for (int i = 0; i < A64_MAX_PROCESS_CACHES; i++) {
        A64BlockCache *c = g_registry[i];
        if (c && c->page_table == page_table && c->page_count == page_count && c->leaf_bits == leaf_bits) {
            c->refcount++;
            pthread_mutex_unlock(&g_registry_lock);
            return c;
        }
    }
    A64BlockCache *c = calloc(1, sizeof(*c));
    if (!c) {
        pthread_mutex_unlock(&g_registry_lock);
        return NULL;
    }
    c->page_table = page_table;
    c->page_count = page_count;
    c->leaf_bits = leaf_bits;
    c->refcount = 1;
    c->epoch = 1;
    c->flushed_mapping = -1;
    c->flushed_code = -1;
    pthread_mutex_init(&c->lock, NULL);
    c->blocks = calloc(A64_CACHE_MAX_BLOCKS, sizeof(A64Block));
    c->ops = calloc(A64_CACHE_MAX_OPS, sizeof(A64Op));
    c->ht = calloc(A64_CACHE_HT_SIZE, sizeof(A64Block *));
    if (!c->blocks || !c->ops || !c->ht) {
        free(c->blocks);
        free(c->ops);
        free(c->ht);
        pthread_mutex_destroy(&c->lock);
        free(c);
        pthread_mutex_unlock(&g_registry_lock);
        return NULL;
    }
    for (int i = 0; i < A64_MAX_PROCESS_CACHES; i++) {
        if (!g_registry[i]) {
            g_registry[i] = c;
            break;
        }
    }
#ifdef A64_PROFILE
    a64_prof_cache_init(c);
#endif
    pthread_mutex_unlock(&g_registry_lock);
    return c;
}

void a64_cache_release(A64BlockCache *cache) {
    if (!cache) return;
    pthread_mutex_lock(&g_registry_lock);
    if (--cache->refcount <= 0) {
        for (int i = 0; i < A64_MAX_PROCESS_CACHES; i++) {
            if (g_registry[i] == cache) {
                g_registry[i] = NULL;
                break;
            }
        }
        pthread_mutex_unlock(&g_registry_lock);
        pthread_mutex_destroy(&cache->lock);
#ifdef A64_PROFILE
        a64_prof_cache_free(cache);
#endif
        free(cache->ht);
        free(cache->ops);
        free(cache->blocks);
        free(cache);
        return;
    }
    pthread_mutex_unlock(&g_registry_lock);
}

void a64_cache_enter_read(A64BlockCache *cache) {
    for (;;) {
        while (__atomic_load_n(&cache->reset_pending, __ATOMIC_ACQUIRE)) {
            pthread_mutex_lock(&cache->lock);
            pthread_mutex_unlock(&cache->lock);
        }
        __atomic_fetch_add(&cache->active_readers, 1, __ATOMIC_ACQ_REL);
        if (!__atomic_load_n(&cache->reset_pending, __ATOMIC_ACQUIRE)) return;
        __atomic_fetch_sub(&cache->active_readers, 1, __ATOMIC_RELEASE);
    }
}

void a64_cache_exit_read(A64BlockCache *cache) {
    __atomic_fetch_sub(&cache->active_readers, 1, __ATOMIC_RELEASE);
}

static void a64_cache_reset_locked(A64BlockCache *cache, bool caller_is_reader) {
    if (caller_is_reader) __atomic_fetch_sub(&cache->active_readers, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&cache->reset_pending, 1, __ATOMIC_RELEASE);
    while (__atomic_load_n(&cache->active_readers, __ATOMIC_ACQUIRE) > 0) {
        sched_yield();
    }
#ifdef A64_PROFILE
    a64_prof_fold_locked(cache);
    a64_prof_cache_reset(cache->block_used, cache->op_used);
#endif
    memset(cache->ht, 0, A64_CACHE_HT_SIZE * sizeof(A64Block *));
    cache->block_used = 0;
    cache->op_used = 0;
    __atomic_store_n(&cache->epoch, cache->epoch + 1u, __ATOMIC_RELEASE);
    __atomic_store_n(&cache->reset_pending, 0, __ATOMIC_RELEASE);
    if (caller_is_reader) __atomic_fetch_add(&cache->active_readers, 1, __ATOMIC_ACQ_REL);
}

void a64_cache_invalidate(A64BlockCache *cache) {
    if (!cache) return;
    pthread_mutex_lock(&cache->lock);
    a64_cache_reset_locked(cache, false);
    pthread_mutex_unlock(&cache->lock);
}

// Resets the shared cache once per guest mapping/code generation. Every guest thread of the process reports the
// same generation change; the first reset covers them all. A later caller waits on the lock until that reset is
// complete, so no thread can resume with blocks decoded before the change.
void a64_cache_invalidate_generation(A64BlockCache *cache, int64_t mapping, int64_t code) {
    if (!cache) return;
    pthread_mutex_lock(&cache->lock);
    if (mapping > cache->flushed_mapping || code > cache->flushed_code) {
        a64_cache_reset_locked(cache, false);
        if (mapping > cache->flushed_mapping) cache->flushed_mapping = mapping;
        if (code > cache->flushed_code) cache->flushed_code = code;
    }
    pthread_mutex_unlock(&cache->lock);
}

uint32_t a64_cache_epoch(const A64BlockCache *cache) {
    return __atomic_load_n(&cache->epoch, __ATOMIC_ACQUIRE);
}

// ---- ARM64 DecodeBitMasks (exact ARM ARM C2.4 / J1) ----
static bool a64_decode_bitmasks(uint32_t N, uint32_t imms, uint32_t immr, bool immediate,
                                bool is64, uint64_t *wmask_out, uint64_t *tmask_out) {
    if (!is64 && N != 0) return false;
    uint32_t comb = (N << 6) | (~imms & 0x3fu);
    if (comb == 0) return false;
    uint32_t len = 31u - (uint32_t)__builtin_clz(comb);
    if (len < 1u) return false;
    uint32_t levels = (1u << len) - 1u;
    if (immediate && (imms & levels) == levels) return false;
    uint32_t S = imms & levels;
    uint32_t R = immr & levels;
    uint32_t esize = 1u << len;
    uint32_t diff = (S - R) & levels;
    uint64_t welem = (S + 1u == 64u) ? UINT64_MAX : ((UINT64_C(1) << (S + 1u)) - 1u);
    uint64_t telem = (diff + 1u == 64u) ? UINT64_MAX : ((UINT64_C(1) << (diff + 1u)) - 1u);
    uint64_t rwelem;
    if (R == 0) {
        rwelem = welem;
    } else if (esize == 64u) {
        rwelem = (welem >> R) | (welem << (64u - R));
    } else {
        uint64_t emask = (UINT64_C(1) << esize) - 1u;
        rwelem = ((welem >> R) | (welem << (esize - R))) & emask;
    }
    uint64_t wmask = rwelem, tmask = telem;
    for (uint32_t s = esize; s < 64u; s <<= 1) {
        wmask |= wmask << s;
        tmask |= tmask << s;
    }
    if (!is64) {
        wmask &= 0xFFFFFFFFULL;
        tmask &= 0xFFFFFFFFULL;
    }
    if (wmask_out) *wmask_out = wmask;
    if (tmask_out) *tmask_out = tmask;
    return true;
}

static uint64_t a64_vfp_expand_imm64(uint32_t imm8) {
    uint64_t sign = (uint64_t)((imm8 >> 7) & 1u) << 63;
    uint64_t exp = ((imm8 & 0x40u) ? UINT64_C(0x3FC) : UINT64_C(0x400)) | ((imm8 >> 4) & 3u);
    uint64_t frac = (uint64_t)(imm8 & 0xFu) << 48;
    return sign | (exp << 52) | frac;
}

static uint32_t a64_vfp_expand_imm32(uint32_t imm8) {
    uint32_t sign = ((imm8 >> 7) & 1u) << 31;
    uint32_t exp = ((imm8 & 0x40u) ? 0x7Cu : 0x80u) | ((imm8 >> 4) & 3u);
    uint32_t frac = (imm8 & 0xFu) << 19;
    return sign | (exp << 23) | frac;
}

static void a64_emit_fallback(uint64_t pc, uint32_t insn, A64Op *op, bool *ends_block) {
    op->handler = a64_op_fallback;
    op->aux = insn;
    op->imm2 = pc;
    *ends_block = true;
}

bool a64_decode_single(uint64_t pc, uint32_t insn, A64Op *op, bool *ends_block) {
    memset(op, 0, sizeof(*op));
    *ends_block = false;
    uint32_t op0 = (insn >> 25) & 0xFu;

    // ---- 1. Data Processing -- Immediate (op0 = 100x) ----
    if ((op0 & 0xEu) == 0x8u) {
        uint32_t sub = (insn >> 23) & 0x7u;
        uint32_t rd = insn & 31u;
        uint32_t rn = (insn >> 5) & 31u;
        uint32_t sf = (insn >> 31) & 1u;

        // PC-rel addressing: ADR / ADRP (sub = 00x)
        if ((sub & 0x6u) == 0u) {
            uint64_t immlo = (insn >> 29) & 3u;
            uint64_t immhi = (insn >> 5) & 0x7FFFFu;
            int64_t off = a64_sext((immhi << 2) | immlo, 21);
            uint64_t target = sf ? ((pc & ~4095ULL) + (uint64_t)(off << 12)) : (pc + (uint64_t)off);
            op->handler = a64_op_movi64;
            op->rd = a64_rd_zr(rd);
            op->imm = target;
            return true;
        }
        // Add/Sub immediate (sub = 010 or 011 -> bit23 must be 0 for standard imm12)
        if (sub == 0x2u) {
            uint32_t is_sub = (insn >> 30) & 1u;
            uint32_t S = (insn >> 29) & 1u;
            uint32_t sh = (insn >> 22) & 1u;
            uint64_t imm = (uint64_t)((insn >> 10) & 0xFFFu) << (sh ? 12u : 0u);
            op->rd = S ? a64_rd_zr(rd) : a64_rd_sp(rd);
            op->rn = a64_rn_sp(rn);
            op->imm = imm;
            if (sf) {
                op->handler = is_sub ? (S ? a64_op_subs64_imm : a64_op_sub64_imm)
                                     : (S ? a64_op_adds64_imm : a64_op_add64_imm);
            } else {
                op->handler = is_sub ? (S ? a64_op_subs32_imm : a64_op_sub32_imm)
                                     : (S ? a64_op_adds32_imm : a64_op_add32_imm);
            }
            return true;
        }
        // Logical immediate (sub = 100)
        if (sub == 0x4u) {
            uint32_t opc = (insn >> 29) & 3u;
            uint32_t N = (insn >> 22) & 1u;
            uint32_t immr = (insn >> 16) & 0x3Fu;
            uint32_t imms = (insn >> 10) & 0x3Fu;
            uint64_t imm = 0;
            if (!a64_decode_bitmasks(N, imms, immr, true, sf != 0, &imm, NULL)) {
                a64_emit_fallback(pc, insn, op, ends_block);
                return true;
            }
            op->rd = (opc == 3u) ? a64_rd_zr(rd) : a64_rd_sp(rd);
            op->rn = a64_rn_zr(rn);
            op->imm = imm;
            if (opc == 1u && rn == 31u) {
                op->handler = a64_op_movi64;
                return true;
            }
            if (sf) {
                static const A64Handler h[4] = { a64_op_and64_imm, a64_op_orr64_imm, a64_op_eor64_imm, a64_op_ands64_imm };
                op->handler = h[opc];
            } else {
                static const A64Handler h[4] = { a64_op_and32_imm, a64_op_orr32_imm, a64_op_eor32_imm, a64_op_ands32_imm };
                op->handler = h[opc];
            }
            return true;
        }
        // Move wide immediate: MOVN / MOVZ / MOVK (sub = 101)
        if (sub == 0x5u) {
            uint32_t opc = (insn >> 29) & 3u;
            uint32_t hw = (insn >> 21) & 3u;
            uint64_t imm16 = (insn >> 5) & 0xFFFFu;
            if ((!sf && hw >= 2u) || opc == 1u) {
                a64_emit_fallback(pc, insn, op, ends_block);
                return true;
            }
            unsigned shift = hw * 16u;
            op->rd = a64_rd_zr(rd);
            if (opc == 2u) { // MOVZ
                op->handler = a64_op_movi64;
                op->imm = imm16 << shift;
            } else if (opc == 0u) { // MOVN
                op->handler = a64_op_movi64;
                uint64_t v = ~(imm16 << shift);
                op->imm = sf ? v : (v & 0xFFFFFFFFULL);
            } else { // MOVK
                op->handler = sf ? a64_op_movk64 : a64_op_movk32;
                op->imm = imm16 << shift;
                op->imm2 = ~(UINT64_C(0xFFFF) << shift);
            }
            return true;
        }
        // Bitfield: SBFM / BFM / UBFM (sub = 110)
        if (sub == 0x6u) {
            uint32_t opc = (insn >> 29) & 3u;
            uint32_t N = (insn >> 22) & 1u;
            uint32_t immr = (insn >> 16) & 0x3Fu;
            uint32_t imms = (insn >> 10) & 0x3Fu;
            uint64_t wmask = 0, tmask = 0;
            if (opc == 3u || N != sf || (!sf && (immr >= 32u || imms >= 32u)) ||
                !a64_decode_bitmasks(N, imms, immr, false, sf != 0, &wmask, &tmask)) {
                a64_emit_fallback(pc, insn, op, ends_block);
                return true;
            }
            if (opc != 1u) {
                // SBFM / UBFM: shift left until the field's top bit is the register's, then right into place.
                uint32_t top = sf ? 63u : 31u;
                op->handler = sf ? (opc == 0u ? a64_op_sbfm64 : a64_op_ubfm64) : (opc == 0u ? a64_op_sbfm32 : a64_op_ubfm32);
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->rm = (uint8_t)(top - imms);
                op->ra = (uint8_t)(immr <= imms ? top - imms + immr : immr - imms - 1u);
                return true;
            }
            op->handler = sf ? a64_op_bfm64 : a64_op_bfm32;
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->ra = (uint8_t)opc;
            op->aux = (immr << 8) | imms;
            op->imm = wmask;
            op->imm2 = tmask;
            return true;
        }
        // Extract: EXTR (sub = 111)
        if (sub == 0x7u) {
            uint32_t op21 = (insn >> 29) & 3u;
            uint32_t N = (insn >> 22) & 1u;
            uint32_t o0 = (insn >> 21) & 1u;
            uint32_t rm = (insn >> 16) & 31u;
            uint32_t imms = (insn >> 10) & 0x3Fu;
            if (op21 != 0u || o0 != 0u || N != sf || (!sf && imms >= 32u)) {
                a64_emit_fallback(pc, insn, op, ends_block);
                return true;
            }
            op->handler = sf ? a64_op_extr64 : a64_op_extr32;
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->rm = a64_rn_zr(rm);
            op->aux = imms;
            return true;
        }
        a64_emit_fallback(pc, insn, op, ends_block);
        return true;
    }

    // ---- 2. Branches, Exception Generation, System (op0 = 101x) ----
    if ((op0 & 0xEu) == 0xAu) {
        uint32_t top = (insn >> 26) & 0x3Fu;
        // Unconditional branch imm: B / BL
        if (top == 0x05u || top == 0x25u) {
            int64_t off = a64_sext(insn & 0x3FFFFFFu, 26) << 2;
            uint64_t target = pc + (uint64_t)off;
            op->handler = (top == 0x25u) ? a64_op_bl : a64_op_b;
            op->imm = target;
            op->aux = (uint32_t)(int32_t)-off + 4u; // BL: the return address minus the target (imm2 is the link)
            *ends_block = true;
            return true;
        }
        // Compare & branch: CBZ / CBNZ (bits[30:25] == 011010 -> 0x34/0x35/0xB4/0xB5)
        if ((insn & 0x7E000000u) == 0x34000000u) {
            uint32_t sf = (insn >> 31) & 1u;
            uint32_t nz = (insn >> 24) & 1u;
            int64_t off = a64_sext((insn >> 5) & 0x7FFFFu, 19) << 2;
            op->handler = sf ? (nz ? a64_op_cbnz64 : a64_op_cbz64)
                             : (nz ? a64_op_cbnz32 : a64_op_cbz32);
            op->rn = a64_rn_zr(insn & 31u);
            op->imm = pc + (uint64_t)off;
            *ends_block = true;
            return true;
        }
        // Test & branch: TBZ / TBNZ (bits[30:25] == 011011 -> 0x36/0x37/0xB6/0xB7)
        if ((insn & 0x7E000000u) == 0x36000000u) {
            uint32_t b5 = (insn >> 31) & 1u;
            uint32_t nz = (insn >> 24) & 1u;
            uint32_t b40 = (insn >> 19) & 31u;
            int64_t off = a64_sext((insn >> 5) & 0x3FFFu, 14) << 2;
            op->handler = nz ? a64_op_tbnz : a64_op_tbz;
            op->rn = a64_rn_zr(insn & 31u);
            op->aux = (b5 << 5) | b40;
            op->imm = pc + (uint64_t)off;
            *ends_block = true;
            return true;
        }
        // Conditional branch: B.cond
        if ((insn & 0xFF000010u) == 0x54000000u) {
            int64_t off = a64_sext((insn >> 5) & 0x7FFFFu, 19) << 2;
            op->handler = a64_op_b_cond;
            op->ra = (uint8_t)(insn & 15u);
            op->imm = pc + (uint64_t)off;
            *ends_block = true;
            return true;
        }
        // SVC #imm16
        if ((insn & 0xFFE0001Fu) == 0xD4000001u) {
            op->handler = a64_op_svc;
            op->imm = pc + 4u;
            *ends_block = true;
            return true;
        }
        // Unconditional branch register: BR / BLR / RET
        if ((insn & 0xFE1FFC1Fu) == 0xD61F0000u) {
            uint32_t opc = (insn >> 21) & 0xFu;
            uint32_t rn = (insn >> 5) & 31u;
            if (opc == 0u || opc == 1u || opc == 2u) {
                op->handler = (opc == 0u) ? a64_op_br : (opc == 1u ? a64_op_blr : a64_op_ret);
                op->rn = a64_rn_zr(rn);
                op->imm2 = pc + 4u;
                *ends_block = true;
                return true;
            }
        }
        // System instructions (0xD5000000 .. 0xD53FFFFF)
        if ((insn & 0xFFC00000u) == 0xD5000000u) {
            // Hints: NOP, YIELD, WFE, WFI, SEV, SEVL, BTI, etc. (0xD503201F .. 0xD5032FFF)
            if ((insn & 0xFFFFF01Fu) == 0xD503201Fu) {
                op->handler = a64_op_nop;
                return true;
            }
            // Barriers: CLREX, DSB, DMB, ISB (0xD503301F .. 0xD5033FFF)
            if ((insn & 0xFFFFF01Fu) == 0xD503301Fu) {
                uint32_t op2 = (insn >> 5) & 7u;
                if (op2 == 2u || op2 == 4u || op2 == 5u || op2 == 6u) {
                    op->handler = a64_op_barrier;
                    op->ra = (uint8_t)op2; // 2=CLREX, 4=DSB, 5=DMB, 6=ISB
                    return true;
                }
            }
            // DC ZVA Xt (0xD50B7420)
            if ((insn & 0xFFFFFFE0u) == 0xD50B7420u) {
                op->handler = a64_op_dczva;
                op->rn = a64_rn_zr(insn & 31u);
                op->imm2 = pc;
                return true;
            }
            // DC CVAC / DC CVAU / IC IVAU (cache maintenance no-ops in coherent RAM)
            if ((insn & 0xFFFFF000u) == 0xD50B7000u) {
                uint32_t crm = (insn >> 8) & 15u;
                uint32_t op2 = (insn >> 5) & 7u;
                if ((crm == 10u || crm == 11u || crm == 14u) && op2 == 1u) {
                    op->handler = a64_op_nop;
                    return true;
                }
                if (crm == 5u && op2 == 1u) { // IC IVAU
                    op->handler = a64_op_nop;
                    return true;
                }
            }
            // MRS / MSR (register)
            if ((insn & 0xFFD00000u) == 0xD5100000u) {
                uint32_t L = (insn >> 21) & 1u; // 1=MRS, 0=MSR
                uint32_t sysreg = (insn >> 5) & 0xFFFFu; // o0(1):op1(3):CRn(4):CRm(4):op2(3) shifted by 0
                uint32_t rt = insn & 31u;
                // Recognize common Horizon EL0 system registers:
                // TPIDR_EL0 = 0xDE82, TPIDRRO_EL0 = 0xDE83, CNTVCT_EL0 = 0xDF02,
                // CNTFRQ_EL0 = 0xDF00, CTR_EL0 = 0xD801, DCZID_EL0 = 0xD807,
                // NZCV = 0xDA10, FPCR = 0xDA20, FPSR = 0xDA21
                if (sysreg == 0xDE82u || sysreg == 0xDE83u || sysreg == 0xDF01u || sysreg == 0xDF02u ||
                    sysreg == 0xDF00u || sysreg == 0xD801u || sysreg == 0xD807u ||
                    sysreg == 0xDA10u || sysreg == 0xDA20u || sysreg == 0xDA21u) {
                    if (L) {
                        op->handler = a64_op_mrs;
                        op->rd = a64_rd_zr(rt);
                        op->aux = sysreg;
                        return true;
                    } else if (sysreg == 0xDE82u || sysreg == 0xDA10u || sysreg == 0xDA20u || sysreg == 0xDA21u) {
                        op->handler = a64_op_msr;
                        op->rn = a64_rn_zr(rt);
                        op->aux = sysreg;
                        return true;
                    }
                }
            }
        }
        a64_emit_fallback(pc, insn, op, ends_block);
        return true;
    }

    // ---- 3. Loads and Stores (op0 = x1x0) ----
    if ((op0 & 0x5u) == 0x4u) {
        uint32_t op1 = (insn >> 23) & 3u;
        uint32_t size = (insn >> 30) & 3u;
        uint32_t V = (insn >> 26) & 1u;
        uint32_t rt = insn & 31u;
        uint32_t rn = (insn >> 5) & 31u;

        // 3a. Load/Store Exclusive & Ordered (bits[29:24] == 001000)
        if ((insn & 0x3F000000u) == 0x08000000u) {
            uint32_t o2 = (insn >> 23) & 1u;
            uint32_t L = (insn >> 22) & 1u;
            uint32_t o1 = (insn >> 21) & 1u;
            uint32_t rs = (insn >> 16) & 31u;
            uint32_t o0 = (insn >> 15) & 1u;
            uint32_t rt2 = (insn >> 10) & 31u;
            if (o2 == 0u) {
                // Exclusive single (o1=0) or pair (o1=1, size>=2)
                if (o1 == 0u || size >= 2u) {
                    op->handler = a64_op_atomic_excl;
                    op->rd = L ? a64_rd_zr(rt) : a64_rn_zr(rt);
                    op->rn = a64_rn_sp(rn);
                    op->rm = L ? a64_rd_zr(rt2) : a64_rn_zr(rt2);
                    op->ra = L ? 0u : a64_rd_zr(rs); // status reg for STXR/STLXR
                    op->aux = (size << 3) | (L << 2) | (o1 << 1) | o0;
                    op->imm2 = pc;
                    return true;
                }
            } else if (o1 == 0u && o0 == 1u) {
                // LDAR / STLR (o2=1, o1=0, o0=1)
                op->handler = a64_op_atomic_ord;
                op->rd = L ? a64_rd_zr(rt) : a64_rn_zr(rt);
                op->rn = a64_rn_sp(rn);
                op->aux = (size << 1) | L;
                op->imm2 = pc;
                return true;
            } else if (o1 == 1u && rt2 == 31u) {
                // LSE CAS (o2=1, o1=1, rt2=31)
                op->handler = a64_op_atomic_lse;
                op->rd = a64_rd_zr(rs);
                op->rn = a64_rn_sp(rn);
                op->rm = a64_rn_zr(rt);
                op->ra = (uint8_t)((size << 4) | 9u);
                op->aux = (L << 1) | o0;
                op->imm2 = pc;
                return true;
            }
            a64_emit_fallback(pc, insn, op, ends_block);
            return true;
        }

        // 3b. Load Register (literal): bits[29:27]=011, bits[25:24]=00
        if ((insn & 0x3B000000u) == 0x18000000u) {
            int64_t off = a64_sext((insn >> 5) & 0x7FFFFu, 19) << 2;
            uint64_t addr = pc + (uint64_t)off;
            if (!V) {
                if (size == 3u) { // PRFM literal -> NOP
                    op->handler = a64_op_nop;
                    return true;
                }
                op->handler = a64_op_ldr_lit;
                op->rd = a64_rd_zr(rt);
                op->ra = (uint8_t)size; // 0=W, 1=X, 2=SW
                op->imm = addr;
                op->imm2 = pc;
                return true;
            } else if (size <= 2u) {
                op->handler = a64_op_ldr_vec_lit;
                op->rd = (uint8_t)rt;
                op->ra = (uint8_t)size; // 0=S(4), 1=D(8), 2=Q(16)
                op->imm = addr;
                op->imm2 = pc;
                return true;
            }
        }

        // 3c. Load/Store Pair: bits[29:27]=101 (op0=101x? no op0=x100/x101 -> bits[29:27]=101 & bit25=0 -> op0=0100/1100/0101/1101)
        if ((insn & 0x3A000000u) == 0x28000000u) {
            uint32_t mode = (insn >> 23) & 3u; // 0=non-temp, 1=post-idx, 2=signed-off, 3=pre-idx
            uint32_t L = (insn >> 22) & 1u;
            uint32_t rt2 = (insn >> 10) & 31u;
            int64_t imm7 = a64_sext((insn >> 15) & 0x7Fu, 7);
            if (!V) {
                uint32_t opc = size; // 0=32b, 1=32b-signed(L only), 2=64b
                if (opc == 3u || (opc == 1u && (!L || mode == 0u))) {
                    a64_emit_fallback(pc, insn, op, ends_block);
                    return true;
                }
                unsigned scale = (opc == 2u) ? 3u : 2u;
                int64_t off = imm7 << scale;
                // Ultra-hot fast path: 64-bit LDP/STP
                if (opc == 2u) {
                    op->handler = L ? a64_op_ldp64 : a64_op_stp64;
                } else {
                    op->handler = a64_op_ldst_pair;
                }
                op->rd = L ? a64_rd_zr(rt) : a64_rn_zr(rt);
                op->rm = L ? a64_rd_zr(rt2) : a64_rn_zr(rt2);
                op->rn = a64_rn_sp(rn);
                op->ra = (uint8_t)((opc << 3) | (L << 2) | mode);
                op->imm = (uint64_t)off;
                op->imm2 = pc;
                return true;
            } else if (size <= 2u) {
                unsigned scale = 2u + size; // 2=S(4), 3=D(8), 4=Q(16)
                int64_t off = imm7 << scale;
                static const A64Handler pair[2][3] = { { a64_op_stp_s, a64_op_stp_d, a64_op_stp_q },
                                                       { a64_op_ldp_s, a64_op_ldp_d, a64_op_ldp_q } };
                op->handler = pair[L][size];
                op->rd = (uint8_t)rt;
                op->rm = (uint8_t)rt2;
                op->rn = a64_rn_sp(rn);
                op->ra = (uint8_t)((size << 3) | (L << 2) | mode);
                op->imm = (uint64_t)off;
                op->imm2 = pc;
                return true;
            }
        }

        // 3d. Load/Store Register (unsigned imm, unscaled/pre/post, reg-offset, LSE atomics)
        if ((insn & 0x3B000000u) == 0x39000000u) {
            // Unsigned immediate offset
            uint32_t opc = (insn >> 22) & 3u;
            uint32_t imm12 = (insn >> 10) & 0xFFFu;
            if (!V) {
                if (size == 3u && opc == 2u) { // PRFM -> NOP
                    op->handler = a64_op_nop;
                    return true;
                }
                if (size == 3u && opc == 3u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                uint64_t off = (uint64_t)imm12 << size;
                // Ultra-hot fast paths for LDR/STR W/X
                if (size == 3u && opc == 1u) {
                    op->handler = a64_op_ldr64_uimm;
                    op->rd = a64_rd_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 3u && opc == 0u) {
                    op->handler = a64_op_str64_uimm;
                    op->rd = a64_rn_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 2u && opc == 1u) {
                    op->handler = a64_op_ldr32_uimm;
                    op->rd = a64_rd_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 2u && opc == 0u) {
                    op->handler = a64_op_str32_uimm;
                    op->rd = a64_rn_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 2u && opc == 2u) {
                    op->handler = a64_op_ldrsw_uimm;
                    op->rd = a64_rd_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 0u && opc == 1u) {
                    op->handler = a64_op_ldrb_uimm;
                    op->rd = a64_rd_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 0u && opc == 0u) {
                    op->handler = a64_op_strb_uimm;
                    op->rd = a64_rn_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                if (size == 1u && opc <= 1u) {
                    op->handler = opc ? a64_op_ldrh_uimm : a64_op_strh_uimm;
                    op->rd = opc ? a64_rd_zr(rt) : a64_rn_zr(rt); op->rn = a64_rn_sp(rn); op->imm = off; op->imm2 = pc;
                    return true;
                }
                bool is_load = (opc != 0u);
                op->handler = a64_op_ldst_gpr;
                op->rd = is_load ? a64_rd_zr(rt) : a64_rn_zr(rt);
                op->rn = a64_rn_sp(rn);
                op->ra = (uint8_t)((size << 4) | (opc << 2) | 0u); // mode 0 = offset
                op->imm = off;
                op->imm2 = pc;
                return true;
            } else {
                // FP/SIMD unsigned imm: size=0..3, opc=0(STR),1(LDR),2(STR Q if size==0),3(LDR Q if size==0)
                if (opc >= 2u && size != 0u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                unsigned scale = (opc >= 2u) ? 4u : size;
                uint64_t off = (uint64_t)imm12 << scale;
                bool is_load = (opc & 1u) != 0u;
                op->rd = (uint8_t)rt;
                op->rn = a64_rn_sp(rn);
                op->imm = off;
                op->imm2 = pc;
                if (scale == 2u)      { op->handler = is_load ? a64_op_ldr_s_uimm : a64_op_str_s_uimm; return true; }
                else if (scale == 3u) { op->handler = is_load ? a64_op_ldr_d_uimm : a64_op_str_d_uimm; return true; }
                else if (scale == 4u) { op->handler = is_load ? a64_op_ldr_q_uimm : a64_op_str_q_uimm; return true; }
                op->handler = a64_op_ldst_vec;
                op->ra = (uint8_t)((scale << 3) | ((opc & 1u) << 2) | 0u);
                return true;
            }
        }

        if ((insn & 0x3B200000u) == 0x38000000u) {
            uint32_t opc = (insn >> 22) & 3u;
            uint32_t tail = (insn >> 10) & 3u;
            int64_t simm9 = a64_sext((insn >> 12) & 0x1FFu, 9);
            // tail: 00 = LDUR/STUR (unscaled), 01 = post-index, 11 = pre-index
            if (tail == 0u || tail == 1u || tail == 3u) {
                uint32_t mode = (tail == 0u) ? 0u : (tail == 1u ? 1u : 2u); // 0=off, 1=post, 2=pre
                if (!V) {
                    if (size == 3u && opc == 2u) { op->handler = a64_op_nop; return true; } // PRFUM
                    if (size == 3u && opc == 3u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                    bool is_load = (opc != 0u);
                    op->rd = is_load ? a64_rd_zr(rt) : a64_rn_zr(rt);
                    op->rn = a64_rn_sp(rn);
                    op->imm = (uint64_t)simm9;
                    op->imm2 = pc;
                    if (mode == 0u) {
                        if (size == 3u && opc == 1u) { op->handler = a64_op_ldr64_uimm; return true; }
                        if (size == 3u && opc == 0u) { op->handler = a64_op_str64_uimm; return true; }
                        if (size == 2u && opc == 1u) { op->handler = a64_op_ldr32_uimm; return true; }
                        if (size == 2u && opc == 0u) { op->handler = a64_op_str32_uimm; return true; }
                        if (size == 2u && opc == 2u) { op->handler = a64_op_ldrsw_uimm; return true; }
                        if (size == 0u && opc == 1u) { op->handler = a64_op_ldrb_uimm; return true; }
                        if (size == 0u && opc == 0u) { op->handler = a64_op_strb_uimm; return true; }
                        if (size == 1u && opc == 1u) { op->handler = a64_op_ldrh_uimm; return true; }
                        if (size == 1u && opc == 0u) { op->handler = a64_op_strh_uimm; return true; }
                    }
                    op->handler = a64_op_ldst_gpr;
                    op->ra = (uint8_t)((size << 4) | (opc << 2) | mode);
                    if (mode != 0u && opc <= 1u) { // pre/post-indexed store or zero-extending load of one size
                        static const A64Handler indexed[2][4] = {
                            { a64_op_strb_idx, a64_op_strh_idx, a64_op_str32_idx, a64_op_str64_idx },
                            { a64_op_ldrb_idx, a64_op_ldrh_idx, a64_op_ldr32_idx, a64_op_ldr64_idx } };
                        op->handler = indexed[opc][size];
                    }
                    return true;
                } else {
                    if (opc >= 2u && size != 0u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                    unsigned scale = (opc >= 2u) ? 4u : size;
                    bool is_load = (opc & 1u) != 0u;
                    op->rd = (uint8_t)rt;
                    op->rn = a64_rn_sp(rn);
                    op->imm = (uint64_t)simm9;
                    op->imm2 = pc;
                    if (mode == 0u) {
                        if (scale == 2u)      { op->handler = is_load ? a64_op_ldr_s_uimm : a64_op_str_s_uimm; return true; }
                        else if (scale == 3u) { op->handler = is_load ? a64_op_ldr_d_uimm : a64_op_str_d_uimm; return true; }
                        else if (scale == 4u) { op->handler = is_load ? a64_op_ldr_q_uimm : a64_op_str_q_uimm; return true; }
                    }
                    op->handler = a64_op_ldst_vec;
                    op->ra = (uint8_t)((scale << 3) | ((opc & 1u) << 2) | mode);
                    if (mode != 0u && scale >= 2u) { // pre/post-indexed S, D or Q
                        static const A64Handler indexed[2][3] = {
                            { a64_op_str_s_idx, a64_op_str_d_idx, a64_op_str_q_idx },
                            { a64_op_ldr_s_idx, a64_op_ldr_d_idx, a64_op_ldr_q_idx } };
                        op->handler = indexed[is_load ? 1 : 0][scale - 2u];
                    }
                    return true;
                }
            }
        }

        // Load/Store Register (register offset): bits[29:27]=111, bit24=0, bit21=1, bits[11:10]=10
        if ((insn & 0x3B200C00u) == 0x38200800u) {
            uint32_t opc = (insn >> 22) & 3u;
            uint32_t rm = (insn >> 16) & 31u;
            uint32_t option = (insn >> 13) & 7u;
            uint32_t S = (insn >> 12) & 1u;
            if (option == 2u || option == 3u || option == 6u || option == 7u) {
                if (!V) {
                    if (size == 3u && opc == 2u) { op->handler = a64_op_nop; return true; }
                    if (size == 3u && opc == 3u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                    bool is_load = (opc != 0u);
                    op->handler = a64_op_ldst_gpr_reg;
                    op->rd = is_load ? a64_rd_zr(rt) : a64_rn_zr(rt);
                    op->rn = a64_rn_sp(rn);
                    op->rm = a64_rn_zr(rm);
                    op->ra = (uint8_t)((size << 4) | (opc << 2));
                    op->aux = (option << 1) | S;
                    op->imm2 = pc;
                    {
                        // One handler per access size and kind of index; imm = the index's shift.
                        // Rows: 0 = 64-bit index (LSL, SXTX), 1 = SXTW, 2 = UXTW.
                        static const A64Handler by_index[3][9] = {
                            { a64_op_strb_reg_x, a64_op_strh_reg_x, a64_op_str32_reg_x, a64_op_str64_reg_x,
                              a64_op_ldrb_reg_x, a64_op_ldrh_reg_x, a64_op_ldr32_reg_x, a64_op_ldr64_reg_x, a64_op_ldrsw_reg_x },
                            { a64_op_strb_reg_sw, a64_op_strh_reg_sw, a64_op_str32_reg_sw, a64_op_str64_reg_sw,
                              a64_op_ldrb_reg_sw, a64_op_ldrh_reg_sw, a64_op_ldr32_reg_sw, a64_op_ldr64_reg_sw, a64_op_ldrsw_reg_sw },
                            { a64_op_strb_reg_uw, a64_op_strh_reg_uw, a64_op_str32_reg_uw, a64_op_str64_reg_uw,
                              a64_op_ldrb_reg_uw, a64_op_ldrh_reg_uw, a64_op_ldr32_reg_uw, a64_op_ldr64_reg_uw, a64_op_ldrsw_reg_uw } };
                        uint32_t row = (option == 6u) ? 1u : (option == 2u ? 2u : 0u);
                        int column = -1;
                        if (opc == 0u) column = (int)size;
                        else if (opc == 1u) column = 4 + (int)size;
                        else if (opc == 2u && size == 2u) column = 8;
                        if (column >= 0) {
                            op->handler = by_index[row][column];
                            op->imm = S ? size : 0u;
                        }
                    }
                    return true;
                } else {
                    if (opc >= 2u && size != 0u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
                    unsigned scale = (opc >= 2u) ? 4u : size;
                    op->handler = a64_op_ldst_vec_reg;
                    op->rd = (uint8_t)rt;
                    op->rn = a64_rn_sp(rn);
                    op->rm = a64_rn_zr(rm);
                    op->ra = (uint8_t)((scale << 3) | ((opc & 1u) << 2));
                    op->aux = (option << 1) | S;
                    op->imm2 = pc;
                    // LSL/UXTX register offset (option 3) with S, D or Q: a fixed-size handler with the shift in aux.
                    if (option == 3u && scale >= 2u) {
                        bool load = (opc & 1u) != 0u;
                        static const A64Handler loads[3] = {a64_op_ldr_s_reg, a64_op_ldr_d_reg, a64_op_ldr_q_reg};
                        static const A64Handler stores[3] = {a64_op_str_s_reg, a64_op_str_d_reg, a64_op_str_q_reg};
                        op->handler = load ? loads[scale - 2u] : stores[scale - 2u];
                        op->aux = S ? scale : 0u;
                    }
                    return true;
                }
            }
        }

        // LSE Atomics (LDADD/LDCLR/LDEOR/LDSET/SWP): bits[29:24]=111000, bit21=1, bits[11:10]=00
        if ((insn & 0x3F200C00u) == 0x38200000u) {
            uint32_t A = (insn >> 23) & 1u;
            uint32_t R = (insn >> 22) & 1u;
            uint32_t rs = (insn >> 16) & 31u;
            uint32_t opc = (insn >> 12) & 7u;
            uint32_t o3 = (insn >> 15) & 1u;
            if (o3 == 0u) { // LDADD, LDCLR, LDEOR, LDSET, LDSMAX, LDSMIN, LDUMAX, LDUMIN
                op->handler = a64_op_atomic_lse;
                op->rd = a64_rd_zr(rt);
                op->rn = a64_rn_sp(rn);
                op->rm = a64_rn_zr(rs);
                op->ra = (uint8_t)((size << 4) | opc); // 0=ADD .. 7=UMIN
                op->aux = (A << 1) | R;
                op->imm2 = pc;
                return true;
            }
            if (o3 == 1u && opc == 0u) { // SWP
                op->handler = a64_op_atomic_lse;
                op->rd = a64_rd_zr(rt);
                op->rn = a64_rn_sp(rn);
                op->rm = a64_rn_zr(rs);
                op->ra = (uint8_t)((size << 4) | 8u); // 8=SWP
                op->aux = (A << 1) | R;
                op->imm2 = pc;
                return true;
            }
        }
        // LSE CAS: bits[29:24]=001000, bit23=1, bit21=1, bits[14:10]=11111
        if ((insn & 0x3FA07C00u) == 0x08A07C00u) {
            uint32_t L = (insn >> 22) & 1u;
            uint32_t rs = (insn >> 16) & 31u;
            uint32_t o0 = (insn >> 15) & 1u;
            op->handler = a64_op_atomic_lse;
            op->rd = a64_rd_zr(rs); // compare value & result
            op->rn = a64_rn_sp(rn);
            op->rm = a64_rn_zr(rt); // new value
            op->ra = (uint8_t)((size << 4) | 9u); // 9=CAS
            op->aux = (L << 1) | o0;
            op->imm2 = pc;
            return true;
        }
        (void)op1;
        if (a64_decode_neon_ldst(pc, insn, op)) return true;
        a64_emit_fallback(pc, insn, op, ends_block);
        return true;
    }

    // ---- 4. Data Processing -- Register (op0 = x101) ----
    if ((op0 & 0x7u) == 0x5u) {
        uint32_t sf = (insn >> 31) & 1u;
        uint32_t op1_b = (insn >> 28) & 1u;
        uint32_t op2_b = (insn >> 21) & 0xFu;
        uint32_t rd = insn & 31u;
        uint32_t rn = (insn >> 5) & 31u;
        uint32_t rm = (insn >> 16) & 31u;

        // 4a. Logical (shifted register): op1_b=0, bit24=0
        if (op1_b == 0u && ((insn >> 24) & 1u) == 0u) {
            uint32_t opc = (insn >> 29) & 3u;
            uint32_t shift = (insn >> 22) & 3u;
            uint32_t N = (insn >> 21) & 1u;
            uint32_t imm6 = (insn >> 10) & 0x3Fu;
            if (!sf && imm6 >= 32u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
            // Fast path: MOV Xd, Xm  (ORR Xd, XZR, Xm, LSL #0)
            if (opc == 1u && N == 0u && rn == 31u && shift == 0u && imm6 == 0u) {
                op->handler = sf ? a64_op_mov_reg64 : a64_op_mov_reg32;
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rm);
                return true;
            }
            op->handler = sf ? a64_op_logic64_reg : a64_op_logic32_reg;
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->rm = a64_rn_zr(rm);
            op->ra = (uint8_t)((opc << 3) | (N << 2) | shift);
            op->aux = imm6;
            if (imm6 == 0u) { // no shift on the second operand: one handler per operation
                static const A64Handler rr64[8] = { a64_op_and64_rr, a64_op_bic64_rr, a64_op_orr64_rr, a64_op_orn64_rr,
                                                    a64_op_eor64_rr, a64_op_eon64_rr, a64_op_ands64_rr, a64_op_bics64_rr };
                static const A64Handler rr32[8] = { a64_op_and32_rr, a64_op_bic32_rr, a64_op_orr32_rr, a64_op_orn32_rr,
                                                    a64_op_eor32_rr, a64_op_eon32_rr, a64_op_ands32_rr, a64_op_bics32_rr };
                op->handler = (sf ? rr64 : rr32)[(opc << 1) | N];
            }
            return true;
        }
        // 4b. Add/Sub (shifted register): op1_b=0, bit24=1, bit21=0
        if (op1_b == 0u && ((insn >> 24) & 1u) == 1u && ((insn >> 21) & 1u) == 0u) {
            uint32_t is_sub = (insn >> 30) & 1u;
            uint32_t S = (insn >> 29) & 1u;
            uint32_t shift = (insn >> 22) & 3u;
            uint32_t imm6 = (insn >> 10) & 0x3Fu;
            if (shift == 3u || (!sf && imm6 >= 32u)) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->rm = a64_rn_zr(rm);
            op->ra = (uint8_t)shift;
            op->aux = imm6;
            if (sf) {
                op->handler = is_sub ? (S ? a64_op_subs64_reg : a64_op_sub64_reg)
                                     : (S ? a64_op_adds64_reg : a64_op_add64_reg);
            } else {
                op->handler = is_sub ? (S ? a64_op_subs32_reg : a64_op_sub32_reg)
                                     : (S ? a64_op_adds32_reg : a64_op_add32_reg);
            }
            if (imm6 == 0u) { // no shift on the second operand
                static const A64Handler rr[2][4] = {
                    { a64_op_add32_rr, a64_op_adds32_rr, a64_op_sub32_rr, a64_op_subs32_rr },
                    { a64_op_add64_rr, a64_op_adds64_rr, a64_op_sub64_rr, a64_op_subs64_rr } };
                op->handler = rr[sf][(is_sub << 1) | S];
            }
            return true;
        }
        // 4c. Add/Sub (extended register): op1_b=0, bit24=1, bit21=1
        if (op1_b == 0u && ((insn >> 24) & 1u) == 1u && ((insn >> 21) & 1u) == 1u) {
            uint32_t is_sub = (insn >> 30) & 1u;
            uint32_t S = (insn >> 29) & 1u;
            uint32_t opt22 = (insn >> 22) & 3u;
            uint32_t option = (insn >> 13) & 7u;
            uint32_t imm3 = (insn >> 10) & 7u;
            if (opt22 != 0u || imm3 > 4u) { a64_emit_fallback(pc, insn, op, ends_block); return true; }
            op->handler = sf ? a64_op_addsub64_ext : a64_op_addsub32_ext;
            op->rd = S ? a64_rd_zr(rd) : a64_rd_sp(rd);
            op->rn = a64_rn_sp(rn);
            op->rm = a64_rn_zr(rm);
            op->ra = (uint8_t)((is_sub << 4) | (S << 3) | option);
            op->aux = imm3;
            return true;
        }
        // 4d. Add/Sub with carry: op1_b=1, op2_b=0000, bits[15:10]=000000
        if (op1_b == 1u && op2_b == 0u && ((insn >> 10) & 0x3Fu) == 0u) {
            uint32_t is_sub = (insn >> 30) & 1u;
            uint32_t S = (insn >> 29) & 1u;
            op->handler = a64_op_adc_sbc;
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->rm = a64_rn_zr(rm);
            op->ra = (uint8_t)((sf << 2) | (is_sub << 1) | S);
            return true;
        }
        // 4e. Conditional compare (reg & imm): op1_b=1, op2_b=0010, bit29=1, bit10=0, bit4=0
        if (op1_b == 1u && op2_b == 0x2u && ((insn >> 29) & 1u) == 1u && ((insn >> 10) & 1u) == 0u && ((insn >> 4) & 1u) == 0u) {
            uint32_t is_sub = (insn >> 30) & 1u;
            uint32_t is_imm = (insn >> 11) & 1u;
            uint32_t cond = (insn >> 12) & 15u;
            uint32_t nzcv_imm = insn & 15u;
            op->handler = a64_op_ccmp;
            op->rn = a64_rn_zr(rn);
            op->rm = is_imm ? (uint8_t)rm : a64_rn_zr(rm);
            op->ra = (uint8_t)((sf << 3) | (is_sub << 2) | (is_imm << 1));
            op->aux = (cond << 4) | nzcv_imm;
            return true;
        }
        // 4f. Conditional select: CSEL / CSINC / CSINV / CSNEG (op1_b=1, op2_b=0100, bit29=0, bit11=0)
        if (op1_b == 1u && op2_b == 0x4u && ((insn >> 29) & 1u) == 0u && ((insn >> 11) & 1u) == 0u) {
            uint32_t inv = (insn >> 30) & 1u;
            uint32_t inc = (insn >> 10) & 1u;
            uint32_t cond = (insn >> 12) & 15u;
            static const A64Handler csel[2][4] = {
                { a64_op_csel32_plain, a64_op_csinc32, a64_op_csinv32, a64_op_csneg32 },
                { a64_op_csel64_plain, a64_op_csinc64, a64_op_csinv64, a64_op_csneg64 } };
            op->handler = csel[sf][(inv << 1) | inc];
            op->rd = a64_rd_zr(rd);
            op->rn = a64_rn_zr(rn);
            op->rm = a64_rn_zr(rm);
            op->ra = (uint8_t)((inv << 1) | inc);
            op->aux = cond;
            return true;
        }
        // 4g. Data processing (2-source): UDIV/SDIV, LSLV/LSRV/ASRV/RORV (op1_b=1, op2_b=0110, bit30=0, bit29=0)
        if (op1_b == 1u && op2_b == 0x6u && ((insn >> 29) & 3u) == 0u) {
            uint32_t opc = (insn >> 10) & 0x3Fu;
            if (opc == 2u || opc == 3u) { // UDIV / SDIV
                op->handler = (opc == 3u) ? (sf ? a64_op_sdiv64 : a64_op_sdiv32) : (sf ? a64_op_udiv64 : a64_op_udiv32);
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->rm = a64_rn_zr(rm);
                op->ra = (uint8_t)((sf << 4) | (opc == 3u ? 11u : 10u));
                return true;
            }
            if (opc >= 16u && opc <= 23u && (sf != 0u) == ((opc & 3u) == 3u)) { // CRC32B/H/W/X, CRC32CB/CH/CW/CX
                op->handler = a64_op_crc32;
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->rm = a64_rn_zr(rm);
                op->ra = (uint8_t)(opc & 7u);
                return true;
            }
            if (opc >= 8u && opc <= 11u) { // LSLV/LSRV/ASRV/RORV
                op->handler = sf ? a64_op_shift64 : a64_op_shift32;
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->rm = a64_rn_zr(rm);
                op->ra = (uint8_t)(opc - 8u);
                return true;
            }
        }
        // 4h. Data processing (1-source): RBIT/REV16/REV32/REV/CLZ/CLS (op1_b=1, op2_b=0110, bit30=1, bit29=0, rm=0)
        if (op1_b == 1u && op2_b == 0x6u && ((insn >> 29) & 3u) == 2u && rm == 0u) {
            uint32_t opc = (insn >> 10) & 0x3Fu;
            if (opc <= 5u && !(opc == 3u && !sf)) {
                op->handler = a64_op_bitops;
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->ra = (uint8_t)((sf << 4) | opc); // 0=RBIT, 1=REV16, 2=REV32(or REV32W), 3=REV64, 4=CLZ, 5=CLS
                return true;
            }
        }
        // 4i. Data processing (3-source): MADD/MSUB/SMADDL/SMSUBL/UMADDL/UMSUBL/SMULH/UMULH (op1_b=1, bit24=1)
        if (op1_b == 1u && ((insn >> 24) & 1u) == 1u && ((insn >> 29) & 3u) == 0u) {
            uint32_t op31 = (insn >> 21) & 7u;
            uint32_t o0 = (insn >> 15) & 1u;
            uint32_t ra = (insn >> 10) & 31u;
            uint32_t kind = 0xFFu;
            if (op31 == 0u) kind = o0 ? 1u : 0u;           // MADD / MSUB (32 or 64)
            else if (sf && op31 == 1u) kind = o0 ? 3u : 2u; // SMADDL / SMSUBL
            else if (sf && op31 == 5u) kind = o0 ? 5u : 4u; // UMADDL / UMSUBL
            else if (sf && op31 == 2u && o0 == 0u) kind = 6u; // SMULH
            else if (sf && op31 == 6u && o0 == 0u) kind = 7u; // UMULH
            if (kind != 0xFFu) {
                static const A64Handler mul64[8] = { a64_op_madd64, a64_op_msub64, a64_op_smaddl, a64_op_smsubl,
                                                     a64_op_umaddl, a64_op_umsubl, a64_op_smulh, a64_op_umulh };
                op->handler = sf ? mul64[kind] : (kind == 0u ? a64_op_madd32 : a64_op_msub32);
                op->rd = a64_rd_zr(rd);
                op->rn = a64_rn_zr(rn);
                op->rm = a64_rn_zr(rm);
                op->aux = a64_rn_zr(ra);
                op->ra = (uint8_t)((sf << 4) | kind);
                return true;
            }
        }
        a64_emit_fallback(pc, insn, op, ends_block);
        return true;
    }

    // ---- 5. Scalar Floating-Point (bits[28:24] == 11110 and bit30 == 0) ----
    // Bit 30 set is scalar Advanced SIMD or SHA (SQADD, FMULX, FRECPS, SHA256SU0 ...), which share every other bit
    // tested below with FADD, FMUL, FCSEL and friends: those go to the NEON decoder or to Unicorn.
    if ((op0 & 0x7u) == 0x7u && ((insn >> 28) & 1u) == 1u && ((insn >> 24) & 1u) == 0u && ((insn >> 30) & 1u) == 0u) {
        uint32_t M = (insn >> 31) & 1u;
        uint32_t S = (insn >> 29) & 1u;
        uint32_t ftype = (insn >> 22) & 3u; // 0=S(float32), 1=D(float64)
        uint32_t rd = insn & 31u;
        uint32_t rn = (insn >> 5) & 31u;
        uint32_t rm = (insn >> 16) & 31u;

        // 5a. Conversion between FP and integer / FMOV GPR<->FPR (bit21=1, bits[15:10]=000000)
        if (S == 0u && ((insn >> 21) & 1u) == 1u && ((insn >> 10) & 0x3Fu) == 0u) {
            uint32_t sf = M;
            uint32_t rmode = (insn >> 19) & 3u;
            uint32_t opcode = (insn >> 16) & 7u;
            bool ok = false;
            if (ftype <= 1u) {
                if (opcode <= 1u) ok = true; // FCVTNS/NU/PS/PU/MS/MU/ZS/ZU
                else if ((opcode == 2u || opcode == 3u || opcode == 4u || opcode == 5u) && rmode == 0u) ok = true; // SCVTF/UCVTF/FCVTAS/AU
                else if ((opcode == 6u || opcode == 7u) && rmode == 0u && sf == ftype) ok = true; // FMOV W<->S, X<->D
            } else if (ftype == 2u && sf == 1u && rmode == 1u && (opcode == 6u || opcode == 7u)) {
                ok = true; // FMOV X<->V.D[1]
            }
            if (ok) {
                op->handler = a64_op_fp_gpr;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->ra = (uint8_t)((sf << 5) | (ftype << 3) | opcode);
                op->aux = rmode;
                // The frequent forms have their own handlers, which take the x[] slot of the general register.
                if (ftype <= 1u) {
                    A64Handler fast = NULL;
                    bool to_gpr = false;
                    if (opcode == 6u && sf == ftype) { fast = sf ? a64_op_fmov_d_to_x : a64_op_fmov_s_to_w; to_gpr = true; }
                    else if (opcode == 7u && sf == ftype) fast = sf ? a64_op_fmov_x_to_d : a64_op_fmov_w_to_s;
                    else if (opcode == 2u && rmode == 0u) fast = ftype ? (sf ? a64_op_scvtf_d_x : a64_op_scvtf_d_w) : (sf ? a64_op_scvtf_s_x : a64_op_scvtf_s_w);
                    else if (opcode == 3u && rmode == 0u) fast = ftype ? (sf ? a64_op_ucvtf_d_x : a64_op_ucvtf_d_w) : (sf ? a64_op_ucvtf_s_x : a64_op_ucvtf_s_w);
#if defined(__aarch64__)
                    else if (opcode == 0u && rmode == 3u) { fast = ftype ? (sf ? a64_op_fcvtzs_x_d : a64_op_fcvtzs_w_d) : (sf ? a64_op_fcvtzs_x_s : a64_op_fcvtzs_w_s); to_gpr = true; }
                    else if (opcode == 1u && rmode == 3u) { fast = ftype ? (sf ? a64_op_fcvtzu_x_d : a64_op_fcvtzu_w_d) : (sf ? a64_op_fcvtzu_x_s : a64_op_fcvtzu_w_s); to_gpr = true; }
#endif
                    if (fast) {
                        op->handler = fast;
                        if (to_gpr) op->rd = a64_rd_zr(rd);
                        else op->rn = a64_rn_zr(rn);
                    }
                }
                return true;
            }
        }

        if (M == 0u && S == 0u && ftype <= 1u) {
            // 5b. FP data-processing (3-source): FMADD/FMSUB/FNMADD/FNMSUB (bit24=0, bit21=0? no: bits[28:24]=11111!)
            // Wait: 3-source FP has bit24=1 (handled below). Here bit24=0:
            if (((insn >> 21) & 1u) == 1u) {
                uint32_t tail = (insn >> 10) & 3u;
                if (tail == 2u) {
                    // 2-source FP: FMUL(0), FDIV(1), FADD(2), FSUB(3), FMAX(4), FMIN(5), FMAXNM(6), FMINNM(7), FNMUL(8)
                    uint32_t opc = (insn >> 12) & 0xFu;
                    if (opc <= 8u) {
                        if (ftype == 0u && opc <= 3u) {
                            op->handler = (opc == 0u) ? a64_op_fmul_s : (opc == 1u ? a64_op_fdiv_s : (opc == 2u ? a64_op_fadd_s : a64_op_fsub_s));
                        } else if (ftype == 1u && opc <= 3u) {
                            op->handler = (opc == 0u) ? a64_op_fmul_d : (opc == 1u ? a64_op_fdiv_d : (opc == 2u ? a64_op_fadd_d : a64_op_fsub_d));
                        } else if (opc == 8u) {
                            op->handler = (ftype == 0u) ? a64_op_fnmul_s : a64_op_fnmul_d;
                        } else {
                            op->handler = (ftype == 0u) ? a64_op_fp_arith_s : a64_op_fp_arith_d;
                        }
                        op->rd = (uint8_t)rd;
                        op->rn = (uint8_t)rn;
                        op->rm = (uint8_t)rm;
                        op->ra = (uint8_t)opc;
                        return true;
                    }
                } else if (tail == 3u) {
                    // FCSEL
                    uint32_t cond = (insn >> 12) & 15u;
                    op->handler = (ftype == 0u) ? a64_op_fcsel_s : a64_op_fcsel_d;
                    op->rd = (uint8_t)rd;
                    op->rn = (uint8_t)rn;
                    op->rm = (uint8_t)rm;
                    op->ra = (uint8_t)ftype;
                    op->aux = cond;
                    return true;
                } else if (tail == 0u && ((insn >> 10) & 0x1Fu) == 0x10u) {
                    // 1-source FP (bits[14:10]==10000): FMOV(0), FABS(1), FNEG(2), FSQRT(3), FCVT(4/5), FRINT*(8..15)
                    uint32_t opc = (insn >> 15) & 0x3Fu;
                    if (opc <= 3u || opc == 4u || opc == 5u || (opc >= 8u && opc <= 15u && opc != 13u)) {
                        op->handler = a64_op_fp_cvt;
                        op->rd = (uint8_t)rd;
                        op->rn = (uint8_t)rn;
                        op->ra = (uint8_t)((ftype << 6) | opc);
                        if (opc == 0u) op->handler = ftype ? a64_op_fmov_d : a64_op_fmov_s;
                        else if (opc == 1u) op->handler = ftype ? a64_op_fabs_d : a64_op_fabs_s;
                        else if (opc == 2u) op->handler = ftype ? a64_op_fneg_d : a64_op_fneg_s;
                        else if (opc == 5u && ftype == 0u) op->handler = a64_op_fcvt_s_to_d;
                        else if (opc == 4u && ftype == 1u) op->handler = a64_op_fcvt_d_to_s;
                        return true;
                    }
                } else if ((insn & 0x0000FC07u) == 0x00002000u) {
                    // FCMP / FCMPE (bits[15:10]==001000, bits[2:0]==000)
                    uint32_t opc2 = (insn >> 3) & 3u; // bit3=zero, bit4=quiet/sig
                    op->handler = a64_op_fp_cmp;
                    op->rn = (uint8_t)rn;
                    op->rm = (uint8_t)rm;
                    op->ra = (uint8_t)((ftype << 2) | opc2);
#if defined(__aarch64__)
                    if (ftype == 0u) op->handler = (opc2 & 1u) ? a64_op_fcmp_s_zero : a64_op_fcmp_s;
                    else             op->handler = (opc2 & 1u) ? a64_op_fcmp_d_zero : a64_op_fcmp_d;
#endif
                    return true;
                } else if ((insn & 0x00001FE0u) == 0x00001000u) {
                    // FMOV immediate (bits[12:5] == 10000000)
                    uint32_t imm8 = (insn >> 13) & 0xFFu;
                    op->handler = a64_op_fp_mov_imm;
                    op->rd = (uint8_t)rd;
                    op->imm = (ftype == 0u) ? (uint64_t)a64_vfp_expand_imm32(imm8) : a64_vfp_expand_imm64(imm8);
                    return true;
                }
            }
        }
    }

    // 5c. Scalar FP 3-source: FMADD / FMSUB / FNMADD / FNMSUB (bits[31:24] == 0x1F)
    if ((insn & 0xFF000000u) == 0x1F000000u) {
        uint32_t ftype = (insn >> 22) & 3u;
        uint32_t o1 = (insn >> 21) & 1u;
        uint32_t o0 = (insn >> 15) & 1u;
        if (ftype <= 1u) {
            static const A64Handler fma[2][4] = {
                { a64_op_fmadd_s, a64_op_fmsub_s, a64_op_fnmadd_s, a64_op_fnmsub_s },
                { a64_op_fmadd_d, a64_op_fmsub_d, a64_op_fnmadd_d, a64_op_fnmsub_d } };
            op->handler = fma[ftype][(o1 << 1) | o0];
            op->rd = (uint8_t)(insn & 31u);
            op->rn = (uint8_t)((insn >> 5) & 31u);
            op->rm = (uint8_t)((insn >> 16) & 31u);
            op->ra = (uint8_t)((insn >> 10) & 31u);
            op->aux = (o1 << 1) | o0; // 0=FMADD, 1=FMSUB, 2=FNMADD, 3=FNMSUB
            return true;
        }
    }

    // ---- 6. NEON / Advanced SIMD & Fixed-Point FP ----
    if (a64_decode_neon(insn, op)) return true;

    // Everything else (exotic NEON/crypto/system ops) -> Unicorn 1-instruction fallback
    a64_emit_fallback(pc, insn, op, ends_block);
    return true;
}

static bool a64_is_cond_branch(A64Handler h) {
    return h == a64_op_b_cond || h == a64_op_cbz64 || h == a64_op_cbnz64 || h == a64_op_cbz32 || h == a64_op_cbnz32 ||
           h == a64_op_tbz || h == a64_op_tbnz;
}

// "CMP (SUBS to the zero register); B.cond" and "FCMP; B.cond" run in one handler: the compare's record becomes the
// fused one and takes the branch's condition and target. Returns true when cmp and br were fused.
static bool a64_fuse_compare_branch(A64Op *cmp, const A64Op *br) {
    if (br->handler != a64_op_b_cond) return false;
    A64Handler fp = NULL;
    if (cmp->handler == a64_op_fp_cmp) fp = a64_op_fp_cmp_bcond;
    else if (cmp->handler == a64_op_fcmp_s) fp = a64_op_fcmp_s_bcond;
    else if (cmp->handler == a64_op_fcmp_s_zero) fp = a64_op_fcmp_s_zero_bcond;
    else if (cmp->handler == a64_op_fcmp_d) fp = a64_op_fcmp_d_bcond;
    else if (cmp->handler == a64_op_fcmp_d_zero) fp = a64_op_fcmp_d_zero_bcond;
    if (fp) {
        cmp->handler = fp;
        cmp->rd = br->ra;          // condition
        cmp->imm = br->imm;        // taken
        return true;
    }
    if (cmp->rd != A64_REG_XZR_W) return false;
    A64Handler fused = NULL;
    if (cmp->handler == a64_op_subs64_imm && cmp->imm <= 0xFFFFFFu) fused = a64_op_cmp64_imm_bcond;
    else if (cmp->handler == a64_op_subs32_imm && cmp->imm <= 0xFFFFFFu) fused = a64_op_cmp32_imm_bcond;
    else if (cmp->handler == a64_op_subs64_reg) fused = a64_op_cmp64_reg_bcond;
    else if (cmp->handler == a64_op_subs32_reg) fused = a64_op_cmp32_reg_bcond;
    else if (cmp->handler == a64_op_subs64_rr) fused = a64_op_cmp64_rr_bcond;
    else if (cmp->handler == a64_op_subs32_rr) fused = a64_op_cmp32_rr_bcond;
    if (!fused) return false;
    if (fused == a64_op_cmp64_imm_bcond || fused == a64_op_cmp32_imm_bcond) cmp->aux = (uint32_t)cmp->imm;
    cmp->handler = fused;
    cmp->rd = br->ra;          // condition
    cmp->imm = br->imm;        // taken
    return true;
}

// Frequent pairs get one handler for both instructions (A64_FUSED_PAIRS). The first record takes the pair's handler;
// the second keeps its own, which the first instruction's slow path continues with.
static uint64_t g_a64_fused_pairs;
uint64_t a64_fused_pairs(void) {
    return __atomic_load_n(&g_a64_fused_pairs, __ATOMIC_RELAXED);
}
static void a64_fuse_pairs(A64Op *ops, uint32_t count) {
#if defined(__aarch64__)
    static const struct { A64Handler first, second, both; } pairs[] = {
#define A64_PAIR_ROW(a, b) { a64_op_##a, a64_op_##b, a64_op_##a##_then_##b },
        A64_FUSED_PAIRS(A64_PAIR_ROW)
#undef A64_PAIR_ROW
    };
    uint32_t fused = 0;
    for (uint32_t i = 0; i + 1u < count; i++) {
        for (uint32_t k = 0; k < sizeof(pairs) / sizeof(pairs[0]); k++) {
            if (ops[i].handler == pairs[k].first && ops[i + 1u].handler == pairs[k].second) {
                ops[i].handler = pairs[k].both;
                fused++;
                i++; // the second instruction is taken: it can't start another pair
                break;
            }
        }
    }
    if (fused) __atomic_fetch_add(&g_a64_fused_pairs, fused, __ATOMIC_RELAXED);
#else
    (void)ops; (void)count;
#endif
}

static bool a64_is_branch_record(A64Handler h) {
    return a64_is_cond_branch(h) || h == a64_op_cmp64_imm_bcond || h == a64_op_cmp32_imm_bcond ||
           h == a64_op_cmp64_reg_bcond || h == a64_op_cmp32_reg_bcond || h == a64_op_fp_cmp_bcond ||
           h == a64_op_cmp64_rr_bcond || h == a64_op_cmp32_rr_bcond || h == a64_op_fcmp_s_bcond ||
           h == a64_op_fcmp_s_zero_bcond || h == a64_op_fcmp_d_bcond || h == a64_op_fcmp_d_zero_bcond;
}

// A thread's branch-target table points at block records, and a reset hands those records out again: another thread
// fills one in for a different PC while this thread may be comparing it. A thread that followed such an entry ran
// unrelated code with its own registers: "Guest CPU error 6/7/8" at random places (every guest map or unmap resets
// the cache: Zorro: The Chronicles reaches epoch 489 in its first 20 seconds). So the table never outlives an epoch:
// it is emptied whenever this thread meets a new one. A reset only happens while the thread is outside a64_run or
// inside this function's miss path, and both go through here before a handler runs again; records of the current
// epoch are written before they are published and never change until the next reset, except for their links.
//
// Links (A64_JUMP_LINKED in a64_exec.c) follow from the same rule. A link is a word in a record of the current epoch,
// set by a thread that is running that record (so no reset is in progress) to the block its own table holds for the
// target, which is of the current epoch too. A thread can only reach a record through its table or through links
// from records it reached that way, so it never reads a link from, or follows one to, a record of an older epoch;
// and a record handed out again starts with its link cleared.
// Tools/switch-interp-test/test_reset.c reproduces the fault without this (and checks links with -DA64_DIAG).
static inline void a64_cache_sync_epoch(A64State *s, uint32_t epoch) {
    if (__builtin_expect(s->cache_epoch != epoch, 0)) {
        a64_btb_flush(s);
        s->cache_epoch = epoch;
    }
}

// Fast lock-free lookup; decodes a new block under lock on miss.
A64Block *a64_cache_lookup_or_decode(A64State *s, uint64_t pc) {
    A64BlockCache *cache = s->cache;
    uint32_t slot = a64_hash_pc(pc);
retry:;
    uint32_t epoch = __atomic_load_n(&cache->epoch, __ATOMIC_ACQUIRE);
    a64_cache_sync_epoch(s, epoch);

    for (uint32_t probe = 0; probe < 16u; probe++) {
        A64Block *b = __atomic_load_n(&cache->ht[(slot + probe) & A64_CACHE_HT_MASK], __ATOMIC_ACQUIRE);
        if (!b) break;
        if (b->start_pc == pc && b->epoch == epoch) return b;
    }

#ifdef A64_PROFILE
    uint64_t prof_decode_start = a64_prof_now_ns();
#endif
    // Decode into temporary buffer first (outside lock, fetching guest instructions safely).
    // A block runs until an unconditional branch, an SVC, 64 instructions or the end of the page. Conditional branches
    // don't end it: when one isn't taken, execution simply continues with the next record.
    A64Op tmp_ops[A64_MAX_BLOCK_INSNS + 1u];
    uint8_t done[A64_MAX_BLOCK_INSNS + 1u]; // instructions of the block up to and including each record
    uint32_t count = 0;                     // instructions
    uint32_t total_ops = 0;                 // records
    uint64_t cur_pc = pc;
    bool ended = false;
    while (count < A64_MAX_BLOCK_INSNS && !ended) {
        uint32_t insn = 0;
        if (!a64_fetch_insn(s, cur_pc, &insn)) {
            if (count == 0) return NULL;
            break;
        }
        A64Op *rec = &tmp_ops[total_ops];
        a64_decode_single(cur_pc, insn, rec, &ended);
        count++;
        cur_pc += 4u;
        if (ended && a64_is_cond_branch(rec->handler)) ended = false;
        // NOP, PRFM and the other hints need no record: they count as instructions and nothing else.
        if (rec->handler == a64_op_nop) {
            if ((cur_pc & 4095u) == 0u) break;
            continue;
        }
        // B forward inside the same page (the jump over an else branch, the jump to a loop's test): the block continues
        // at the target and the B needs no record. Forward only, so decoding ends; same page only, like the block.
        if (rec->handler == a64_op_b && rec->imm > cur_pc && ((rec->imm ^ (cur_pc - 4u)) >> 12) == 0u &&
            count < A64_MAX_BLOCK_INSNS) {
            cur_pc = rec->imm;
            ended = false;
            continue;
        }
        // A compare followed by its B.cond becomes one record.
        if (total_ops > 0u && a64_fuse_compare_branch(rec - 1, rec)) done[total_ops - 1u] = (uint8_t)count;
        else done[total_ops++] = (uint8_t)count;
        // Stop at page boundary so code never straddles an unmapped/remapped page
        if ((cur_pc & 4095u) == 0u) break;
    }
    // Conditional branches leave the block early when taken: they give back the instructions after them.
    for (uint32_t i = 0; i < total_ops; i++) {
        if (a64_is_branch_record(tmp_ops[i].handler)) tmp_ops[i].aux |= (count - done[i]) << A64_AUX_EXIT_SHIFT;
    }
    a64_fuse_pairs(tmp_ops, total_ops);
    if (!ended) {
        memset(&tmp_ops[total_ops], 0, sizeof(A64Op));
        tmp_ops[total_ops].handler = a64_op_block_end;
        tmp_ops[total_ops].imm = cur_pc;
        total_ops++;
    }

    // Release reader count BEFORE taking cache->lock so a concurrent cache reset
    // waiting for active_readers == 0 can never deadlock against a cache miss.
    a64_cache_exit_read(cache);
    pthread_mutex_lock(&cache->lock);
    if (cache->epoch != epoch) {
        // The cache was reset while this thread wasn't a reader, so guest code may have changed since it was
        // fetched above: decode again rather than put a block from before the reset into the new epoch.
        __atomic_fetch_add(&cache->active_readers, 1, __ATOMIC_ACQ_REL);
        pthread_mutex_unlock(&cache->lock);
        goto retry;
    }
    // Double-check if another thread decoded this PC while we were decoding
    for (uint32_t probe = 0; probe < 16u; probe++) {
        A64Block *b = cache->ht[(slot + probe) & A64_CACHE_HT_MASK];
        if (!b) break;
        if (b->start_pc == pc && b->epoch == epoch) {
            __atomic_fetch_add(&cache->active_readers, 1, __ATOMIC_ACQ_REL);
            pthread_mutex_unlock(&cache->lock);
            a64_cache_sync_epoch(s, epoch);
            return b;
        }
    }
    if (cache->block_used >= A64_CACHE_MAX_BLOCKS - 1u ||
        cache->op_used + total_ops + 1u >= A64_CACHE_MAX_OPS) {
        a64_cache_reset_locked(cache, false);
        epoch = cache->epoch;
    }
    A64Block *b = &cache->blocks[cache->block_used++];
#ifdef A64_DIAG
    // A block record is written once per epoch.
    if (b->epoch == epoch)
        a64_diag_log("REALLOC: block %u (%p) for pc 0x%llx already holds pc 0x%llx in this epoch %u", cache->block_used - 1u,
                     (void *)b, (unsigned long long)pc, (unsigned long long)b->start_pc, epoch);
#endif
    // Header record first (see struct A64Block), then the instructions. Its PC is what every jump through the
    // branch-target table compares; its epoch is for the diagnostic build's guard.
    A64Op *dst = &cache->ops[cache->op_used] + 1;
    cache->op_used += total_ops + 1u;
    memset(dst - 1, 0, sizeof(A64Op));
    dst[-1].imm = pc;
    dst[-1].imm2 = epoch;
    dst[-1].aux = count;
    memcpy(dst, tmp_ops, total_ops * sizeof(A64Op));
    b->start_pc = pc;
    b->insn_count = count;
    b->epoch = epoch;
    b->ops = dst;
#ifdef A64_PROFILE
    b->op_total = total_ops;
#endif

    // Insert into hash table (overwrite oldest probe slot if full)
    uint32_t insert_idx = slot;
    for (uint32_t probe = 0; probe < 16u; probe++) {
        uint32_t idx = (slot + probe) & A64_CACHE_HT_MASK;
        if (!cache->ht[idx]) {
            insert_idx = idx;
            break;
        }
    }
    __atomic_store_n(&cache->ht[insert_idx], b, __ATOMIC_RELEASE);
    __atomic_fetch_add(&cache->active_readers, 1, __ATOMIC_ACQ_REL);
    pthread_mutex_unlock(&cache->lock);
    a64_cache_sync_epoch(s, epoch);
#ifdef A64_PROFILE
    a64_prof_decoded(count, a64_prof_now_ns() - prof_decode_start);
#endif
    return b;
}
