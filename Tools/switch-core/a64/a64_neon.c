// Native ARM64 NEON / Advanced SIMD + fixed-point scalar FP decoder & handlers.
// All handlers use hardware <arm_neon.h> / inline ARM64 instructions on Apple Silicon
// and are compiled with -O3 -mllvm -enable-tail-merge=false for musttail dispatch.
#include "a64_internal.h"
#include <math.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#define A64_NEXT() do { A64_PROF_OP(op + 1); A64_MUSTTAIL return (op + 1)->handler(s, op + 1); } while (0)

static inline void a64_vzero_hi(A64State *s, uint8_t rd, bool Q) {
    if (!Q) s->v[rd].hi = 0;
}

static inline uint64_t a64_el_u(const A64Vec *v, uint32_t size, uint32_t i) {
    const uint8_t *p = (const uint8_t *)v + ((size_t)i << size);
    switch (size) {
    case 0u: return p[0];
    case 1u: { uint16_t t; memcpy(&t, p, 2); return t; }
    case 2u: { uint32_t t; memcpy(&t, p, 4); return t; }
    default: { uint64_t t; memcpy(&t, p, 8); return t; }
    }
}
static inline int64_t a64_el_s(const A64Vec *v, uint32_t size, uint32_t i) {
    uint32_t sh = 64u - (8u << size);
    return (int64_t)(a64_el_u(v, size, i) << sh) >> sh;
}
static inline void a64_el_set(A64Vec *v, uint32_t size, uint32_t i, uint64_t x) {
    uint8_t *p = (uint8_t *)v + ((size_t)i << size);
    switch (size) {
    case 0u: p[0] = (uint8_t)x; break;
    case 1u: { uint16_t t = (uint16_t)x; memcpy(p, &t, 2); break; }
    case 2u: { uint32_t t = (uint32_t)x; memcpy(p, &t, 4); break; }
    default: memcpy(p, &x, 8); break;
    }
}
static inline void a64_copy_elem(uint8_t *dst, const uint8_t *src, uint32_t size) {
    switch (size) {
    case 0u: dst[0] = src[0]; break;
    case 1u: { uint16_t t; memcpy(&t, src, 2); memcpy(dst, &t, 2); break; }
    case 2u: { uint32_t t; memcpy(&t, src, 4); memcpy(dst, &t, 4); break; }
    default: { uint64_t t; memcpy(&t, src, 8); memcpy(dst, &t, 8); break; }
    }
}

#if defined(__aarch64__)
static inline uint8x16_t a64_ldq_u8(const A64State *s, uint8_t r) {
    return vld1q_u8((const uint8_t *)&s->v[r]);
}
static inline void a64_stq_u8(A64State *s, uint8_t r, uint8x16_t v, bool Q) {
    vst1q_u8((uint8_t *)&s->v[r], v);
    if (!Q) s->v[r].hi = 0;
}
static inline float32x4_t a64_ldq_f32(const A64State *s, uint8_t r) {
    return vld1q_f32((const float *)&s->v[r]);
}
static inline void a64_stq_f32(A64State *s, uint8_t r, float32x4_t v, bool Q) {
    vst1q_f32((float *)&s->v[r], v);
    if (!Q) s->v[r].hi = 0;
}
static inline float64x2_t a64_ldq_f64(const A64State *s, uint8_t r) {
    return vld1q_f64((const double *)&s->v[r]);
}
static inline void a64_stq_f64(A64State *s, uint8_t r, float64x2_t v) {
    vst1q_f64((double *)&s->v[r], v);
}
#endif

// ---- 1. Scalar Fixed-Point FP <-> GPR (SCVTF/UCVTF/FCVTZS/FCVTZU with scale != 0) ----
void a64_op_fp_fixed_gpr(A64State *s, const A64Op *op) {
    bool is64 = (op->ra >> 5) != 0u;
    bool is_d = ((op->ra >> 3) & 1u) != 0u;
    uint32_t opcode = op->ra & 7u; // 0=FCVTZS, 1=FCVTZU, 2=SCVTF, 3=UCVTF
    uint32_t fbits = op->aux;      // 1..64 (or 1..32 for W)
#if defined(__aarch64__)
    if (opcode == 2u || opcode == 3u) {
        // GPR -> FPR: val / 2^fbits
        uint64_t v = s->x[a64_rn_zr(op->rn)];
        double scale = ldexp(1.0, -(int)fbits);
        if (!is_d) {
            // Note: exact ARM64 rounding for 64-bit int -> float via double can double-round on rare huge values,
            // so use ldexp on exact float/double when safe, or ldexpf for 32-bit int.
            float f;
            if (!is64) {
                f = (opcode == 2u) ? (float)((double)(int32_t)v * scale)
                                   : (float)((double)(uint32_t)v * scale);
            } else {
                // Exact: convert to float then scale exponent (only affects exponent for normal floats)
                float raw = (opcode == 2u) ? (float)(int64_t)v : (float)v;
                f = ldexpf(raw, -(int)fbits);
            }
            uint32_t u; memcpy(&u, &f, 4);
            s->v[op->rd].lo = u; s->v[op->rd].hi = 0;
        } else {
            double raw = (opcode == 2u) ? (is64 ? (double)(int64_t)v : (double)(int32_t)v)
                                        : (is64 ? (double)v : (double)(uint32_t)v);
            double d = ldexp(raw, -(int)fbits);
            memcpy(&s->v[op->rd].lo, &d, 8); s->v[op->rd].hi = 0;
        }
        A64_NEXT();
    }
    // FPR -> GPR: trunc(val * 2^fbits) with ARM64 saturation
    uint64_t res = 0;
    if (!is_d) {
        float a; memcpy(&a, &s->v[op->rn].lo, 4);
        double scaled = (double)a * ldexp(1.0, (int)fbits);
        if (is64) {
            if (opcode == 0u) __asm__("fcvtzs %0, %d1" : "=r"(res) : "w"(scaled));
            else              __asm__("fcvtzu %0, %d1" : "=r"(res) : "w"(scaled));
        } else {
            uint32_t r32 = 0;
            if (opcode == 0u) __asm__("fcvtzs %w0, %d1" : "=r"(r32) : "w"(scaled));
            else              __asm__("fcvtzu %w0, %d1" : "=r"(r32) : "w"(scaled));
            res = r32;
        }
    } else {
        double a; memcpy(&a, &s->v[op->rn].lo, 8);
        double scaled = ldexp(a, (int)fbits);
        if (is64) {
            if (opcode == 0u) __asm__("fcvtzs %0, %d1" : "=r"(res) : "w"(scaled));
            else              __asm__("fcvtzu %0, %d1" : "=r"(res) : "w"(scaled));
        } else {
            uint32_t r32 = 0;
            if (opcode == 0u) __asm__("fcvtzs %w0, %d1" : "=r"(r32) : "w"(scaled));
            else              __asm__("fcvtzu %w0, %d1" : "=r"(r32) : "w"(scaled));
            res = r32;
        }
    }
    s->x[a64_rd_zr(op->rd)] = res;
#else
    (void)is64; (void)is_d; (void)opcode; (void)fbits;
#endif
    A64_NEXT();
}

// ---- 2. NEON Modified Immediate (MOVI / ORR imm / BIC imm / FMOV imm) ----
void a64_op_neon_movi(A64State *s, const A64Op *op) {
    uint32_t kind = op->ra; // 0=MOVI, 1=ORR, 2=BIC
    bool Q = op->aux != 0u;
    uint64_t imm = op->imm;
    if (kind == 0u) {
        s->v[op->rd].lo = imm;
        s->v[op->rd].hi = Q ? imm : 0u;
    } else if (kind == 1u) {
        s->v[op->rd].lo |= imm;
        s->v[op->rd].hi = Q ? (s->v[op->rd].hi | imm) : 0u;
    } else {
        s->v[op->rd].lo &= ~imm;
        s->v[op->rd].hi = Q ? (s->v[op->rd].hi & ~imm) : 0u;
    }
    A64_NEXT();
}

// ---- 3. NEON Copy: DUP (elem/gpr), INS (gpr/elem), UMOV, SMOV ----
void a64_op_neon_copy(A64State *s, const A64Op *op) {
    uint32_t kind = op->ra & 7u;  // 0=DUP_EL, 1=DUP_GPR, 2=SMOV, 3=UMOV, 4=INS_GPR, 5=INS_EL
    uint32_t size = (op->ra >> 3) & 3u; // 0=B, 1=H, 2=S, 3=D
    bool Q = (op->ra >> 5) != 0u;
    uint32_t idx_d = op->aux & 15u;
    uint32_t idx_s = (op->aux >> 4) & 15u;

    switch (kind) {
    case 0u:
    case 1u: { // DUP Vd, Vn.T[idx_s] / DUP Vd, Rn
        uint64_t v = (kind == 0u) ? a64_el_u(&s->v[op->rn], size, idx_s) : s->x[op->rn];
#if defined(__aarch64__)
        uint8x16_t r;
        switch (size) {
        case 0u: r = vdupq_n_u8((uint8_t)v); break;
        case 1u: r = vreinterpretq_u8_u16(vdupq_n_u16((uint16_t)v)); break;
        case 2u: r = vreinterpretq_u8_u32(vdupq_n_u32((uint32_t)v)); break;
        default: r = vreinterpretq_u8_u64(vdupq_n_u64(v)); break;
        }
        a64_stq_u8(s, op->rd, r, Q);
#else
        uint64_t lo = v;
        if (size == 0u) lo = (uint8_t)v * UINT64_C(0x0101010101010101);
        else if (size == 1u) lo = (uint16_t)v * UINT64_C(0x0001000100010001);
        else if (size == 2u) lo = (uint32_t)v * UINT64_C(0x0000000100000001);
        s->v[op->rd].lo = lo;
        s->v[op->rd].hi = Q ? lo : 0u;
#endif
        break;
    }
    case 2u: { // SMOV Rd, Vn.T[idx_s]
        int64_t v = a64_el_s(&s->v[op->rn], size, idx_s);
        s->x[op->rd] = Q ? (uint64_t)v : (uint32_t)v;
        break;
    }
    case 3u: { // UMOV Rd, Vn.T[idx_s]
        s->x[op->rd] = a64_el_u(&s->v[op->rn], size, idx_s);
        break;
    }
    case 4u: { // INS Vd.T[idx_d], Rn
        a64_el_set(&s->v[op->rd], size, idx_d, s->x[op->rn]);
        break;
    }
    default: { // INS Vd.T[idx_d], Vn.T[idx_s]
        uint64_t v = a64_el_u(&s->v[op->rn], size, idx_s);
        a64_el_set(&s->v[op->rd], size, idx_d, v);
        break;
    }
    }
    A64_NEXT();
}

// ---- 4. NEON Scalar 2-Reg Misc (SCVTF/UCVTF/FCVTZS/FCVTZU/FCM* #0/FRECPE/FRSQRTE) ----
void a64_op_neon_scalar_2misc(A64State *s, const A64Op *op) {
    bool is_d = (op->ra >> 6) != 0u;
    uint32_t kind = op->ra & 0x3Fu;
#if defined(__aarch64__)
    if (!is_d) {
        uint32_t in_u = (uint32_t)s->v[op->rn].lo;
        float in_f; memcpy(&in_f, &in_u, 4);
        uint32_t out_u = 0;
        float out_f = 0.0f;
        switch (kind) {
        case 0u: out_f = (float)(int32_t)in_u; memcpy(&out_u, &out_f, 4); break;   // SCVTF S, S
        case 1u: out_f = (float)in_u; memcpy(&out_u, &out_f, 4); break;            // UCVTF S, S
        case 2u: __asm__("fcvtzs %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTZS S, S
        case 3u: __asm__("fcvtzu %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTZU S, S
        case 4u: __asm__("fcvtns %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTNS
        case 5u: __asm__("fcvtnu %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTNU
        case 6u: __asm__("fcvtms %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTMS
        case 7u: __asm__("fcvtmu %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTMU
        case 8u: __asm__("fcvtps %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTPS
        case 9u: __asm__("fcvtpu %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;      // FCVTPU
        case 10u: __asm__("fcvtas %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;     // FCVTAS
        case 11u: __asm__("fcvtau %w0, %s1" : "=r"(out_u) : "w"(in_f)); break;     // FCVTAU
        case 12u: out_u = (in_f > 0.0f)  ? 0xFFFFFFFFu : 0u; break;                // FCMGT #0
        case 13u: out_u = (in_f >= 0.0f) ? 0xFFFFFFFFu : 0u; break;                // FCMGE #0
        case 14u: out_u = (in_f == 0.0f) ? 0xFFFFFFFFu : 0u; break;                // FCMEQ #0
        case 15u: out_u = (in_f <= 0.0f) ? 0xFFFFFFFFu : 0u; break;                // FCMLE #0
        case 16u: out_u = (in_f < 0.0f)  ? 0xFFFFFFFFu : 0u; break;                // FCMLT #0
        case 17u: __asm__("frecpe %s0, %s1" : "=w"(out_f) : "w"(in_f)); memcpy(&out_u, &out_f, 4); break;
        case 18u: __asm__("frsqrte %s0, %s1" : "=w"(out_f) : "w"(in_f)); memcpy(&out_u, &out_f, 4); break;
        }
        s->v[op->rd].lo = out_u; s->v[op->rd].hi = 0;
    } else {
        uint64_t in_u = s->v[op->rn].lo;
        double in_d; memcpy(&in_d, &in_u, 8);
        uint64_t out_u = 0;
        double out_d = 0.0;
        switch (kind) {
        case 0u: out_d = (double)(int64_t)in_u; memcpy(&out_u, &out_d, 8); break;  // SCVTF D, D
        case 1u: out_d = (double)in_u; memcpy(&out_u, &out_d, 8); break;           // UCVTF D, D
        case 2u: __asm__("fcvtzs %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 3u: __asm__("fcvtzu %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 4u: __asm__("fcvtns %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 5u: __asm__("fcvtnu %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 6u: __asm__("fcvtms %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 7u: __asm__("fcvtmu %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 8u: __asm__("fcvtps %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 9u: __asm__("fcvtpu %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 10u: __asm__("fcvtas %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 11u: __asm__("fcvtau %0, %d1" : "=r"(out_u) : "w"(in_d)); break;
        case 12u: out_u = (in_d > 0.0)  ? UINT64_MAX : 0u; break;
        case 13u: out_u = (in_d >= 0.0) ? UINT64_MAX : 0u; break;
        case 14u: out_u = (in_d == 0.0) ? UINT64_MAX : 0u; break;
        case 15u: out_u = (in_d <= 0.0) ? UINT64_MAX : 0u; break;
        case 16u: out_u = (in_d < 0.0)  ? UINT64_MAX : 0u; break;
        case 17u: __asm__("frecpe %d0, %d1" : "=w"(out_d) : "w"(in_d)); memcpy(&out_u, &out_d, 8); break;
        case 18u: __asm__("frsqrte %d0, %d1" : "=w"(out_d) : "w"(in_d)); memcpy(&out_u, &out_d, 8); break;
        }
        s->v[op->rd].lo = out_u; s->v[op->rd].hi = 0;
    }
#else
    (void)is_d; (void)kind;
#endif
    A64_NEXT();
}

// ---- 5. NEON Vector Bitwise (AND/BIC/ORR/ORN/EOR/BSL/BIT/BIF) ----
static void a64_op_neon_mov_16b(A64State *s, const A64Op *op) {
    s->v[op->rd] = s->v[op->rn];
    A64_NEXT();
}
static void a64_op_neon_mov_8b(A64State *s, const A64Op *op) {
    s->v[op->rd].lo = s->v[op->rn].lo;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

void a64_op_neon_bit(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 4) != 0u;
    uint32_t kind = op->ra & 7u;
#if defined(__aarch64__)
    uint64x2_t n = vld1q_u64(&s->v[op->rn].lo);
    uint64x2_t m = vld1q_u64(&s->v[op->rm].lo);
    uint64x2_t r;
    switch (kind) {
    case 0u: r = vandq_u64(n, m); break;                              // AND
    case 1u: r = vbicq_u64(n, m); break;                              // BIC
    case 2u: r = vorrq_u64(n, m); break;                              // ORR / MOV
    case 3u: r = vornq_u64(n, m); break;                              // ORN
    case 4u: r = veorq_u64(n, m); break;                              // EOR
    case 5u: r = vbslq_u64(vld1q_u64(&s->v[op->rd].lo), n, m); break; // BSL
    case 6u: r = vbslq_u64(m, n, vld1q_u64(&s->v[op->rd].lo)); break; // BIT
    default: r = vbslq_u64(m, vld1q_u64(&s->v[op->rd].lo), n); break; // BIF
    }
    vst1q_u64(&s->v[op->rd].lo, r);
    if (!Q) s->v[op->rd].hi = 0;
#else
    uint64_t n0 = s->v[op->rn].lo, m0 = s->v[op->rm].lo, d0 = s->v[op->rd].lo;
    uint64_t r0 = 0;
    switch (kind) {
    case 0u: r0 = n0 & m0; break;
    case 1u: r0 = n0 & ~m0; break;
    case 2u: r0 = n0 | m0; break;
    case 3u: r0 = n0 | ~m0; break;
    case 4u: r0 = n0 ^ m0; break;
    case 5u: r0 = (n0 & d0) | (m0 & ~d0); break;
    case 6u: r0 = (n0 & m0) | (d0 & ~m0); break;
    default: r0 = (d0 & m0) | (n0 & ~m0); break;
    }
    s->v[op->rd].lo = r0;
    if (Q) {
        uint64_t n1 = s->v[op->rn].hi, m1 = s->v[op->rm].hi, d1 = s->v[op->rd].hi;
        uint64_t r1 = 0;
        switch (kind) {
        case 0u: r1 = n1 & m1; break;
        case 1u: r1 = n1 & ~m1; break;
        case 2u: r1 = n1 | m1; break;
        case 3u: r1 = n1 | ~m1; break;
        case 4u: r1 = n1 ^ m1; break;
        case 5u: r1 = (n1 & d1) | (m1 & ~d1); break;
        case 6u: r1 = (n1 & m1) | (d1 & ~m1); break;
        default: r1 = (d1 & m1) | (n1 & ~m1); break;
        }
        s->v[op->rd].hi = r1;
    } else {
        s->v[op->rd].hi = 0;
    }
#endif
    A64_NEXT();
}

// ---- 6. NEON Vector FP 3-Same (.2S / .4S / .2D) ----
#if defined(__aarch64__)
static void a64_op_neon_fadd_4s(A64State *s, const A64Op *op) {
    vst1q_f32((float *)&s->v[op->rd], vaddq_f32(a64_ldq_f32(s, op->rn), a64_ldq_f32(s, op->rm)));
    A64_NEXT();
}
static void a64_op_neon_fsub_4s(A64State *s, const A64Op *op) {
    vst1q_f32((float *)&s->v[op->rd], vsubq_f32(a64_ldq_f32(s, op->rn), a64_ldq_f32(s, op->rm)));
    A64_NEXT();
}
static void a64_op_neon_fmul_4s(A64State *s, const A64Op *op) {
    vst1q_f32((float *)&s->v[op->rd], vmulq_f32(a64_ldq_f32(s, op->rn), a64_ldq_f32(s, op->rm)));
    A64_NEXT();
}
static void a64_op_neon_fmla_4s(A64State *s, const A64Op *op) {
    vst1q_f32((float *)&s->v[op->rd], vfmaq_f32(a64_ldq_f32(s, op->rd), a64_ldq_f32(s, op->rn), a64_ldq_f32(s, op->rm)));
    A64_NEXT();
}
static void a64_op_neon_fmls_4s(A64State *s, const A64Op *op) {
    vst1q_f32((float *)&s->v[op->rd], vfmsq_f32(a64_ldq_f32(s, op->rd), a64_ldq_f32(s, op->rn), a64_ldq_f32(s, op->rm)));
    A64_NEXT();
}
#endif
void a64_op_neon_fp3(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    bool is_d = ((op->ra >> 5) & 1u) != 0u;
    uint32_t kind = op->ra & 0x1Fu;
#if defined(__aarch64__)
    if (!is_d) {
        float32x4_t a = a64_ldq_f32(s, op->rn), b = a64_ldq_f32(s, op->rm), r;
        switch (kind) {
        case 0u:  r = vaddq_f32(a, b); break;                              // FADD
        case 1u:  r = vsubq_f32(a, b); break;                              // FSUB
        case 2u:  r = vmulq_f32(a, b); break;                              // FMUL
        case 3u:  r = vdivq_f32(a, b); break;                              // FDIV
        case 4u:  r = vfmaq_f32(a64_ldq_f32(s, op->rd), a, b); break;      // FMLA
        case 5u:  r = vfmsq_f32(a64_ldq_f32(s, op->rd), a, b); break;      // FMLS
        case 6u:  r = vmaxq_f32(a, b); break;                              // FMAX
        case 7u:  r = vminq_f32(a, b); break;                              // FMIN
        case 8u:  r = vmaxnmq_f32(a, b); break;                            // FMAXNM
        case 9u:  r = vminnmq_f32(a, b); break;                            // FMINNM
        case 10u: r = vreinterpretq_f32_u32(vceqq_f32(a, b)); break;       // FCMEQ
        case 11u: r = vreinterpretq_f32_u32(vcgeq_f32(a, b)); break;       // FCMGE
        case 12u: r = vreinterpretq_f32_u32(vcgtq_f32(a, b)); break;       // FCMGT
        case 13u: r = vreinterpretq_f32_u32(vcageq_f32(a, b)); break;      // FACGE
        case 14u: r = vreinterpretq_f32_u32(vcagtq_f32(a, b)); break;      // FACGT
        case 15u: r = vabdq_f32(a, b); break;                              // FABD
        case 16u: r = vrecpsq_f32(a, b); break;                            // FRECPS
        case 17u: r = vrsqrtsq_f32(a, b); break;                           // FRSQRTS
        case 18u: r = vmulxq_f32(a, b); break;                             // FMULX
        case 19u: r = Q ? vpaddq_f32(a, b) : vcombine_f32(vpadd_f32(vget_low_f32(a), vget_low_f32(b)), vdup_n_f32(0)); break; // FADDP
        default:  r = a; break;
        }
        a64_stq_f32(s, op->rd, r, Q);
    } else {
        float64x2_t a = a64_ldq_f64(s, op->rn), b = a64_ldq_f64(s, op->rm), r;
        switch (kind) {
        case 0u:  r = vaddq_f64(a, b); break;
        case 1u:  r = vsubq_f64(a, b); break;
        case 2u:  r = vmulq_f64(a, b); break;
        case 3u:  r = vdivq_f64(a, b); break;
        case 4u:  r = vfmaq_f64(a64_ldq_f64(s, op->rd), a, b); break;
        case 5u:  r = vfmsq_f64(a64_ldq_f64(s, op->rd), a, b); break;
        case 6u:  r = vmaxq_f64(a, b); break;
        case 7u:  r = vminq_f64(a, b); break;
        case 8u:  r = vmaxnmq_f64(a, b); break;
        case 9u:  r = vminnmq_f64(a, b); break;
        case 10u: r = vreinterpretq_f64_u64(vceqq_f64(a, b)); break;
        case 11u: r = vreinterpretq_f64_u64(vcgeq_f64(a, b)); break;
        case 12u: r = vreinterpretq_f64_u64(vcgtq_f64(a, b)); break;
        case 13u: r = vreinterpretq_f64_u64(vcageq_f64(a, b)); break;
        case 14u: r = vreinterpretq_f64_u64(vcagtq_f64(a, b)); break;
        case 15u: r = vabdq_f64(a, b); break;
        case 16u: r = vrecpsq_f64(a, b); break;
        case 17u: r = vrsqrtsq_f64(a, b); break;
        case 18u: r = vmulxq_f64(a, b); break;
        case 19u: r = vpaddq_f64(a, b); break;
        default:  r = a; break;
        }
        a64_stq_f64(s, op->rd, r);
    }
#else
    (void)Q; (void)is_d; (void)kind;
#endif
    A64_NEXT();
}

// ---- 7. NEON Vector / Scalar FP & Int by Indexed Element ----
#if defined(__aarch64__)
static void a64_op_neon_fmul_4s_elem(A64State *s, const A64Op *op) {
    float scalar;
    memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + op->aux * 4u, 4);
    vst1q_f32((float *)&s->v[op->rd], vmulq_n_f32(a64_ldq_f32(s, op->rn), scalar));
    A64_NEXT();
}
static void a64_op_neon_fmla_4s_elem(A64State *s, const A64Op *op) {
    float scalar;
    memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + op->aux * 4u, 4);
    vst1q_f32((float *)&s->v[op->rd], vfmaq_n_f32(a64_ldq_f32(s, op->rd), a64_ldq_f32(s, op->rn), scalar));
    A64_NEXT();
}
static void a64_op_neon_fmls_4s_elem(A64State *s, const A64Op *op) {
    float scalar;
    memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + op->aux * 4u, 4);
    vst1q_f32((float *)&s->v[op->rd], vfmsq_n_f32(a64_ldq_f32(s, op->rd), a64_ldq_f32(s, op->rn), scalar));
    A64_NEXT();
}
#endif

void a64_op_neon_elem(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    uint32_t size = (op->ra >> 4) & 3u; // 1=H, 2=S, 3=D
    uint32_t kind = op->ra & 15u; // 0=FMUL,1=FMLA,2=FMLS,3=FMULX,4=MUL,5=MLA,6=MLS,8=SFMUL,9=SFMLA,10=SFMLS
    uint32_t idx = op->aux & 7u;
#if defined(__aarch64__)
    if (kind >= 8u) { // Scalar FP by element
        if (size == 2u) {
            float a, b, d, r = 0.0f;
            memcpy(&a, &s->v[op->rn].lo, 4);
            memcpy(&b, ((const uint8_t *)&s->v[op->rm]) + idx * 4u, 4);
            memcpy(&d, &s->v[op->rd].lo, 4);
            if (kind == 8u) r = a * b;
            else if (kind == 9u) r = fmaf(a, b, d);
            else r = fmaf(-a, b, d);
            uint32_t u; memcpy(&u, &r, 4); s->v[op->rd].lo = u; s->v[op->rd].hi = 0;
        } else {
            double a, b, d, r = 0.0;
            memcpy(&a, &s->v[op->rn].lo, 8);
            memcpy(&b, ((const uint8_t *)&s->v[op->rm]) + idx * 8u, 8);
            memcpy(&d, &s->v[op->rd].lo, 8);
            if (kind == 8u) r = a * b;
            else if (kind == 9u) r = fma(a, b, d);
            else r = fma(-a, b, d);
            memcpy(&s->v[op->rd].lo, &r, 8); s->v[op->rd].hi = 0;
        }
        A64_NEXT();
    }
    if (kind <= 3u) { // Vector FP by element
        if (size == 2u) {
            float32x4_t a = a64_ldq_f32(s, op->rn);
            float scalar; memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + idx * 4u, 4);
            float32x4_t b = vdupq_n_f32(scalar), r;
            if (kind == 0u)      r = vmulq_f32(a, b);
            else if (kind == 1u) r = vfmaq_f32(a64_ldq_f32(s, op->rd), a, b);
            else if (kind == 2u) r = vfmsq_f32(a64_ldq_f32(s, op->rd), a, b);
            else                 r = vmulxq_f32(a, b);
            a64_stq_f32(s, op->rd, r, Q);
        } else {
            float64x2_t a = a64_ldq_f64(s, op->rn);
            double scalar; memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + idx * 8u, 8);
            float64x2_t b = vdupq_n_f64(scalar), r;
            if (kind == 0u)      r = vmulq_f64(a, b);
            else if (kind == 1u) r = vfmaq_f64(a64_ldq_f64(s, op->rd), a, b);
            else if (kind == 2u) r = vfmsq_f64(a64_ldq_f64(s, op->rd), a, b);
            else                 r = vmulxq_f64(a, b);
            a64_stq_f64(s, op->rd, r);
        }
        A64_NEXT();
    }
    // Vector Int MUL/MLA/MLS by element (H=1, S=2)
    if (size == 1u) {
        int16x8_t a = vld1q_s16((const int16_t *)&s->v[op->rn]);
        int16_t scalar; memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + idx * 2u, 2);
        int16x8_t b = vdupq_n_s16(scalar), r;
        if (kind == 4u)      r = vmulq_s16(a, b);
        else if (kind == 5u) r = vmlaq_s16(vld1q_s16((const int16_t *)&s->v[op->rd]), a, b);
        else                 r = vmlsq_s16(vld1q_s16((const int16_t *)&s->v[op->rd]), a, b);
        vst1q_s16((int16_t *)&s->v[op->rd], r);
        a64_vzero_hi(s, op->rd, Q);
    } else {
        int32x4_t a = vld1q_s32((const int32_t *)&s->v[op->rn]);
        int32_t scalar; memcpy(&scalar, ((const uint8_t *)&s->v[op->rm]) + idx * 4u, 4);
        int32x4_t b = vdupq_n_s32(scalar), r;
        if (kind == 4u)      r = vmulq_s32(a, b);
        else if (kind == 5u) r = vmlaq_s32(vld1q_s32((const int32_t *)&s->v[op->rd]), a, b);
        else                 r = vmlsq_s32(vld1q_s32((const int32_t *)&s->v[op->rd]), a, b);
        vst1q_s32((int32_t *)&s->v[op->rd], r);
        a64_vzero_hi(s, op->rd, Q);
    }
#else
    (void)Q; (void)size; (void)kind; (void)idx;
#endif
    A64_NEXT();
}

// ---- 8. NEON Vector Integer 3-Same (ADD/SUB/MUL/MLA/MLS/CM*/MIN/MAX/SSHL/USHL) ----
void a64_op_neon_int3(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    uint32_t size = (op->ra >> 4) & 3u; // 0=B,1=H,2=S,3=D
    uint32_t kind = op->ra & 15u;
#if defined(__aarch64__)
    uint8x16_t a = a64_ldq_u8(s, op->rn), b = a64_ldq_u8(s, op->rm), d = a64_ldq_u8(s, op->rd), r = a;
#define INT3_OP(fn8, fn16, fn32, fn64) \
    switch (size) { \
    case 0u: r = fn8(a, b); break; \
    case 1u: r = vreinterpretq_u8_u16(fn16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b))); break; \
    case 2u: r = vreinterpretq_u8_u32(fn32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b))); break; \
    default: r = vreinterpretq_u8_u64(fn64(vreinterpretq_u64_u8(a), vreinterpretq_u64_u8(b))); break; \
    }
#define INT3_SOP(fn8, fn16, fn32, fn64) \
    switch (size) { \
    case 0u: r = vreinterpretq_u8_s8(fn8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b))); break; \
    case 1u: r = vreinterpretq_u8_s16(fn16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b))); break; \
    case 2u: r = vreinterpretq_u8_s32(fn32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b))); break; \
    default: r = vreinterpretq_u8_s64(fn64(vreinterpretq_s64_u8(a), vreinterpretq_s64_u8(b))); break; \
    }
    switch (kind) {
    case 0u: INT3_OP(vaddq_u8, vaddq_u16, vaddq_u32, vaddq_u64); break;   // ADD
    case 1u: INT3_OP(vsubq_u8, vsubq_u16, vsubq_u32, vsubq_u64); break;   // SUB
    case 2u: // MUL (B/H/S)
        if (size == 0u) r = vmulq_u8(a, b);
        else if (size == 1u) r = vreinterpretq_u8_u16(vmulq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
        else r = vreinterpretq_u8_u32(vmulq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
        break;
    case 3u: // MLA (B/H/S)
        if (size == 0u) r = vmlaq_u8(d, a, b);
        else if (size == 1u) r = vreinterpretq_u8_u16(vmlaq_u16(vreinterpretq_u16_u8(d), vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
        else r = vreinterpretq_u8_u32(vmlaq_u32(vreinterpretq_u32_u8(d), vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
        break;
    case 4u: // MLS (B/H/S)
        if (size == 0u) r = vmlsq_u8(d, a, b);
        else if (size == 1u) r = vreinterpretq_u8_u16(vmlsq_u16(vreinterpretq_u16_u8(d), vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
        else r = vreinterpretq_u8_u32(vmlsq_u32(vreinterpretq_u32_u8(d), vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
        break;
    case 5u: INT3_OP(vceqq_u8, vceqq_u16, vceqq_u32, vceqq_u64); break;   // CMEQ
    case 6u: // CMGT (signed)
        switch (size) {
        case 0u: r = vcgtq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)); break;
        case 1u: r = vreinterpretq_u8_u16(vcgtq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b))); break;
        case 2u: r = vreinterpretq_u8_u32(vcgtq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b))); break;
        default: r = vreinterpretq_u8_u64(vcgtq_s64(vreinterpretq_s64_u8(a), vreinterpretq_s64_u8(b))); break;
        }
        break;
    case 7u: // CMGE (signed)
        switch (size) {
        case 0u: r = vcgeq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)); break;
        case 1u: r = vreinterpretq_u8_u16(vcgeq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b))); break;
        case 2u: r = vreinterpretq_u8_u32(vcgeq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b))); break;
        default: r = vreinterpretq_u8_u64(vcgeq_s64(vreinterpretq_s64_u8(a), vreinterpretq_s64_u8(b))); break;
        }
        break;
    case 8u: INT3_OP(vcgtq_u8, vcgtq_u16, vcgtq_u32, vcgtq_u64); break;   // CMHI (unsigned >)
    case 9u: INT3_OP(vcgeq_u8, vcgeq_u16, vcgeq_u32, vcgeq_u64); break;   // CMHS (unsigned >=)
    case 10u: INT3_OP(vtstq_u8, vtstq_u16, vtstq_u32, vtstq_u64); break;  // CMTST
    case 11u: // SMAX (B/H/S)
        if (size == 0u) r = vreinterpretq_u8_s8(vmaxq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)));
        else if (size == 1u) r = vreinterpretq_u8_s16(vmaxq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b)));
        else r = vreinterpretq_u8_s32(vmaxq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b)));
        break;
    case 12u: // SMIN (B/H/S)
        if (size == 0u) r = vreinterpretq_u8_s8(vminq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)));
        else if (size == 1u) r = vreinterpretq_u8_s16(vminq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b)));
        else r = vreinterpretq_u8_s32(vminq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b)));
        break;
    case 13u: // UMAX (B/H/S)
        if (size == 0u) r = vmaxq_u8(a, b);
        else if (size == 1u) r = vreinterpretq_u8_u16(vmaxq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
        else r = vreinterpretq_u8_u32(vmaxq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
        break;
    case 14u: // UMIN (B/H/S)
        if (size == 0u) r = vminq_u8(a, b);
        else if (size == 1u) r = vreinterpretq_u8_u16(vminq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
        else r = vreinterpretq_u8_u32(vminq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
        break;
    default: // SSHL (aux==0) / USHL (aux==1)
        if (op->aux == 0u) {
            INT3_SOP(vshlq_s8, vshlq_s16, vshlq_s32, vshlq_s64);
        } else {
            switch (size) {
            case 0u: r = vshlq_u8(a, vreinterpretq_s8_u8(b)); break;
            case 1u: r = vreinterpretq_u8_u16(vshlq_u16(vreinterpretq_u16_u8(a), vreinterpretq_s16_u8(b))); break;
            case 2u: r = vreinterpretq_u8_u32(vshlq_u32(vreinterpretq_u32_u8(a), vreinterpretq_s32_u8(b))); break;
            default: r = vreinterpretq_u8_u64(vshlq_u64(vreinterpretq_u64_u8(a), vreinterpretq_s64_u8(b))); break;
            }
        }
        break;
    }
#undef INT3_OP
#undef INT3_SOP
    a64_stq_u8(s, op->rd, r, Q);
#else
    (void)Q; (void)size; (void)kind;
#endif
    A64_NEXT();
}

// ---- 9. NEON Vector 2-Reg Misc (SCVTF/UCVTF/FCVT*/FABS/FNEG/FSQRT/FCVTL/FCVTN/NOT/NEG/ABS/CNT/REV/CM*#0/XTN) ----
void a64_op_neon_2misc(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 7) != 0u;
    uint32_t size = (op->ra >> 5) & 3u;
    uint32_t kind = op->ra & 0x1Fu;
#if defined(__aarch64__)
    uint8x16_t a = a64_ldq_u8(s, op->rn), r = a;
    switch (kind) {
    case 0u: // SCVTF (size 0=S, 1=D)
        if (size == 0u) r = vreinterpretq_u8_f32(vcvtq_f32_s32(vreinterpretq_s32_u8(a)));
        else            r = vreinterpretq_u8_f64(vcvtq_f64_s64(vreinterpretq_s64_u8(a)));
        break;
    case 1u: // UCVTF
        if (size == 0u) r = vreinterpretq_u8_f32(vcvtq_f32_u32(vreinterpretq_u32_u8(a)));
        else            r = vreinterpretq_u8_f64(vcvtq_f64_u64(vreinterpretq_u64_u8(a)));
        break;
    case 2u: // FCVTZS
        if (size == 0u) r = vreinterpretq_u8_s32(vcvtq_s32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_s64(vcvtq_s64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 3u: // FCVTZU
        if (size == 0u) r = vreinterpretq_u8_u32(vcvtq_u32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_u64(vcvtq_u64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 4u: // FCVTNS
        if (size == 0u) r = vreinterpretq_u8_s32(vcvtnq_s32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_s64(vcvtnq_s64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 5u: // FCVTNU
        if (size == 0u) r = vreinterpretq_u8_u32(vcvtnq_u32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_u64(vcvtnq_u64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 6u: // FCVTMS
        if (size == 0u) r = vreinterpretq_u8_s32(vcvtmq_s32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_s64(vcvtmq_s64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 7u: // FCVTMU
        if (size == 0u) r = vreinterpretq_u8_u32(vcvtmq_u32_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_u64(vcvtmq_u64_f64(vreinterpretq_f64_u8(a)));
        break;
    case 8u: // FABS
        if (size == 0u) r = vreinterpretq_u8_f32(vabsq_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_f64(vabsq_f64(vreinterpretq_f64_u8(a)));
        break;
    case 9u: // FNEG
        if (size == 0u) r = vreinterpretq_u8_f32(vnegq_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_f64(vnegq_f64(vreinterpretq_f64_u8(a)));
        break;
    case 10u: // FSQRT
        if (size == 0u) r = vreinterpretq_u8_f32(vsqrtq_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_f64(vsqrtq_f64(vreinterpretq_f64_u8(a)));
        break;
    case 11u: // FCVTL / FCVTL2 (2S -> 2D)
        if (!Q) r = vreinterpretq_u8_f64(vcvt_f64_f32(vget_low_f32(vreinterpretq_f32_u8(a))));
        else    r = vreinterpretq_u8_f64(vcvt_high_f64_f32(vreinterpretq_f32_u8(a)));
        a64_stq_u8(s, op->rd, r, true);
        A64_NEXT();
    case 12u: // FCVTN / FCVTN2 (2D -> 2S)
        if (!Q) {
            float32x2_t lo = vcvt_f32_f64(vreinterpretq_f64_u8(a));
            vst1_f32((float *)&s->v[op->rd].lo, lo);
            s->v[op->rd].hi = 0;
        } else {
            float32x2_t hi = vcvt_f32_f64(vreinterpretq_f64_u8(a));
            vst1_f32((float *)&s->v[op->rd].hi, hi);
        }
        A64_NEXT();
    case 13u: r = vmvnq_u8(a); break; // NOT / MVN
    case 14u: // NEG (int)
        switch (size) {
        case 0u: r = vreinterpretq_u8_s8(vnegq_s8(vreinterpretq_s8_u8(a))); break;
        case 1u: r = vreinterpretq_u8_s16(vnegq_s16(vreinterpretq_s16_u8(a))); break;
        case 2u: r = vreinterpretq_u8_s32(vnegq_s32(vreinterpretq_s32_u8(a))); break;
        default: r = vreinterpretq_u8_s64(vnegq_s64(vreinterpretq_s64_u8(a))); break;
        }
        break;
    case 15u: // ABS (int)
        switch (size) {
        case 0u: r = vreinterpretq_u8_s8(vabsq_s8(vreinterpretq_s8_u8(a))); break;
        case 1u: r = vreinterpretq_u8_s16(vabsq_s16(vreinterpretq_s16_u8(a))); break;
        case 2u: r = vreinterpretq_u8_s32(vabsq_s32(vreinterpretq_s32_u8(a))); break;
        default: r = vreinterpretq_u8_s64(vabsq_s64(vreinterpretq_s64_u8(a))); break;
        }
        break;
    case 16u: r = vcntq_u8(a); break; // CNT
    case 17u: // REV64 / REV32 / REV16 (op->aux = 0:REV64, 1:REV32, 2:REV16)
        if (op->aux == 0u) {
            if (size == 0u) r = vrev64q_u8(a);
            else if (size == 1u) r = vreinterpretq_u8_u16(vrev64q_u16(vreinterpretq_u16_u8(a)));
            else r = vreinterpretq_u8_u32(vrev64q_u32(vreinterpretq_u32_u8(a)));
        } else if (op->aux == 1u) {
            if (size == 0u) r = vrev32q_u8(a);
            else r = vreinterpretq_u8_u16(vrev32q_u16(vreinterpretq_u16_u8(a)));
        } else {
            r = vrev16q_u8(a);
        }
        break;
    case 18u: // XTN / XTN2 (size: 0=H->B, 1=S->H, 2=D->S)
        if (!Q) {
            if (size == 0u) vst1_u8((uint8_t *)&s->v[op->rd].lo, vmovn_u16(vreinterpretq_u16_u8(a)));
            else if (size == 1u) vst1_u16((uint16_t *)&s->v[op->rd].lo, vmovn_u32(vreinterpretq_u32_u8(a)));
            else vst1_u32((uint32_t *)&s->v[op->rd].lo, vmovn_u64(vreinterpretq_u64_u8(a)));
            s->v[op->rd].hi = 0;
        } else {
            if (size == 0u) vst1_u8((uint8_t *)&s->v[op->rd].hi, vmovn_u16(vreinterpretq_u16_u8(a)));
            else if (size == 1u) vst1_u16((uint16_t *)&s->v[op->rd].hi, vmovn_u32(vreinterpretq_u32_u8(a)));
            else vst1_u32((uint32_t *)&s->v[op->rd].hi, vmovn_u64(vreinterpretq_u64_u8(a)));
        }
        A64_NEXT();
    case 19u: // Int compare against zero: aux=0:CMGT, 1:CMGE, 2:CMEQ, 3:CMLE, 4:CMLT
#define CM0_DO(fn8, fn16, fn32, fn64) \
        switch (size) { \
        case 0u: r = fn8(vreinterpretq_s8_u8(a)); break; \
        case 1u: r = vreinterpretq_u8_u16(fn16(vreinterpretq_s16_u8(a))); break; \
        case 2u: r = vreinterpretq_u8_u32(fn32(vreinterpretq_s32_u8(a))); break; \
        default: r = vreinterpretq_u8_u64(fn64(vreinterpretq_s64_u8(a))); break; \
        }
        switch (op->aux) {
        case 0u: CM0_DO(vcgtzq_s8, vcgtzq_s16, vcgtzq_s32, vcgtzq_s64); break;
        case 1u: CM0_DO(vcgezq_s8, vcgezq_s16, vcgezq_s32, vcgezq_s64); break;
        case 2u: CM0_DO(vceqzq_s8, vceqzq_s16, vceqzq_s32, vceqzq_s64); break;
        case 3u: CM0_DO(vclezq_s8, vclezq_s16, vclezq_s32, vclezq_s64); break;
        default: CM0_DO(vcltzq_s8, vcltzq_s16, vcltzq_s32, vcltzq_s64); break;
        }
#undef CM0_DO
        break;
    case 20u: // FP compare against zero: aux=0:FCMGT, 1:FCMGE, 2:FCMEQ, 3:FCMLE, 4:FCMLT
        if (size == 0u) {
            float32x4_t f = vreinterpretq_f32_u8(a);
            switch (op->aux) {
            case 0u: r = vreinterpretq_u8_u32(vcgtzq_f32(f)); break;
            case 1u: r = vreinterpretq_u8_u32(vcgezq_f32(f)); break;
            case 2u: r = vreinterpretq_u8_u32(vceqzq_f32(f)); break;
            case 3u: r = vreinterpretq_u8_u32(vclezq_f32(f)); break;
            default: r = vreinterpretq_u8_u32(vcltzq_f32(f)); break;
            }
        } else {
            float64x2_t f = vreinterpretq_f64_u8(a);
            switch (op->aux) {
            case 0u: r = vreinterpretq_u8_u64(vcgtzq_f64(f)); break;
            case 1u: r = vreinterpretq_u8_u64(vcgezq_f64(f)); break;
            case 2u: r = vreinterpretq_u8_u64(vceqzq_f64(f)); break;
            case 3u: r = vreinterpretq_u8_u64(vclezq_f64(f)); break;
            default: r = vreinterpretq_u8_u64(vcltzq_f64(f)); break;
            }
        }
        break;
    case 21u: // FRECPE / FRSQRTE (aux=0:FRECPE, 1:FRSQRTE)
        if (size == 0u) r = vreinterpretq_u8_f32(op->aux ? vrsqrteq_f32(vreinterpretq_f32_u8(a)) : vrecpeq_f32(vreinterpretq_f32_u8(a)));
        else            r = vreinterpretq_u8_f64(op->aux ? vrsqrteq_f64(vreinterpretq_f64_u8(a)) : vrecpeq_f64(vreinterpretq_f64_u8(a)));
        break;
    case 22u: // FRINT* vector (aux = 0:N, 1:P, 2:M, 3:Z, 4:A, 5:I, 6:X)
        if (size == 0u) {
            float32x4_t f = vreinterpretq_f32_u8(a);
            switch (op->aux) {
            case 0u: r = vreinterpretq_u8_f32(vrndnq_f32(f)); break;
            case 1u: r = vreinterpretq_u8_f32(vrndpq_f32(f)); break;
            case 2u: r = vreinterpretq_u8_f32(vrndmq_f32(f)); break;
            case 3u: r = vreinterpretq_u8_f32(vrndq_f32(f)); break;
            case 4u: r = vreinterpretq_u8_f32(vrndaq_f32(f)); break;
            case 5u: r = vreinterpretq_u8_f32(vrndiq_f32(f)); break;
            default: r = vreinterpretq_u8_f32(vrndxq_f32(f)); break;
            }
        } else {
            float64x2_t f = vreinterpretq_f64_u8(a);
            switch (op->aux) {
            case 0u: r = vreinterpretq_u8_f64(vrndnq_f64(f)); break;
            case 1u: r = vreinterpretq_u8_f64(vrndpq_f64(f)); break;
            case 2u: r = vreinterpretq_u8_f64(vrndmq_f64(f)); break;
            case 3u: r = vreinterpretq_u8_f64(vrndq_f64(f)); break;
            case 4u: r = vreinterpretq_u8_f64(vrndaq_f64(f)); break;
            case 5u: r = vreinterpretq_u8_f64(vrndiq_f64(f)); break;
            default: r = vreinterpretq_u8_f64(vrndxq_f64(f)); break;
            }
        }
        break;
    }
    a64_stq_u8(s, op->rd, r, Q);
#else
    (void)Q; (void)size; (void)kind;
#endif
    A64_NEXT();
}

// ---- 10. NEON Shift by Immediate (SHL/SSHR/USHR/SSHLL/USHLL/SHRN/SLI/SRI) ----
void a64_op_neon_shift_imm(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    uint32_t size = (op->ra >> 4) & 3u; // 0=B,1=H,2=S,3=D
    uint32_t kind = op->ra & 15u;       // 0=SHL, 1=SSHR, 2=USHR, 3=SSHLL, 4=USHLL, 5=SHRN, 6=SLI, 7=SRI, 8=SSRA, 9=USRA
    uint32_t sh = op->aux;
#if defined(__aarch64__)
    if (kind == 3u || kind == 4u) { // SSHLL / USHLL (src size = 0/1/2 -> dst size = 1/2/3, always 128-bit dst)
        uint8x16_t vn = a64_ldq_u8(s, op->rn);
        uint8x16_t r;
        if (size == 0u) {
            if (kind == 3u) {
                int16x8_t w = Q ? vmovl_high_s8(vreinterpretq_s8_u8(vn)) : vmovl_s8(vget_low_s8(vreinterpretq_s8_u8(vn)));
                r = vreinterpretq_u8_s16(vshlq_s16(w, vdupq_n_s16((int16_t)sh)));
            } else {
                uint16x8_t w = Q ? vmovl_high_u8(vn) : vmovl_u8(vget_low_u8(vn));
                r = vreinterpretq_u8_u16(vshlq_u16(w, vdupq_n_s16((int16_t)sh)));
            }
        } else if (size == 1u) {
            if (kind == 3u) {
                int32x4_t w = Q ? vmovl_high_s16(vreinterpretq_s16_u8(vn)) : vmovl_s16(vget_low_s16(vreinterpretq_s16_u8(vn)));
                r = vreinterpretq_u8_s32(vshlq_s32(w, vdupq_n_s32((int32_t)sh)));
            } else {
                uint32x4_t w = Q ? vmovl_high_u16(vreinterpretq_u16_u8(vn)) : vmovl_u16(vget_low_u16(vreinterpretq_u16_u8(vn)));
                r = vreinterpretq_u8_u32(vshlq_u32(w, vdupq_n_s32((int32_t)sh)));
            }
        } else {
            if (kind == 3u) {
                int64x2_t w = Q ? vmovl_high_s32(vreinterpretq_s32_u8(vn)) : vmovl_s32(vget_low_s32(vreinterpretq_s32_u8(vn)));
                r = vreinterpretq_u8_s64(vshlq_s64(w, vdupq_n_s64((int64_t)sh)));
            } else {
                uint64x2_t w = Q ? vmovl_high_u32(vreinterpretq_u32_u8(vn)) : vmovl_u32(vget_low_u32(vreinterpretq_u32_u8(vn)));
                r = vreinterpretq_u8_u64(vshlq_u64(w, vdupq_n_s64((int64_t)sh)));
            }
        }
        vst1q_u8((uint8_t *)&s->v[op->rd], r);
        A64_NEXT();
    }
    if (kind == 5u) { // SHRN / SHRN2 (src size 1->0, 2->1, 3->2; sh in 1..esize/2)
        uint8x16_t vn = a64_ldq_u8(s, op->rn);
        uint64_t lo64;
        if (size == 0u) {
            uint8x8_t n = vmovn_u16(vshlq_u16(vreinterpretq_u16_u8(vn), vdupq_n_s16(-(int16_t)sh)));
            lo64 = vget_lane_u64(vreinterpret_u64_u8(n), 0);
        } else if (size == 1u) {
            uint16x4_t n = vmovn_u32(vshlq_u32(vreinterpretq_u32_u8(vn), vdupq_n_s32(-(int32_t)sh)));
            lo64 = vget_lane_u64(vreinterpret_u64_u16(n), 0);
        } else {
            uint32x2_t n = vmovn_u64(vshlq_u64(vreinterpretq_u64_u8(vn), vdupq_n_s64(-(int64_t)sh)));
            lo64 = vget_lane_u64(vreinterpret_u64_u32(n), 0);
        }
        if (!Q) { s->v[op->rd].lo = lo64; s->v[op->rd].hi = 0; }
        else    { s->v[op->rd].hi = lo64; }
        A64_NEXT();
    }
    uint8x16_t vn = a64_ldq_u8(s, op->rn);
    uint8x16_t vd = a64_ldq_u8(s, op->rd);
    uint8x16_t r;
    int32_t s_amt = (kind == 0u || kind == 6u) ? (int32_t)sh : -(int32_t)sh;
    bool is_signed = (kind == 1u || kind == 8u);
    uint8x16_t shifted;
    if (size == 0u) {
        shifted = is_signed ? vreinterpretq_u8_s8(vshlq_s8(vreinterpretq_s8_u8(vn), vdupq_n_s8((int8_t)s_amt)))
                            : vshlq_u8(vn, vdupq_n_s8((int8_t)s_amt));
    } else if (size == 1u) {
        shifted = is_signed ? vreinterpretq_u8_s16(vshlq_s16(vreinterpretq_s16_u8(vn), vdupq_n_s16((int16_t)s_amt)))
                            : vreinterpretq_u8_u16(vshlq_u16(vreinterpretq_u16_u8(vn), vdupq_n_s16((int16_t)s_amt)));
    } else if (size == 2u) {
        shifted = is_signed ? vreinterpretq_u8_s32(vshlq_s32(vreinterpretq_s32_u8(vn), vdupq_n_s32(s_amt)))
                            : vreinterpretq_u8_u32(vshlq_u32(vreinterpretq_u32_u8(vn), vdupq_n_s32(s_amt)));
    } else {
        shifted = is_signed ? vreinterpretq_u8_s64(vshlq_s64(vreinterpretq_s64_u8(vn), vdupq_n_s64((int64_t)s_amt)))
                            : vreinterpretq_u8_u64(vshlq_u64(vreinterpretq_u64_u8(vn), vdupq_n_s64((int64_t)s_amt)));
    }
    if (kind <= 2u) {
        r = shifted;
    } else if (kind == 8u || kind == 9u) { // SSRA / USRA
        if (size == 0u)      r = vaddq_u8(vd, shifted);
        else if (size == 1u) r = vreinterpretq_u8_u16(vaddq_u16(vreinterpretq_u16_u8(vd), vreinterpretq_u16_u8(shifted)));
        else if (size == 2u) r = vreinterpretq_u8_u32(vaddq_u32(vreinterpretq_u32_u8(vd), vreinterpretq_u32_u8(shifted)));
        else                 r = vreinterpretq_u8_u64(vaddq_u64(vreinterpretq_u64_u8(vd), vreinterpretq_u64_u8(shifted)));
    } else { // SLI (6) / SRI (7)
        uint32_t ebits = 8u << size;
        uint64_t emask = (ebits == 64u) ? UINT64_MAX : ((UINT64_C(1) << ebits) - 1u);
        uint64_t d_mask;
        if (kind == 6u) d_mask = (sh == 0u) ? 0u : ((UINT64_C(1) << sh) - 1u);
        else            d_mask = (sh >= ebits) ? emask : (emask & ~((UINT64_C(1) << (ebits - sh)) - 1u));
        uint8x16_t m;
        if (size == 0u)      m = vdupq_n_u8((uint8_t)d_mask);
        else if (size == 1u) m = vreinterpretq_u8_u16(vdupq_n_u16((uint16_t)d_mask));
        else if (size == 2u) m = vreinterpretq_u8_u32(vdupq_n_u32((uint32_t)d_mask));
        else                 m = vreinterpretq_u8_u64(vdupq_n_u64(d_mask));
        r = vbslq_u8(m, vd, shifted);
    }
    a64_stq_u8(s, op->rd, r, Q);
#else
    A64Vec a = s->v[op->rn], dv = s->v[op->rd], rv = {0, 0};
    if (kind == 3u || kind == 4u) {
        uint32_t n = 8u >> size, h = Q ? n : 0u;
        for (uint32_t i = 0; i < n; i++) {
            uint64_t v = (kind == 3u) ? (uint64_t)(a64_el_s(&a, size, h + i) << sh) : (a64_el_u(&a, size, h + i) << sh);
            a64_el_set(&rv, size + 1u, i, v);
        }
        s->v[op->rd] = rv;
        A64_NEXT();
    }
    if (kind == 5u) {
        uint32_t n = 8u >> size;
        for (uint32_t i = 0; i < n; i++) a64_el_set(&rv, size, i, a64_el_u(&a, size + 1u, i) >> sh);
        if (!Q) { s->v[op->rd].lo = rv.lo; s->v[op->rd].hi = 0; }
        else    { s->v[op->rd].hi = rv.lo; }
        A64_NEXT();
    }
    uint32_t lanes = (Q ? 16u : 8u) >> size;
    uint32_t ebits = 8u << size;
    uint64_t emask = (ebits == 64u) ? UINT64_MAX : ((UINT64_C(1) << ebits) - 1u);
    for (uint32_t i = 0; i < lanes; i++) {
        uint64_t x = a64_el_u(&a, size, i), d = a64_el_u(&dv, size, i), r = 0;
        switch (kind) {
        case 0u: r = (x << sh) & emask; break;
        case 1u: { int64_t sx = a64_sext(x, ebits); r = (sh >= ebits) ? (uint64_t)(sx >> 63) : (uint64_t)(sx >> sh); break; }
        case 2u: r = (sh >= ebits) ? 0u : (x >> sh); break;
        case 6u: { uint64_t lo_mask = (sh == 0u) ? 0u : ((UINT64_C(1) << sh) - 1u); r = ((x << sh) & ~lo_mask) | (d & lo_mask); break; }
        case 7u: { uint64_t hi_mask = (sh >= ebits) ? emask : (emask & ~((UINT64_C(1) << (ebits - sh)) - 1u)); r = (d & hi_mask) | ((sh >= ebits) ? 0u : (x >> sh)); break; }
        case 8u: { int64_t sx = a64_sext(x, ebits); r = (d + ((sh >= ebits) ? (uint64_t)(sx >> 63) : (uint64_t)(sx >> sh))) & emask; break; }
        default: r = (d + ((sh >= ebits) ? 0u : (x >> sh))) & emask; break;
        }
        a64_el_set(&rv, size, i, r);
    }
    s->v[op->rd] = rv;
    a64_vzero_hi(s, op->rd, Q);
#endif
    A64_NEXT();
}

// ---- 11. NEON Permute (UZP1/UZP2, TRN1/TRN2, ZIP1/ZIP2) & EXT ----
void a64_op_neon_perm(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t kind = op->ra & 7u; // 1=UZP1, 2=TRN1, 3=ZIP1, 5=UZP2, 6=TRN2, 7=ZIP2, 0=EXT
#if defined(__aarch64__)
    if (kind == 0u) { // EXT Vd, Vn, Vm, #imm4
        if (!Q) {
            uint32_t idx = op->aux & 7u;
            uint64_t n = s->v[op->rn].lo, m = s->v[op->rm].lo;
            s->v[op->rd].lo = (idx == 0u) ? n : ((n >> (idx * 8u)) | (m << ((8u - idx) * 8u)));
            s->v[op->rd].hi = 0;
        } else {
            static const uint8_t iota[16] = {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15};
            uint8x16x2_t pair = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, op->rm) }};
            uint8x16_t idx = vaddq_u8(vld1q_u8(iota), vdupq_n_u8((uint8_t)(op->aux & 15u)));
            vst1q_u8((uint8_t *)&s->v[op->rd], vqtbl2q_u8(pair, idx));
        }
        A64_NEXT();
    }
    if (Q) {
        uint8x16_t n = a64_ldq_u8(s, op->rn), m = a64_ldq_u8(s, op->rm), r;
        switch ((size << 3) | kind) {
        case (0u << 3) | 1u: r = vuzp1q_u8(n, m); break;
        case (0u << 3) | 5u: r = vuzp2q_u8(n, m); break;
        case (0u << 3) | 2u: r = vtrn1q_u8(n, m); break;
        case (0u << 3) | 6u: r = vtrn2q_u8(n, m); break;
        case (0u << 3) | 3u: r = vzip1q_u8(n, m); break;
        case (0u << 3) | 7u: r = vzip2q_u8(n, m); break;
        case (1u << 3) | 1u: r = vreinterpretq_u8_u16(vuzp1q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (1u << 3) | 5u: r = vreinterpretq_u8_u16(vuzp2q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (1u << 3) | 2u: r = vreinterpretq_u8_u16(vtrn1q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (1u << 3) | 6u: r = vreinterpretq_u8_u16(vtrn2q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (1u << 3) | 3u: r = vreinterpretq_u8_u16(vzip1q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (1u << 3) | 7u: r = vreinterpretq_u8_u16(vzip2q_u16(vreinterpretq_u16_u8(n), vreinterpretq_u16_u8(m))); break;
        case (2u << 3) | 1u: r = vreinterpretq_u8_u32(vuzp1q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (2u << 3) | 5u: r = vreinterpretq_u8_u32(vuzp2q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (2u << 3) | 2u: r = vreinterpretq_u8_u32(vtrn1q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (2u << 3) | 6u: r = vreinterpretq_u8_u32(vtrn2q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (2u << 3) | 3u: r = vreinterpretq_u8_u32(vzip1q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (2u << 3) | 7u: r = vreinterpretq_u8_u32(vzip2q_u32(vreinterpretq_u32_u8(n), vreinterpretq_u32_u8(m))); break;
        case (3u << 3) | 1u: case (3u << 3) | 2u: case (3u << 3) | 3u:
            r = vreinterpretq_u8_u64(vzip1q_u64(vreinterpretq_u64_u8(n), vreinterpretq_u64_u8(m))); break;
        default:
            r = vreinterpretq_u8_u64(vzip2q_u64(vreinterpretq_u64_u8(n), vreinterpretq_u64_u8(m))); break;
        }
        vst1q_u8((uint8_t *)&s->v[op->rd], r);
    } else {
        uint8x8_t n = vld1_u8((const uint8_t *)&s->v[op->rn].lo);
        uint8x8_t m = vld1_u8((const uint8_t *)&s->v[op->rm].lo);
        uint8x8_t r;
        switch ((size << 3) | kind) {
        case (0u << 3) | 1u: r = vuzp1_u8(n, m); break;
        case (0u << 3) | 5u: r = vuzp2_u8(n, m); break;
        case (0u << 3) | 2u: r = vtrn1_u8(n, m); break;
        case (0u << 3) | 6u: r = vtrn2_u8(n, m); break;
        case (0u << 3) | 3u: r = vzip1_u8(n, m); break;
        case (0u << 3) | 7u: r = vzip2_u8(n, m); break;
        case (1u << 3) | 1u: r = vreinterpret_u8_u16(vuzp1_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (1u << 3) | 5u: r = vreinterpret_u8_u16(vuzp2_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (1u << 3) | 2u: r = vreinterpret_u8_u16(vtrn1_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (1u << 3) | 6u: r = vreinterpret_u8_u16(vtrn2_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (1u << 3) | 3u: r = vreinterpret_u8_u16(vzip1_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (1u << 3) | 7u: r = vreinterpret_u8_u16(vzip2_u16(vreinterpret_u16_u8(n), vreinterpret_u16_u8(m))); break;
        case (2u << 3) | 1u: case (2u << 3) | 2u: case (2u << 3) | 3u:
            r = vreinterpret_u8_u32(vzip1_u32(vreinterpret_u32_u8(n), vreinterpret_u32_u8(m))); break;
        default:
            r = vreinterpret_u8_u32(vzip2_u32(vreinterpret_u32_u8(n), vreinterpret_u32_u8(m))); break;
        }
        vst1_u8((uint8_t *)&s->v[op->rd].lo, r);
        s->v[op->rd].hi = 0;
    }
#else
    if (kind == 0u) {
        uint32_t bytes = Q ? 16u : 8u;
        uint32_t idx = op->aux & (bytes - 1u);
        uint8_t buf[32];
        memcpy(buf, &s->v[op->rn], 16);
        memcpy(buf + bytes, &s->v[op->rm], 16);
        A64Vec out = {0, 0};
        for (uint32_t i = 0; i < bytes; i++) ((uint8_t *)&out)[i] = buf[idx + i];
        s->v[op->rd] = out;
        a64_vzero_hi(s, op->rd, Q);
        A64_NEXT();
    }
    uint32_t lanes = (Q ? 16u : 8u) >> size;
    A64Vec vn = s->v[op->rn], vm = s->v[op->rm], out = {0, 0};
    if (kind == 1u || kind == 5u) {
        uint32_t part = (kind == 5u) ? 1u : 0u, half = lanes >> 1;
        for (uint32_t i = 0; i < half; i++) {
            a64_el_set(&out, size, i, a64_el_u(&vn, size, 2u * i + part));
            a64_el_set(&out, size, half + i, a64_el_u(&vm, size, 2u * i + part));
        }
    } else if (kind == 2u || kind == 6u) {
        uint32_t part = (kind == 6u) ? 1u : 0u;
        for (uint32_t i = 0; i < lanes; i += 2u) {
            a64_el_set(&out, size, i, a64_el_u(&vn, size, i + part));
            a64_el_set(&out, size, i + 1u, a64_el_u(&vm, size, i + part));
        }
    } else {
        uint32_t base = (kind == 7u) ? (lanes >> 1) : 0u;
        for (uint32_t i = 0; i < (lanes >> 1); i++) {
            a64_el_set(&out, size, 2u * i, a64_el_u(&vn, size, base + i));
            a64_el_set(&out, size, 2u * i + 1u, a64_el_u(&vm, size, base + i));
        }
    }
    s->v[op->rd] = out;
    a64_vzero_hi(s, op->rd, Q);
#endif
    A64_NEXT();
}

// ---- 12. FCCMP / FCCMPE ----
static void a64_op_fp_ccmp(A64State *s, const A64Op *op) {
    bool is_d = (op->ra >> 4) != 0u;
    uint32_t nzcv_imm = (op->ra & 15u) << 28;
    if (!a64_cond_ok(s->nzcv, op->aux)) {
        s->nzcv = nzcv_imm;
        A64_NEXT();
    }
    uint32_t nzcv;
    if (is_d) {
        double a, b;
        memcpy(&a, &s->v[op->rn].lo, 8);
        memcpy(&b, &s->v[op->rm].lo, 8);
        if (isnan(a) || isnan(b)) nzcv = 0x30000000u;
        else if (a == b) nzcv = 0x60000000u;
        else if (a < b)  nzcv = 0x80000000u;
        else             nzcv = 0x20000000u;
    } else {
        float a, b;
        memcpy(&a, &s->v[op->rn].lo, 4);
        memcpy(&b, &s->v[op->rm].lo, 4);
        if (isnan(a) || isnan(b)) nzcv = 0x30000000u;
        else if (a == b) nzcv = 0x60000000u;
        else if (a < b)  nzcv = 0x80000000u;
        else             nzcv = 0x20000000u;
    }
    s->nzcv = nzcv;
    A64_NEXT();
}

// ---- 13. NEON Scalar DUP (MOV Bd/Hd/Sd/Dd, Vn.T[idx]) ----
static void a64_op_neon_scalar_dup(A64State *s, const A64Op *op) {
    s->v[op->rd].lo = a64_el_u(&s->v[op->rn], op->ra, op->aux);
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

// ---- 14. NEON Pairwise (ADDP / SMAXP / SMINP / UMAXP / UMINP / FMAXP / FMINP / FMAXNMP / FMINNMP) ----
static void a64_op_neon_pairwise(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 6) != 0u;
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t kind = op->ra & 15u; // 0=ADDP, 1=SMAXP, 2=SMINP, 3=UMAXP, 4=UMINP, 5=FMAXP, 6=FMINP, 7=FMAXNMP, 8=FMINNMP
#if defined(__aarch64__)
    if (kind >= 5u) { // FP pairwise
        bool is_d = (size & 1u) != 0u;
        if (!is_d) {
            float32x4_t a = a64_ldq_f32(s, op->rn), b = a64_ldq_f32(s, op->rm), r;
            if (Q) {
                switch (kind) {
                case 5u: r = vpmaxq_f32(a, b); break;
                case 6u: r = vpminq_f32(a, b); break;
                case 7u: r = vpmaxnmq_f32(a, b); break;
                default: r = vpminnmq_f32(a, b); break;
                }
            } else {
                float32x2_t al = vget_low_f32(a), bl = vget_low_f32(b), rl;
                switch (kind) {
                case 5u: rl = vpmax_f32(al, bl); break;
                case 6u: rl = vpmin_f32(al, bl); break;
                case 7u: rl = vpmaxnm_f32(al, bl); break;
                default: rl = vpminnm_f32(al, bl); break;
                }
                r = vcombine_f32(rl, vdup_n_f32(0));
            }
            a64_stq_f32(s, op->rd, r, Q);
        } else {
            float64x2_t a = a64_ldq_f64(s, op->rn), b = a64_ldq_f64(s, op->rm), r;
            switch (kind) {
            case 5u: r = vpmaxq_f64(a, b); break;
            case 6u: r = vpminq_f64(a, b); break;
            case 7u: r = vpmaxnmq_f64(a, b); break;
            default: r = vpminnmq_f64(a, b); break;
            }
            a64_stq_f64(s, op->rd, r);
        }
        A64_NEXT();
    }
    uint8x16_t a = a64_ldq_u8(s, op->rn), b = a64_ldq_u8(s, op->rm), r = a;
    if (Q) {
        switch (kind) {
        case 0u: // ADDP 128-bit
            if (size == 0u) r = vpaddq_u8(a, b);
            else if (size == 1u) r = vreinterpretq_u8_u16(vpaddq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
            else if (size == 2u) r = vreinterpretq_u8_u32(vpaddq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
            else                 r = vreinterpretq_u8_u64(vpaddq_u64(vreinterpretq_u64_u8(a), vreinterpretq_u64_u8(b)));
            break;
        case 1u: // SMAXP
            if (size == 0u) r = vreinterpretq_u8_s8(vpmaxq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)));
            else if (size == 1u) r = vreinterpretq_u8_s16(vpmaxq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b)));
            else r = vreinterpretq_u8_s32(vpmaxq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b)));
            break;
        case 2u: // SMINP
            if (size == 0u) r = vreinterpretq_u8_s8(vpminq_s8(vreinterpretq_s8_u8(a), vreinterpretq_s8_u8(b)));
            else if (size == 1u) r = vreinterpretq_u8_s16(vpminq_s16(vreinterpretq_s16_u8(a), vreinterpretq_s16_u8(b)));
            else r = vreinterpretq_u8_s32(vpminq_s32(vreinterpretq_s32_u8(a), vreinterpretq_s32_u8(b)));
            break;
        case 3u: // UMAXP
            if (size == 0u) r = vpmaxq_u8(a, b);
            else if (size == 1u) r = vreinterpretq_u8_u16(vpmaxq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
            else r = vreinterpretq_u8_u32(vpmaxq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
            break;
        default: // UMINP
            if (size == 0u) r = vpminq_u8(a, b);
            else if (size == 1u) r = vreinterpretq_u8_u16(vpminq_u16(vreinterpretq_u16_u8(a), vreinterpretq_u16_u8(b)));
            else r = vreinterpretq_u8_u32(vpminq_u32(vreinterpretq_u32_u8(a), vreinterpretq_u32_u8(b)));
            break;
        }
        a64_stq_u8(s, op->rd, r, true);
    } else {
        uint8x8_t al = vget_low_u8(a), bl = vget_low_u8(b), rl = al;
        switch (kind) {
        case 0u:
            if (size == 0u) rl = vpadd_u8(al, bl);
            else if (size == 1u) rl = vreinterpret_u8_u16(vpadd_u16(vreinterpret_u16_u8(al), vreinterpret_u16_u8(bl)));
            else rl = vreinterpret_u8_u32(vpadd_u32(vreinterpret_u32_u8(al), vreinterpret_u32_u8(bl)));
            break;
        case 1u:
            if (size == 0u) rl = vreinterpret_u8_s8(vpmax_s8(vreinterpret_s8_u8(al), vreinterpret_s8_u8(bl)));
            else if (size == 1u) rl = vreinterpret_u8_s16(vpmax_s16(vreinterpret_s16_u8(al), vreinterpret_s16_u8(bl)));
            else rl = vreinterpret_u8_s32(vpmax_s32(vreinterpret_s32_u8(al), vreinterpret_s32_u8(bl)));
            break;
        case 2u:
            if (size == 0u) rl = vreinterpret_u8_s8(vpmin_s8(vreinterpret_s8_u8(al), vreinterpret_s8_u8(bl)));
            else if (size == 1u) rl = vreinterpret_u8_s16(vpmin_s16(vreinterpret_s16_u8(al), vreinterpret_s16_u8(bl)));
            else rl = vreinterpret_u8_s32(vpmin_s32(vreinterpret_s32_u8(al), vreinterpret_s32_u8(bl)));
            break;
        case 3u:
            if (size == 0u) rl = vpmax_u8(al, bl);
            else if (size == 1u) rl = vreinterpret_u8_u16(vpmax_u16(vreinterpret_u16_u8(al), vreinterpret_u16_u8(bl)));
            else rl = vreinterpret_u8_u32(vpmax_u32(vreinterpret_u32_u8(al), vreinterpret_u32_u8(bl)));
            break;
        default:
            if (size == 0u) rl = vpmin_u8(al, bl);
            else if (size == 1u) rl = vreinterpret_u8_u16(vpmin_u16(vreinterpret_u16_u8(al), vreinterpret_u16_u8(bl)));
            else rl = vreinterpret_u8_u32(vpmin_u32(vreinterpret_u32_u8(al), vreinterpret_u32_u8(bl)));
            break;
        }
        vst1_u8((uint8_t *)&s->v[op->rd].lo, rl);
        s->v[op->rd].hi = 0;
    }
#else
    (void)Q; (void)size; (void)kind;
#endif
    A64_NEXT();
}

// ---- 15. NEON TBL / TBX ----
static void a64_op_neon_tbl(A64State *s, const A64Op *op) {
    bool Q = (op->ra >> 4) != 0u;
    bool is_tbx = ((op->ra >> 3) & 1u) != 0u;
    uint32_t nregs = (op->ra & 3u) + 1u;
#if defined(__aarch64__)
    uint8x16_t idx = a64_ldq_u8(s, op->rm);
    uint8x16_t r;
    if (!is_tbx) {
        switch (nregs) {
        case 1u: r = vqtbl1q_u8(a64_ldq_u8(s, op->rn), idx); break;
        case 2u: { uint8x16x2_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u) }}; r = vqtbl2q_u8(t, idx); break; }
        case 3u: { uint8x16x3_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u), a64_ldq_u8(s, (op->rn + 2u) & 31u) }}; r = vqtbl3q_u8(t, idx); break; }
        default: { uint8x16x4_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u), a64_ldq_u8(s, (op->rn + 2u) & 31u), a64_ldq_u8(s, (op->rn + 3u) & 31u) }}; r = vqtbl4q_u8(t, idx); break; }
        }
    } else {
        uint8x16_t d = a64_ldq_u8(s, op->rd);
        switch (nregs) {
        case 1u: r = vqtbx1q_u8(d, a64_ldq_u8(s, op->rn), idx); break;
        case 2u: { uint8x16x2_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u) }}; r = vqtbx2q_u8(d, t, idx); break; }
        case 3u: { uint8x16x3_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u), a64_ldq_u8(s, (op->rn + 2u) & 31u) }}; r = vqtbx3q_u8(d, t, idx); break; }
        default: { uint8x16x4_t t = {{ a64_ldq_u8(s, op->rn), a64_ldq_u8(s, (op->rn + 1u) & 31u), a64_ldq_u8(s, (op->rn + 2u) & 31u), a64_ldq_u8(s, (op->rn + 3u) & 31u) }}; r = vqtbx4q_u8(d, t, idx); break; }
        }
    }
    a64_stq_u8(s, op->rd, r, Q);
#else
    uint32_t tbl_len = nregs * 16u;
    uint8_t tbl[64];
    for (uint32_t r = 0; r < nregs; r++) {
        memcpy(tbl + r * 16u, &s->v[(op->rn + r) & 31u], 16);
    }
    uint32_t bytes = Q ? 16u : 8u;
    const uint8_t *idx = (const uint8_t *)&s->v[op->rm];
    const uint8_t *dst_orig = (const uint8_t *)&s->v[op->rd];
    uint8_t out[16] = {0};
    for (uint32_t i = 0; i < bytes; i++) {
        uint8_t k = idx[i];
        if (k < tbl_len) out[i] = tbl[k];
        else if (is_tbx) out[i] = dst_orig[i];
        else out[i] = 0;
    }
    memcpy(&s->v[op->rd], out, 16);
#endif
    A64_NEXT();
}

// ---- 16. NEON Load/Store Multi-Structure (LD1/ST1 1..4 regs, LD2/ST2, LD3/ST3, LD4/ST4) ----
static inline bool a64_mem_read_n(A64State *s, uint64_t va, void *out, uint32_t n) {
    if (n == 8u)  return a64_load64(s, va, (uint64_t *)out);
    if (n == 16u) return a64_load128(s, va, (A64Vec *)out);
    if (n == 4u)  return a64_load32(s, va, (uint32_t *)out);
    if (n == 2u)  return a64_load16(s, va, (uint16_t *)out);
    if (n == 1u)  return a64_load8(s, va, (uint8_t *)out);
    return a64_read_slow(s, va, out, n);
}
static inline bool a64_mem_write_n(A64State *s, uint64_t va, const void *in, uint32_t n) {
    if (n == 8u)  { uint64_t v; memcpy(&v, in, 8); return a64_store64(s, va, v); }
    if (n == 16u) return a64_store128(s, va, (const A64Vec *)in);
    if (n == 4u)  { uint32_t v; memcpy(&v, in, 4); return a64_store32(s, va, v); }
    if (n == 2u)  { uint16_t v; memcpy(&v, in, 2); return a64_store16(s, va, v); }
    if (n == 1u)  { uint8_t v; memcpy(&v, in, 1); return a64_store8(s, va, v); }
    return a64_write_slow(s, va, in, n);
}

static void a64_op_neon_ldst_multi(A64State *s, const A64Op *op) {
    // ra: bit7=L(1=load), bit6=Q, bits[5:4]=size, bits[3:2]=selem-1(0..3), bits[1:0]=rpt-1(0..3)
    // aux: bit7=post_idx, bit6=is_reg_off, bits[5:0]=imm_off (when !is_reg_off)
    bool is_load = (op->ra >> 7) != 0u;
    bool Q = ((op->ra >> 6) & 1u) != 0u;
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t selem = ((op->ra >> 2) & 3u) + 1u;
    uint32_t rpt = (op->ra & 3u) + 1u;
    uint32_t reg_bytes = Q ? 16u : 8u;
    uint64_t va = s->x[op->rn];

    if (selem == 1u) {
        // Fast contiguous LD1 / ST1 (1..4 registers)
        if (is_load) {
            A64Vec tmp[4];
            for (uint32_t r = 0; r < rpt; r++) {
                tmp[r].lo = 0; tmp[r].hi = 0;
                if (__builtin_expect(!a64_mem_read_n(s, va + r * reg_bytes, &tmp[r], reg_bytes), 0)) { s->pc = op->imm2; return; }
            }
            for (uint32_t r = 0; r < rpt; r++) s->v[(op->rd + r) & 31u] = tmp[r];
        } else {
            for (uint32_t r = 0; r < rpt; r++) {
                if (__builtin_expect(!a64_mem_write_n(s, va + r * reg_bytes, &s->v[(op->rd + r) & 31u], reg_bytes), 0)) { s->pc = op->imm2; return; }
            }
        }
    } else {
        // Interleaved LD2/ST2, LD3/ST3, LD4/ST4
        uint32_t esize = 1u << size;
        uint32_t elems = reg_bytes >> size;
        uint32_t total = selem * reg_bytes;
        uint8_t buf[64];
        if (is_load) {
            const uint8_t *src_mem = buf;
            const A64TlbEntry *te = &s->tlb_r[(va >> 12) & A64_TLB_MASK];
            if (__builtin_expect(((va & 4095u) + total <= 4096u) && te->tag == (va & ~4095ULL), 1)) {
                src_mem = (const uint8_t *)(uintptr_t)(va + te->host);
            } else if (!a64_read_slow(s, va, buf, total)) {
                s->pc = op->imm2; return;
            }
            A64Vec regs[4];
            regs[0].lo = 0; regs[0].hi = 0; regs[1].lo = 0; regs[1].hi = 0;
            regs[2].lo = 0; regs[2].hi = 0; regs[3].lo = 0; regs[3].hi = 0;
            for (uint32_t e = 0; e < elems; e++) {
                for (uint32_t k = 0; k < selem; k++) {
                    a64_copy_elem(((uint8_t *)&regs[k]) + e * esize, src_mem + (e * selem + k) * esize, size);
                }
            }
            for (uint32_t k = 0; k < selem; k++) s->v[(op->rd + k) & 31u] = regs[k];
        } else {
            uint8_t *dst_mem = buf;
            const A64TlbEntry *te = &s->tlb_w[(va >> 12) & A64_TLB_MASK];
            bool fast = __builtin_expect(((va & 4095u) + total <= 4096u) && te->tag == (va & ~4095ULL), 1);
            if (fast) dst_mem = (uint8_t *)(uintptr_t)(va + te->host);
            for (uint32_t e = 0; e < elems; e++) {
                for (uint32_t k = 0; k < selem; k++) {
                    const uint8_t *src = (const uint8_t *)&s->v[(op->rd + k) & 31u];
                    a64_copy_elem(dst_mem + (e * selem + k) * esize, src + e * esize, size);
                }
            }
            if (!fast && !a64_write_slow(s, va, buf, total)) { s->pc = op->imm2; return; }
        }
    }
    if (op->aux & 0x100u) {
        uint64_t off = (op->aux & 0x80u) ? s->x[op->rm] : (uint64_t)(op->aux & 0x7Fu);
        s->x[op->rn] = va + off;
    }
    A64_NEXT();
}

// ---- 17. NEON Load/Store Single-Lane & Replicate (LD1/ST1..4 single, LD1R..LD4R) ----
static void a64_op_neon_ldst_single(A64State *s, const A64Op *op) {
    // ra: bit7=L(1=load), bit6=replicate, bits[5:4]=size, bits[3:2]=selem-1, bit1=Q(for replicate), bit0=post_idx
    // aux: bits[7:4]=idx, bit3=is_reg_off, bits[2:0]=unused (imm off is selem * esize!)
    bool is_load = (op->ra >> 7) != 0u;
    bool replicate = ((op->ra >> 6) & 1u) != 0u;
    uint32_t size = (op->ra >> 4) & 3u;
    uint32_t selem = ((op->ra >> 2) & 3u) + 1u;
    bool Q = ((op->ra >> 1) & 1u) != 0u;
    bool post_idx = (op->ra & 1u) != 0u;
    uint32_t idx = (op->aux >> 4) & 15u;
    uint32_t esize = 1u << size;
    uint64_t va = s->x[op->rn];

    if (replicate) {
        uint64_t vals[4];
        for (uint32_t k = 0; k < selem; k++) {
            vals[k] = 0;
            if (__builtin_expect(!a64_mem_read_n(s, va + k * esize, &vals[k], esize), 0)) { s->pc = op->imm2; return; }
        }
        for (uint32_t k = 0; k < selem; k++) {
            uint8_t dst = (uint8_t)((op->rd + k) & 31u);
            uint64_t v = vals[k];
#if defined(__aarch64__)
            uint8x16_t r;
            switch (size) {
            case 0u: r = vdupq_n_u8((uint8_t)v); break;
            case 1u: r = vreinterpretq_u8_u16(vdupq_n_u16((uint16_t)v)); break;
            case 2u: r = vreinterpretq_u8_u32(vdupq_n_u32((uint32_t)v)); break;
            default: r = vreinterpretq_u8_u64(vdupq_n_u64(v)); break;
            }
            a64_stq_u8(s, dst, r, Q);
#else
            uint64_t lo = v;
            if (size == 0u) lo = (uint8_t)v * UINT64_C(0x0101010101010101);
            else if (size == 1u) lo = (uint16_t)v * UINT64_C(0x0001000100010001);
            else if (size == 2u) lo = (uint32_t)v * UINT64_C(0x0000000100000001);
            s->v[dst].lo = lo;
            s->v[dst].hi = Q ? lo : 0u;
#endif
        }
    } else if (is_load) {
        uint64_t vals[4];
        for (uint32_t k = 0; k < selem; k++) {
            vals[k] = 0;
            if (__builtin_expect(!a64_mem_read_n(s, va + k * esize, &vals[k], esize), 0)) { s->pc = op->imm2; return; }
        }
        for (uint32_t k = 0; k < selem; k++) {
            a64_el_set(&s->v[(op->rd + k) & 31u], size, idx, vals[k]);
        }
    } else {
        for (uint32_t k = 0; k < selem; k++) {
            const uint8_t *vs = (const uint8_t *)&s->v[(op->rd + k) & 31u];
            if (__builtin_expect(!a64_mem_write_n(s, va + k * esize, vs + idx * esize, esize), 0)) { s->pc = op->imm2; return; }
        }
    }
    if (post_idx) {
        uint64_t off = (op->aux & 8u) ? s->x[op->rm] : (uint64_t)(selem * esize);
        s->x[op->rn] = va + off;
    }
    A64_NEXT();
}

// ---- 18. NEON Scalar Pairwise (FADDP/FMAXP/FMINP/ADDP) & Scalar FP 3-Same (FABD/FCMEQ/FCMGE/FCMGT) ----
static void a64_op_neon_scalar_pair(A64State *s, const A64Op *op) {
    bool is_d = (op->ra >> 4) != 0u;
    uint32_t kind = op->ra & 15u; // 0=FADDP, 1=FMAXP, 2=FMINP, 3=FMAXNMP, 4=FMINNMP, 5=ADDP.D
#if defined(__aarch64__)
    if (kind == 5u) {
        s->v[op->rd].lo = s->v[op->rn].lo + s->v[op->rn].hi;
        s->v[op->rd].hi = 0;
        A64_NEXT();
    }
    if (!is_d) {
        float a, b, r = 0.0f;
        memcpy(&a, &s->v[op->rn].lo, 4);
        memcpy(&b, ((const uint8_t *)&s->v[op->rn].lo) + 4, 4);
        switch (kind) {
        case 0u: r = a + b; break;
        case 1u: __asm__("fmax %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
        case 2u: __asm__("fmin %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
        case 3u: __asm__("fmaxnm %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
        default: __asm__("fminnm %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); break;
        }
        uint32_t u; memcpy(&u, &r, 4);
        s->v[op->rd].lo = u; s->v[op->rd].hi = 0;
    } else {
        double a, b, r = 0.0;
        memcpy(&a, &s->v[op->rn].lo, 8);
        memcpy(&b, &s->v[op->rn].hi, 8);
        switch (kind) {
        case 0u: r = a + b; break;
        case 1u: __asm__("fmax %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
        case 2u: __asm__("fmin %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
        case 3u: __asm__("fmaxnm %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
        default: __asm__("fminnm %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); break;
        }
        memcpy(&s->v[op->rd].lo, &r, 8); s->v[op->rd].hi = 0;
    }
#else
    (void)is_d; (void)kind;
#endif
    A64_NEXT();
}

static void a64_op_neon_scalar_fp3(A64State *s, const A64Op *op) {
    bool is_d = (op->ra >> 4) != 0u;
    uint32_t kind = op->ra & 15u; // 0=FABD, 1=FCMEQ, 2=FCMGE, 3=FCMGT, 4=FACGE, 5=FACGT, 6=FMULX, 7=FRECPS, 8=FRSQRTS
#if defined(__aarch64__)
    if (!is_d) {
        float a, b, r = 0.0f;
        memcpy(&a, &s->v[op->rn].lo, 4);
        memcpy(&b, &s->v[op->rm].lo, 4);
        uint32_t u = 0;
        switch (kind) {
        case 0u: __asm__("fabd %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 4); break;
        case 1u: u = (a == b) ? 0xFFFFFFFFu : 0u; break;
        case 2u: u = (a >= b) ? 0xFFFFFFFFu : 0u; break;
        case 3u: u = (a > b)  ? 0xFFFFFFFFu : 0u; break;
        case 4u: u = (fabsf(a) >= fabsf(b)) ? 0xFFFFFFFFu : 0u; break;
        case 5u: u = (fabsf(a) > fabsf(b))  ? 0xFFFFFFFFu : 0u; break;
        case 6u: __asm__("fmulx %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 4); break;
        case 7u: __asm__("frecps %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 4); break;
        default: __asm__("frsqrts %s0, %s1, %s2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 4); break;
        }
        s->v[op->rd].lo = u; s->v[op->rd].hi = 0;
    } else {
        double a, b, r = 0.0;
        memcpy(&a, &s->v[op->rn].lo, 8);
        memcpy(&b, &s->v[op->rm].lo, 8);
        uint64_t u = 0;
        switch (kind) {
        case 0u: __asm__("fabd %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 8); break;
        case 1u: u = (a == b) ? UINT64_MAX : 0u; break;
        case 2u: u = (a >= b) ? UINT64_MAX : 0u; break;
        case 3u: u = (a > b)  ? UINT64_MAX : 0u; break;
        case 4u: u = (fabs(a) >= fabs(b)) ? UINT64_MAX : 0u; break;
        case 5u: u = (fabs(a) > fabs(b))  ? UINT64_MAX : 0u; break;
        case 6u: __asm__("fmulx %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 8); break;
        case 7u: __asm__("frecps %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 8); break;
        default: __asm__("frsqrts %d0, %d1, %d2" : "=w"(r) : "w"(a), "w"(b)); memcpy(&u, &r, 8); break;
        }
        s->v[op->rd].lo = u; s->v[op->rd].hi = 0;
    }
#else
    (void)is_d; (void)kind;
#endif
    A64_NEXT();
}

// ---- NEON Load/Store Structure Decoder (called from Section 3 of a64_decode.c) ----
bool a64_decode_neon_ldst(uint64_t pc, uint32_t insn, A64Op *op) {
    uint32_t rt = insn & 31u;
    uint32_t rn = (insn >> 5) & 31u;
    uint32_t Q = (insn >> 30) & 1u;
    uint32_t L = (insn >> 22) & 1u;

    // 1. Multi-structure: no-post (0x0C000000) or post-index (0x0C800000)
    if ((insn & 0xBFBF0000u) == 0x0C000000u || (insn & 0xBFA00000u) == 0x0C800000u) {
        bool post_idx = ((insn >> 23) & 1u) != 0u;
        uint32_t rm = (insn >> 16) & 31u;
        uint32_t opc = (insn >> 12) & 0xFu;
        uint32_t size = (insn >> 10) & 3u;
        uint32_t rpt = 0, selem = 0;
        switch (opc) {
        case 0x7u: rpt = 1u; selem = 1u; break; // LD1/ST1 (1 reg)
        case 0xAu: rpt = 2u; selem = 1u; break; // LD1/ST1 (2 regs)
        case 0x6u: rpt = 3u; selem = 1u; break; // LD1/ST1 (3 regs)
        case 0x2u: rpt = 4u; selem = 1u; break; // LD1/ST1 (4 regs)
        case 0x8u: rpt = 1u; selem = 2u; break; // LD2/ST2
        case 0x4u: rpt = 1u; selem = 3u; break; // LD3/ST3
        case 0x0u: rpt = 1u; selem = 4u; break; // LD4/ST4
        default: return false;
        }
        if (selem > 1u && size == 3u && !Q) return false;
        uint32_t total_bytes = rpt * selem * (Q ? 16u : 8u);
        op->handler = a64_op_neon_ldst_multi;
        op->rd = (uint8_t)rt;
        op->rn = a64_rn_sp(rn);
        op->rm = post_idx && rm != 31u ? a64_rn_zr(rm) : 0u;
        op->ra = (uint8_t)((L << 7) | (Q << 6) | (size << 4) | ((selem - 1u) << 2) | (rpt - 1u));
        op->aux = post_idx ? (0x100u | (rm != 31u ? 0x80u : total_bytes)) : 0u;
        op->imm2 = pc;
        return true;
    }

    // 2. Single-structure: no-post (0x0D000000) or post-index (0x0D800000)
    if ((insn & 0xBF9F0000u) == 0x0D000000u || (insn & 0xBF800000u) == 0x0D800000u) {
        bool post_idx = ((insn >> 23) & 1u) != 0u;
        uint32_t R = (insn >> 21) & 1u;
        uint32_t rm = (insn >> 16) & 31u;
        uint32_t opc = (insn >> 13) & 7u;
        uint32_t S = (insn >> 12) & 1u;
        uint32_t size = (insn >> 10) & 3u;
        uint32_t selem = (((opc & 1u) << 1) | R) + 1u;
        uint32_t scale = opc >> 1;
        bool replicate = false;
        uint32_t esize_log2 = 0;
        uint32_t idx = 0;
        if (scale == 0u) { // B
            esize_log2 = 0u; idx = (Q << 3) | (S << 2) | size;
        } else if (scale == 1u) { // H
            if (size & 1u) return false;
            esize_log2 = 1u; idx = (Q << 2) | (S << 1) | (size >> 1);
        } else if (scale == 2u) { // S or D
            if (size == 0u) { esize_log2 = 2u; idx = (Q << 1) | S; }
            else if (size == 1u && S == 0u) { esize_log2 = 3u; idx = Q; }
            else return false;
        } else { // scale == 3: Replicate (LD1R..LD4R)
            if (!L || S != 0u) return false;
            replicate = true;
            esize_log2 = size;
            idx = 0u;
        }
        op->handler = a64_op_neon_ldst_single;
        op->rd = (uint8_t)rt;
        op->rn = a64_rn_sp(rn);
        op->rm = (post_idx && rm != 31u) ? a64_rn_zr(rm) : 0u;
        op->ra = (uint8_t)((L << 7) | ((replicate ? 1u : 0u) << 6) | (esize_log2 << 4) | ((selem - 1u) << 2) | (Q << 1) | (post_idx ? 1u : 0u));
        op->aux = (idx << 4) | ((post_idx && rm != 31u) ? 8u : 0u);
        op->imm2 = pc;
        return true;
    }
    return false;
}

// ---- 20. Saturating, rounding, narrowing, widening and across-lanes integer ops; fixed-point conversions ----
// Written element by element in plain C on wide integers, following each instruction's pseudocode, so that
// saturation and FPSR.QC are exact. These were the instructions that still went to Unicorn in Zorro: The Chronicles
// (Wwise audio) and Tomodachi Life (job threads) on the iPhone.
#define A64_FPSR_QC 0x08000000u
typedef __int128 a64_wide;

static inline a64_wide a64_el_wide(const A64Vec *v, uint32_t size, uint32_t i, bool is_unsigned) {
    return is_unsigned ? (a64_wide)a64_el_u(v, size, i) : (a64_wide)a64_el_s(v, size, i);
}
// SatQ: clamps to an element of esize bits, signed or unsigned.
static inline uint64_t a64_sat(a64_wide v, uint32_t esize, bool res_unsigned, bool *sat) {
    a64_wide max, min;
    if (res_unsigned) { max = ((a64_wide)1 << esize) - 1; min = 0; }
    else { max = ((a64_wide)1 << (esize - 1u)) - 1; min = -max - 1; }
    if (v > max) { *sat = true; return (uint64_t)max; }
    if (v < min) { *sat = true; return (uint64_t)min; }
    return (uint64_t)v;
}
// (v + rounding constant) << shift on unbounded integers, where a negative shift goes right (-128..127, the signed
// low byte of a register operand, or an immediate), then saturated or left for the caller to truncate.
// |v| < 2^64.
static inline uint64_t a64_shift_elem(a64_wide v, int shift, bool rounding, bool saturating, bool res_unsigned,
                                      uint32_t esize, bool *sat) {
    a64_wide r;
    if (shift >= 0) {
        if (v == 0) r = 0;
        else if (shift >= 64) { // beyond any element
            if (!saturating) return 0u;
            *sat = true;
            if (res_unsigned) return v < 0 ? 0u : (uint64_t)(((a64_wide)1 << esize) - 1);
            a64_wide max = ((a64_wide)1 << (esize - 1u)) - 1;
            return (uint64_t)(v < 0 ? -max - 1 : max);
        } else r = v * ((a64_wide)1 << shift);
    } else {
        int n = -shift; // 1..128
        if (rounding) r = n > 64 ? 0 : (v + ((a64_wide)1 << (n - 1))) >> n;
        else r = n >= 127 ? (v < 0 ? -1 : 0) : v >> n;
    }
    return saturating ? a64_sat(r, esize, res_unsigned, sat) : (uint64_t)r;
}

// Three registers, same element size, vector or scalar: SSHL/USHL, SRSHL/URSHL, SQSHL/UQSHL, SQRSHL/UQRSHL,
// SQADD/UQADD, SQSUB/UQSUB.
// ra = size | Q << 2 | scalar << 3; aux = kind | U << 4 (kind: bit 0 rounding, bit 1 saturating; 4 add, 5 subtract)
static void a64_op_neon_sat3(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, esize = 8u << size;
    uint32_t n = (op->ra & 8u) ? 1u : ((op->ra & 4u) ? 16u : 8u) >> size;
    uint32_t kind = op->aux & 15u;
    bool U = ((op->aux >> 4) & 1u) != 0u, sat = false;
    A64Vec a = s->v[op->rn], b = s->v[op->rm], r = {0, 0};
    for (uint32_t i = 0; i < n; i++) {
        a64_wide x = a64_el_wide(&a, size, i, U);
        uint64_t e;
        if (kind >= 4u) {
            a64_wide y = a64_el_wide(&b, size, i, U);
            e = a64_sat(kind == 4u ? x + y : x - y, esize, U, &sat);
        } else {
            e = a64_shift_elem(x, (int8_t)a64_el_u(&b, size, i), (kind & 1u) != 0u, (kind & 2u) != 0u, U, esize, &sat);
        }
        a64_el_set(&r, size, i, e);
    }
    s->v[op->rd] = r;
    if (sat) s->fpsr |= A64_FPSR_QC;
    A64_NEXT();
}

// Scalar D three-same: ADD, SUB, CMGT, CMHI, CMGE, CMHS, CMTST, CMEQ. ra = kind.
static void a64_op_neon_scalar_int3(A64State *s, const A64Op *op) {
    uint64_t a = s->v[op->rn].lo, b = s->v[op->rm].lo, r;
    switch (op->ra) {
    case 0u: r = a + b; break;
    case 1u: r = a - b; break;
    case 2u: r = (int64_t)a > (int64_t)b ? UINT64_MAX : 0u; break;
    case 3u: r = a > b ? UINT64_MAX : 0u; break;
    case 4u: r = (int64_t)a >= (int64_t)b ? UINT64_MAX : 0u; break;
    case 5u: r = a >= b ? UINT64_MAX : 0u; break;
    case 6u: r = (a & b) != 0u ? UINT64_MAX : 0u; break;
    default: r = a == b ? UINT64_MAX : 0u; break;
    }
    s->v[op->rd].lo = r;
    s->v[op->rd].hi = 0;
    A64_NEXT();
}

// Shift by immediate, vector or scalar: SSHR/USHR/SSRA/USRA/SHL (scalar forms), SRSHR/URSHR, SRSRA/URSRA,
// SQSHL/UQSHL/SQSHLU, and the narrowing RSHRN, SQSHRN/UQSHRN, SQRSHRN/UQRSHRN, SQSHRUN, SQRSHRUN.
// ra = size of the result element | Q << 2 | scalar << 3; aux = shift (left positive); imm = flags.
enum { A64_SH_SRC_U = 1u, A64_SH_RES_U = 2u, A64_SH_ROUND = 4u, A64_SH_SAT = 8u, A64_SH_ACC = 16u, A64_SH_NARROW = 32u };
static void a64_op_neon_shift_imm2(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, esize = 8u << size, fl = (uint32_t)op->imm;
    bool scalar = (op->ra & 8u) != 0u, Q = (op->ra & 4u) != 0u, sat = false;
    int shift = (int32_t)op->aux;
    A64Vec a = s->v[op->rn], d = s->v[op->rd], r = {0, 0};
    if (fl & A64_SH_NARROW) {
        uint32_t n = scalar ? 1u : 8u >> size;
        for (uint32_t i = 0; i < n; i++) {
            a64_wide x = a64_el_wide(&a, size + 1u, i, (fl & A64_SH_SRC_U) != 0u);
            a64_el_set(&r, size, i, a64_shift_elem(x, shift, (fl & A64_SH_ROUND) != 0u, (fl & A64_SH_SAT) != 0u,
                                                   (fl & A64_SH_RES_U) != 0u, esize, &sat));
        }
        if (!scalar && Q) { r.hi = r.lo; r.lo = d.lo; } // the "2" forms fill the upper half and keep the lower
    } else {
        uint32_t n = scalar ? 1u : (Q ? 16u : 8u) >> size;
        for (uint32_t i = 0; i < n; i++) {
            a64_wide x = a64_el_wide(&a, size, i, (fl & A64_SH_SRC_U) != 0u);
            uint64_t e = a64_shift_elem(x, shift, (fl & A64_SH_ROUND) != 0u, (fl & A64_SH_SAT) != 0u,
                                        (fl & A64_SH_RES_U) != 0u, esize, &sat);
            if (fl & A64_SH_ACC) e += a64_el_u(&d, size, i);
            a64_el_set(&r, size, i, e);
        }
    }
    s->v[op->rd] = r;
    if (sat) s->fpsr |= A64_FPSR_QC;
    A64_NEXT();
}

// Fixed-point conversions with fbits fraction bits, vector or scalar, S or D elements:
// FCVTZS/FCVTZU (float -> integer, toward zero, saturating, NaN -> 0) and SCVTF/UCVTF (integer -> float).
// ra = size (2 or 3) | Q << 2 | scalar << 3; rm = kind (0 FCVTZS, 1 FCVTZU, 2 SCVTF, 3 UCVTF);
// imm = the bits of the double 2^fbits (to integer) or 2^-fbits (to float). Scaling by a power of two is exact, so
// each result is rounded once.
static void a64_op_neon_fixed_cvt(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, kind = op->rm;
    uint32_t n = (op->ra & 8u) ? 1u : ((op->ra & 4u) ? 16u : 8u) >> size;
    double scale;
    memcpy(&scale, &op->imm, 8);
    A64Vec a = s->v[op->rn], r = {0, 0};
    for (uint32_t i = 0; i < n; i++) {
        uint64_t in = a64_el_u(&a, size, i), out;
        if (size == 2u) {
            uint32_t bits = (uint32_t)in;
            if (kind <= 1u) {
                float f;
                memcpy(&f, &bits, 4);
                double v = (double)f * scale;
                if (v != v) out = 0u;
                else if (kind == 1u) out = v >= 4294967296.0 ? UINT32_MAX : v <= 0.0 ? 0u : (uint32_t)v;
                else out = v >= 2147483648.0 ? (uint32_t)INT32_MAX : v <= -2147483648.0 ? (uint32_t)INT32_MIN : (uint32_t)(int32_t)v;
            } else {
                float f = (float)((kind == 2u ? (double)(int32_t)bits : (double)bits) * scale);
                memcpy(&bits, &f, 4);
                out = bits;
            }
        } else {
            if (kind <= 1u) {
                double f;
                memcpy(&f, &in, 8);
                double v = f * scale;
                if (v != v) out = 0u;
                else if (kind == 1u) out = v >= 18446744073709551616.0 ? UINT64_MAX : v <= 0.0 ? 0u : (uint64_t)v;
                else out = v >= 9223372036854775808.0 ? (uint64_t)INT64_MAX : v <= -9223372036854775808.0 ? (uint64_t)INT64_MIN : (uint64_t)(int64_t)v;
            } else {
                double f = (kind == 2u ? (double)(int64_t)in : (double)in) * scale;
                memcpy(&out, &f, 8);
            }
        }
        a64_el_set(&r, size, i, out);
    }
    s->v[op->rd] = r;
    A64_NEXT();
}

// Two registers, integer, vector or scalar: SADDLP/UADDLP, SADALP/UADALP, CLS, CLZ, RBIT, SQABS, SQNEG,
// SQXTN/UQXTN/SQXTUN, SHLL, and the scalar D forms of CMGT/CMGE/CMEQ/CMLE/CMLT #0, ABS, NEG.
// ra = size | Q << 2 | scalar << 3; aux = kind | U << 8 | result unsigned << 9 (narrowing).
enum { A64_M2_ADDLP, A64_M2_ADALP, A64_M2_CLS, A64_M2_CLZ, A64_M2_RBIT, A64_M2_SQABS, A64_M2_SQNEG, A64_M2_NARROW,
       A64_M2_SHLL, A64_M2_CMGT0, A64_M2_CMGE0, A64_M2_CMEQ0, A64_M2_CMLE0, A64_M2_CMLT0, A64_M2_ABS, A64_M2_NEG };
static void a64_op_neon_2misc_int(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, esize = 8u << size, kind = op->aux & 0xFFu;
    bool scalar = (op->ra & 8u) != 0u, Q = (op->ra & 4u) != 0u, U = ((op->aux >> 8) & 1u) != 0u, sat = false;
    uint32_t n = scalar ? 1u : (Q ? 16u : 8u) >> size;
    A64Vec a = s->v[op->rn], d = s->v[op->rd], r = {0, 0};
    switch (kind) {
    case A64_M2_ADDLP:
    case A64_M2_ADALP:
        for (uint32_t i = 0; i < n / 2u; i++) {
            uint64_t e = (uint64_t)(a64_el_wide(&a, size, 2u * i, U) + a64_el_wide(&a, size, 2u * i + 1u, U));
            if (kind == A64_M2_ADALP) e += a64_el_u(&d, size + 1u, i);
            a64_el_set(&r, size + 1u, i, e);
        }
        break;
    case A64_M2_NARROW: {
        uint32_t half = scalar ? 1u : 8u >> size;
        for (uint32_t i = 0; i < half; i++)
            a64_el_set(&r, size, i, a64_sat(a64_el_wide(&a, size + 1u, i, U), esize, ((op->aux >> 9) & 1u) != 0u, &sat));
        if (!scalar && Q) { r.hi = r.lo; r.lo = d.lo; }
        break; }
    case A64_M2_SHLL: {
        uint32_t half = 8u >> size;
        for (uint32_t i = 0; i < half; i++) a64_el_set(&r, size + 1u, i, a64_el_u(&a, size, i + (Q ? half : 0u)) << esize);
        break; }
    default:
        for (uint32_t i = 0; i < n; i++) {
            int64_t x = a64_el_s(&a, size, i);
            uint64_t u = a64_el_u(&a, size, i), e;
            switch (kind) {
            case A64_M2_CLS: {
                uint64_t y = (x < 0 ? ~u : u) & (UINT64_MAX >> (64u - esize));
                e = (y ? (uint32_t)__builtin_clzll(y) - (64u - esize) : esize) - 1u;
                break; }
            case A64_M2_CLZ: e = u ? (uint32_t)__builtin_clzll(u) - (64u - esize) : esize; break;
            case A64_M2_RBIT:
                e = ((u & 0x55u) << 1) | ((u >> 1) & 0x55u);
                e = ((e & 0x33u) << 2) | ((e >> 2) & 0x33u);
                e = ((e & 0x0Fu) << 4) | ((e >> 4) & 0x0Fu);
                break;
            case A64_M2_SQABS: e = a64_sat(x < 0 ? -(a64_wide)x : (a64_wide)x, esize, false, &sat); break;
            case A64_M2_SQNEG: e = a64_sat(-(a64_wide)x, esize, false, &sat); break;
            case A64_M2_CMGT0: e = x > 0 ? UINT64_MAX : 0u; break;
            case A64_M2_CMGE0: e = x >= 0 ? UINT64_MAX : 0u; break;
            case A64_M2_CMEQ0: e = x == 0 ? UINT64_MAX : 0u; break;
            case A64_M2_CMLE0: e = x <= 0 ? UINT64_MAX : 0u; break;
            case A64_M2_CMLT0: e = x < 0 ? UINT64_MAX : 0u; break;
            case A64_M2_ABS: e = x < 0 ? 0u - u : u; break;
            default: e = 0u - u; break; // NEG
            }
            a64_el_set(&r, size, i, e);
        }
        break;
    }
    s->v[op->rd] = r;
    if (sat) s->fpsr |= A64_FPSR_QC;
    A64_NEXT();
}

// Across all lanes to one scalar: SADDLV/UADDLV, SMAXV/UMAXV, SMINV/UMINV, ADDV, FMAXV/FMINV/FMAXNMV/FMINNMV (4S).
// ra = size | Q << 2; aux = kind | U << 4.
enum { A64_RD_ADDLV, A64_RD_MAXV, A64_RD_MINV, A64_RD_ADDV, A64_RD_FMAXV, A64_RD_FMINV, A64_RD_FMAXNMV, A64_RD_FMINNMV };
static void a64_op_neon_reduce(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, kind = op->aux & 15u;
    uint32_t n = ((op->ra & 4u) ? 16u : 8u) >> size;
    bool U = ((op->aux >> 4) & 1u) != 0u;
    A64Vec a = s->v[op->rn], r = {0, 0};
    if (kind >= A64_RD_FMAXV) {
#if defined(__aarch64__)
        float32x4_t v = vld1q_f32((const float *)&a);
        float f = kind == A64_RD_FMAXV ? vmaxvq_f32(v) : kind == A64_RD_FMINV ? vminvq_f32(v)
                : kind == A64_RD_FMAXNMV ? vmaxnmvq_f32(v) : vminnmvq_f32(v);
        uint32_t bits;
        memcpy(&bits, &f, 4);
        r.lo = bits;
#endif
    } else {
        a64_wide acc = a64_el_wide(&a, size, 0u, U);
        for (uint32_t i = 1; i < n; i++) {
            a64_wide x = a64_el_wide(&a, size, i, U);
            if (kind == A64_RD_MAXV) acc = x > acc ? x : acc;
            else if (kind == A64_RD_MINV) acc = x < acc ? x : acc;
            else acc += x;
        }
        a64_el_set(&r, kind == A64_RD_ADDLV ? size + 1u : size, 0u, (uint64_t)acc);
    }
    s->v[op->rd] = r;
    A64_NEXT();
}

// Long, wide and narrowing-high ops on three registers, and the long multiplies by one element:
// SADDL/UADDL, SADDW/UADDW, SSUBL/USUBL, SSUBW/USUBW, ADDHN/RADDHN, SABAL/UABAL, SUBHN/RSUBHN, SABDL/UABDL,
// SMLAL/UMLAL, SMLSL/UMLSL, SMULL/UMULL (and their "2" forms: Q picks the upper half of the narrow operands).
// ra = size of the narrow elements | Q << 2 | by element << 3; aux = opcode | U << 4 | element index << 8.
static void a64_op_neon_widen3(A64State *s, const A64Op *op) {
    uint32_t size = op->ra & 3u, esize = 8u << size, wide = size + 1u, kind = op->aux & 15u;
    bool Q = (op->ra & 4u) != 0u, U = ((op->aux >> 4) & 1u) != 0u;
    uint32_t n = 8u >> size, h = Q ? n : 0u;
    A64Vec a = s->v[op->rn], b = s->v[op->rm], d = s->v[op->rd], r = {0, 0};
    uint64_t fixed = 0u;
    if (op->ra & 8u) fixed = U ? a64_el_u(&b, size, op->aux >> 8) : (uint64_t)a64_el_s(&b, size, op->aux >> 8);
    for (uint32_t i = 0; i < n; i++) {
        // Narrow operands, extended to 64 bits; products and sums wrap at the wide element.
        uint64_t an = U ? a64_el_u(&a, size, h + i) : (uint64_t)a64_el_s(&a, size, h + i);
        uint64_t bn = (op->ra & 8u) ? fixed : U ? a64_el_u(&b, size, h + i) : (uint64_t)a64_el_s(&b, size, h + i);
        uint64_t aw = a64_el_u(&a, wide, i), bw = a64_el_u(&b, wide, i), dw = a64_el_u(&d, wide, i), e;
        switch (kind) {
        case 0u: e = an + bn; break;                 // ADDL
        case 1u: e = aw + bn; break;                 // ADDW
        case 2u: e = an - bn; break;                 // SUBL
        case 3u: e = aw - bn; break;                 // SUBW
        case 4u: e = (aw + bw + (U ? (uint64_t)1 << (esize - 1u) : 0u)) >> esize; break; // ADDHN / RADDHN
        case 6u: e = (aw - bw + (U ? (uint64_t)1 << (esize - 1u) : 0u)) >> esize; break; // SUBHN / RSUBHN
        case 5u:                                     // ABAL
        case 7u: {                                   // ABDL
            bool less = U ? an < bn : (int64_t)an < (int64_t)bn;
            e = less ? bn - an : an - bn;
            if (kind == 5u) e += dw;
            break; }
        case 8u: e = dw + an * bn; break;            // MLAL
        case 10u: e = dw - an * bn; break;           // MLSL
        default: e = an * bn; break;                 // MULL
        }
        // ADDHN and SUBHN keep the wide element's high half (the store drops what a sum carried above it).
        a64_el_set(&r, (kind == 4u || kind == 6u) ? size : wide, i, e);
    }
    if ((kind == 4u || kind == 6u) && Q) { r.hi = r.lo; r.lo = d.lo; }
    s->v[op->rd] = r;
    A64_NEXT();
}

// ---- Helper: expand NEON Modified Immediate (ARM ARM AdvSIMDExpandImm) ----
static bool a64_neon_expand_imm(uint32_t op_bit, uint32_t cmode, uint32_t abcdefgh, uint64_t *imm_out, uint32_t *kind_out) {
    uint64_t imm8 = abcdefgh & 0xFFu;
    uint32_t top3 = cmode >> 1;
    uint32_t bit0 = cmode & 1u;
    *kind_out = 0u; // MOVI default
    if (top3 <= 3u) { // 32-bit shifted immediate
        uint32_t shift = top3 * 8u;
        uint32_t v32 = (uint32_t)imm8 << shift;
        if (op_bit) v32 = ~v32; // MVNI / BIC
        if (bit0) *kind_out = op_bit ? 2u : 1u; // ORR (op=0) or BIC (op=1)
        if (bit0 && op_bit) v32 = (uint32_t)imm8 << shift; // BIC uses uninverted mask
        *imm_out = ((uint64_t)v32 << 32) | v32;
        return true;
    }
    if (top3 == 4u || top3 == 5u) { // 16-bit shifted immediate
        uint32_t shift = (top3 == 5u) ? 8u : 0u;
        uint16_t v16 = (uint16_t)(imm8 << shift);
        if (op_bit && !bit0) v16 = (uint16_t)~v16; // MVNI
        if (bit0) *kind_out = op_bit ? 2u : 1u;
        uint64_t v = v16;
        *imm_out = v | (v << 16) | (v << 32) | (v << 48);
        return true;
    }
    if (top3 == 6u) { // 32-bit shifting ones (MSL)
        uint32_t v32 = bit0 ? (((uint32_t)imm8 << 16) | 0xFFFFu) : (((uint32_t)imm8 << 8) | 0xFFu);
        if (op_bit) v32 = ~v32;
        *imm_out = ((uint64_t)v32 << 32) | v32;
        return true;
    }
    // top3 == 7 (cmode = 14 or 15)
    if (cmode == 14u) {
        if (op_bit == 0u) { // MOVI 8-bit replicated
            *imm_out = imm8 * UINT64_C(0x0101010101010101);
            return true;
        } else { // MOVI 64-bit bitmask (each bit of imm8 expands to 0xFF or 0x00)
            uint64_t v = 0;
            for (int i = 0; i < 8; i++) if ((imm8 >> i) & 1u) v |= (UINT64_C(0xFF) << (i * 8));
            *imm_out = v;
            return true;
        }
    }
    // cmode == 15: FMOV vector immediate
    if (op_bit == 0u) { // FMOV .2S / .4S
        uint32_t sign = ((uint32_t)imm8 >> 7) << 31;
        uint32_t exp = (((uint32_t)imm8 & 0x40u) ? 0x7Cu : 0x80u) | (((uint32_t)imm8 >> 4) & 3u);
        uint32_t frac = ((uint32_t)imm8 & 0xFu) << 19;
        uint32_t f32 = sign | (exp << 23) | frac;
        *imm_out = ((uint64_t)f32 << 32) | f32;
        return true;
    } else { // FMOV .2D (Q must be 1, checked by caller)
        uint64_t sign = ((imm8 >> 7) & 1u) << 63;
        uint64_t exp = ((imm8 & 0x40u) ? UINT64_C(0x3FC) : UINT64_C(0x400)) | ((imm8 >> 4) & 3u);
        uint64_t frac = (imm8 & 0xFu) << 48;
        *imm_out = sign | (exp << 52) | frac;
        return true;
    }
}

// Shift by immediate, the forms a64_op_neon_shift_imm doesn't cover (vector), and the scalar group.
static bool a64_decode_neon_shift_imm2(uint32_t insn, A64Op *op, bool scalar) {
    uint32_t Q = (insn >> 30) & 1u, U = (insn >> 29) & 1u;
    uint32_t immh = (insn >> 19) & 0xFu, imm7 = (insn >> 16) & 0x7Fu, opc = (insn >> 11) & 0x1Fu;
    if (immh == 0u) return false;
    uint32_t size = 31u - (uint32_t)__builtin_clz(immh), esize = 8u << size;
    int left = (int)(imm7 - esize), right = -(int)(2u * esize - imm7);
    uint32_t flags = 0u;
    int shift = 0;
    bool d_only = false; // scalar form exists for D only
    op->rd = (uint8_t)(insn & 31u);
    op->rn = (uint8_t)((insn >> 5) & 31u);
    if (opc == 0x1Cu || opc == 0x1Fu) { // SCVTF / UCVTF, FCVTZS / FCVTZU, fixed-point
        if (size < 2u || (size == 3u && !scalar && !Q)) return false;
        uint32_t fbits = 2u * esize - imm7;
        double scale = ldexp(1.0, opc == 0x1Fu ? (int)fbits : -(int)fbits);
        op->handler = a64_op_neon_fixed_cvt;
        op->rm = (uint8_t)((opc == 0x1Fu ? 0u : 2u) | U);
        op->ra = (uint8_t)(size | (scalar ? 8u : (Q << 2)));
        memcpy(&op->imm, &scale, 8);
        return true;
    }
    switch (opc) {
    case 0x00u: if (!scalar) return false; shift = right; flags = U ? 3u : 0u; d_only = true; break;                 // SSHR / USHR
    case 0x02u: if (!scalar) return false; shift = right; flags = (U ? 3u : 0u) | A64_SH_ACC; d_only = true; break;  // SSRA / USRA
    case 0x04u: shift = right; flags = (U ? 3u : 0u) | A64_SH_ROUND; d_only = true; break;                           // SRSHR / URSHR
    case 0x06u: shift = right; flags = (U ? 3u : 0u) | A64_SH_ROUND | A64_SH_ACC; d_only = true; break;              // SRSRA / URSRA
    case 0x0Au: if (!scalar || U) return false; shift = left; flags = 3u; d_only = true; break;                      // SHL
    case 0x0Cu: if (!U) return false; shift = left; flags = A64_SH_RES_U | A64_SH_SAT; break;                        // SQSHLU
    case 0x0Eu: shift = left; flags = (U ? 3u : 0u) | A64_SH_SAT; break;                                             // SQSHL / UQSHL
    case 0x10u: if (!U) return false; shift = right; flags = A64_SH_RES_U | A64_SH_SAT | A64_SH_NARROW; break;       // SQSHRUN
    case 0x11u:                                                                                                      // RSHRN / SQRSHRUN
        if (!U && scalar) return false;
        shift = right;
        flags = (U ? (A64_SH_RES_U | A64_SH_SAT) : 3u) | A64_SH_ROUND | A64_SH_NARROW;
        break;
    case 0x12u: shift = right; flags = (U ? 3u : 0u) | A64_SH_SAT | A64_SH_NARROW; break;                            // SQSHRN / UQSHRN
    case 0x13u: shift = right; flags = (U ? 3u : 0u) | A64_SH_SAT | A64_SH_ROUND | A64_SH_NARROW; break;             // SQRSHRN / UQRSHRN
    default: return false;
    }
    if (flags & A64_SH_NARROW) {
        if (size == 3u) return false;
    } else if (size == 3u && !scalar && !Q) {
        return false;
    }
    if (scalar && d_only && size != 3u) return false;
    op->handler = a64_op_neon_shift_imm2;
    op->ra = (uint8_t)(size | (scalar ? 8u : (Q << 2)));
    op->aux = (uint32_t)shift;
    op->imm = flags;
    return true;
}

// ---- Master NEON / Fixed-Point FP Decoder ----
// Returns true if decoded natively, false to fall back to Unicorn.
bool a64_decode_neon(uint32_t insn, A64Op *op) {
    uint32_t rd = insn & 31u;
    uint32_t rn = (insn >> 5) & 31u;
    uint32_t rm = (insn >> 16) & 31u;

    // A0. Scalar FCCMP / FCCMPE: (insn & 0xFF200C00) == 0x1E200400 (M=0, S=0, bit21=1, bits[11:10]=01)
    if ((insn & 0xFF200C00u) == 0x1E200400u) {
        uint32_t ftype = (insn >> 22) & 3u;
        if (ftype <= 1u) {
            op->handler = a64_op_fp_ccmp;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((ftype << 4) | (insn & 15u));
            op->aux = (insn >> 12) & 15u; // cond
            return true;
        }
        return false;
    }

    // A. Scalar Fixed-Point FP <-> GPR (bits[28:24]=11110, bit29=0, bit21=0, ftype<=1)
    if ((insn & 0x7F200000u) == 0x1E000000u) {
        uint32_t sf = (insn >> 31) & 1u;
        uint32_t ftype = (insn >> 22) & 3u;
        uint32_t rmode = (insn >> 19) & 3u;
        uint32_t opcode = (insn >> 16) & 7u;
        uint32_t scale = (insn >> 10) & 0x3Fu;
        uint32_t fbits = 64u - scale;
        if (ftype <= 1u && (sf || fbits <= 32u)) {
            if ((rmode == 0u && (opcode == 2u || opcode == 3u)) || // SCVTF / UCVTF fixed
                (rmode == 3u && (opcode == 0u || opcode == 1u))) { // FCVTZS / FCVTZU fixed
                op->handler = a64_op_fp_fixed_gpr;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->ra = (uint8_t)((sf << 5) | (ftype << 3) | opcode);
                op->aux = fbits;
                return true;
            }
        }
        return false;
    }

    // Must have bits[27:25] == 111 (op0 = x111) and bit31 == 0 for Advanced SIMD (scalar has bit28=1, vector has bit28=0)!
    if ((insn & 0x8E000000u) != 0x0E000000u) return false;
    uint32_t Q = (insn >> 30) & 1u;
    uint32_t U = (insn >> 29) & 1u;

    // B0. NEON Scalar Copy / DUP (MOV Bd/Hd/Sd/Dd, Vn.T[idx]): (insn & 0xFFE0FC00) == 0x5E000400
    if ((insn & 0xFFE0FC00u) == 0x5E000400u) {
        uint32_t imm5 = (insn >> 16) & 0x1Fu;
        if (imm5 == 0u) return false;
        uint32_t size = (uint32_t)__builtin_ctz(imm5);
        if (size > 3u) return false;
        uint32_t idx = imm5 >> (size + 1u);
        op->handler = a64_op_neon_scalar_dup;
        op->rd = (uint8_t)rd;
        op->rn = (uint8_t)rn;
        op->ra = (uint8_t)size;
        op->aux = idx;
        return true;
    }

    // B. NEON Scalar 2-Reg Misc: (insn & 0xDF3E0C00) == 0x5E200800 (bit28=1, Q=1)
    if ((insn & 0xDF3E0C00u) == 0x5E200800u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 0x1Fu;
        // FP scalar ops have size[1]==sz_bit? Wait: for SCVTF/UCVTF/FCM*/FCVT*:
        // size = (0:S, 1:D) for opc=0x1D(SCVTF/UCVTF), 0x0C(FCMGT/E), 0x0D(FCMEQ/LT);
        // size = (2:S, 3:D) for opc=0x1B(FCVTZS/ZU), 0x1A(FCVTNS/NU/AS/AU), 0x1B/0x1C(FCVTMS/PS), 0x1D(FRECPE/FRSQRTE)!
        uint32_t kind = 0xFFu;
        uint32_t is_d = size & 1u;
        bool hi_sz = (size >> 1) != 0u;
        if (!hi_sz) {
            if (opc == 0x1Du) kind = U ? 1u : 0u;           // SCVTF / UCVTF
            else if (opc == 0x1Au) kind = U ? 5u : 4u;      // FCVTNU / FCVTNS
            else if (opc == 0x1Bu) kind = U ? 7u : 6u;      // FCVTMU / FCVTMS
            else if (opc == 0x1Cu) kind = U ? 11u : 10u;    // FCVTAU / FCVTAS
        } else {
            if (opc == 0x1Bu) kind = U ? 3u : 2u;           // FCVTZU / FCVTZS
            else if (opc == 0x1Au) kind = U ? 9u : 8u;      // FCVTPU / FCVTPS
            else if (opc == 0x0Cu) kind = U ? 13u : 12u;    // FCMGE #0 / FCMGT #0
            else if (opc == 0x0Du) kind = U ? 15u : 14u;    // FCMLE #0 / FCMEQ #0
            else if (opc == 0x0Eu && U == 0u) kind = 16u;   // FCMLT #0
            else if (opc == 0x1Du && U == 0u) kind = 17u;   // FRECPE
            else if (opc == 0x1Du && U == 1u) kind = 18u;   // FRSQRTE
        }
        if (kind != 0xFFu) {
            op->handler = a64_op_neon_scalar_2misc;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)((is_d << 6) | kind);
            return true;
        }
        // Integer: SQABS/SQNEG and the narrowing SQXTN/UQXTN/SQXTUN at every size; compares with zero, ABS and NEG
        // on D only.
        uint32_t ikind = 0xFFu, iflags = 0u;
        if (opc == 0x07u) ikind = U ? A64_M2_SQNEG : A64_M2_SQABS;
        else if (opc == 0x14u && size < 3u) { ikind = A64_M2_NARROW; iflags = U ? 3u : 0u; } // SQXTN / UQXTN
        else if (opc == 0x12u && U == 1u && size < 3u) { ikind = A64_M2_NARROW; iflags = 2u; } // SQXTUN
        else if (size == 3u) {
            if (opc == 0x08u) ikind = U ? A64_M2_CMGE0 : A64_M2_CMGT0;
            else if (opc == 0x09u) ikind = U ? A64_M2_CMLE0 : A64_M2_CMEQ0;
            else if (opc == 0x0Au && U == 0u) ikind = A64_M2_CMLT0;
            else if (opc == 0x0Bu) ikind = U ? A64_M2_NEG : A64_M2_ABS;
        }
        if (ikind != 0xFFu) {
            op->handler = a64_op_neon_2misc_int;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)(size | 8u);
            op->aux = ikind | (iflags << 8);
            return true;
        }
        return false;
    }

    // B2. NEON Scalar Pairwise (FADDP/FMAXP/FMINP/FMAXNMP/FMINNMP/ADDP.D): (insn & 0xDF3E0C00) == 0x5E300800
    if ((insn & 0xDF3E0C00u) == 0x5E300800u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 0x1Fu;
        uint32_t is_d = size & 1u;
        bool hi_sz = (size >> 1) != 0u;
        uint32_t kind = 0xFFu;
        if (U == 0u && size == 3u && opc == 0x1Bu) kind = 5u; // ADDP Dd, Vn.2D
        else if (U == 1u && !hi_sz && opc == 0x0Du) kind = 0u; // FADDP S/D
        else if (U == 1u && !hi_sz && opc == 0x0Fu) kind = 1u; // FMAXP
        else if (U == 1u && hi_sz  && opc == 0x0Fu) kind = 2u; // FMINP
        else if (U == 1u && !hi_sz && opc == 0x0Cu) kind = 3u; // FMAXNMP
        else if (U == 1u && hi_sz  && opc == 0x0Cu) kind = 4u; // FMINNMP
        if (kind != 0xFFu) {
            op->handler = a64_op_neon_scalar_pair;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)((is_d << 4) | kind);
            return true;
        }
        return false;
    }

    // B3. NEON Scalar 3-Same FP (FABD/FCMEQ/FCMGE/FCMGT/FACGE/FACGT/FMULX/FRECPS/FRSQRTS): (insn & 0xDF200400) == 0x5E200400
    if ((insn & 0xDF200400u) == 0x5E200400u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 11) & 0x1Fu;
        uint32_t is_d = size & 1u;
        bool hi_sz = (size >> 1) != 0u;
        uint32_t kind = 0xFFu;
        if (U == 1u && hi_sz  && opc == 0x1Au) kind = 0u; // FABD
        else if (U == 0u && !hi_sz && opc == 0x1Cu) kind = 1u; // FCMEQ
        else if (U == 1u && !hi_sz && opc == 0x1Cu) kind = 2u; // FCMGE
        else if (U == 1u && hi_sz  && opc == 0x1Cu) kind = 3u; // FCMGT
        else if (U == 1u && !hi_sz && opc == 0x1Du) kind = 4u; // FACGE
        else if (U == 1u && hi_sz  && opc == 0x1Du) kind = 5u; // FACGT
        else if (U == 0u && !hi_sz && opc == 0x1Bu) kind = 6u; // FMULX
        else if (U == 0u && !hi_sz && opc == 0x1Fu) kind = 7u; // FRECPS
        else if (U == 0u && hi_sz  && opc == 0x1Fu) kind = 8u; // FRSQRTS
        if (kind != 0xFFu) {
            op->handler = a64_op_neon_scalar_fp3;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((is_d << 4) | kind);
            return true;
        }
        // Integer. Saturating add, subtract and shifts at every size; plain and rounding shifts on D only.
        uint32_t skind = 0xFFu;
        if (opc == 0x01u) skind = 4u;                         // SQADD / UQADD
        else if (opc == 0x05u) skind = 5u;                    // SQSUB / UQSUB
        else if (opc == 0x09u) skind = 2u;                    // SQSHL / UQSHL
        else if (opc == 0x0Bu) skind = 3u;                    // SQRSHL / UQRSHL
        else if (opc == 0x08u && size == 3u) skind = 0u;      // SSHL / USHL
        else if (opc == 0x0Au && size == 3u) skind = 1u;      // SRSHL / URSHL
        if (skind != 0xFFu) {
            op->handler = a64_op_neon_sat3;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)(size | 8u);
            op->aux = skind | (U << 4);
            return true;
        }
        if (size == 3u) {
            uint32_t dkind = 0xFFu;
            if (opc == 0x10u) dkind = U ? 1u : 0u;            // ADD / SUB
            else if (opc == 0x06u) dkind = U ? 3u : 2u;       // CMGT / CMHI
            else if (opc == 0x07u) dkind = U ? 5u : 4u;       // CMGE / CMHS
            else if (opc == 0x11u) dkind = U ? 7u : 6u;       // CMTST / CMEQ
            if (dkind != 0xFFu) {
                op->handler = a64_op_neon_scalar_int3;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->rm = (uint8_t)rm;
                op->ra = (uint8_t)dkind;
                return true;
            }
        }
        return false;
    }

    // C. NEON Scalar Indexed Element (FMUL/FMLA/FMLS): (insn & 0xDF000400) == 0x5F000000
    if ((insn & 0xDF000400u) == 0x5F000000u) {
        uint32_t size = (insn >> 22) & 3u; // 2=S, 3=D
        uint32_t L = (insn >> 21) & 1u;
        uint32_t M = (insn >> 20) & 1u;
        uint32_t rm4 = (insn >> 16) & 15u;
        uint32_t opc = (insn >> 12) & 15u;
        uint32_t H = (insn >> 11) & 1u;
        uint32_t kind = 0xFFu;
        if (U == 0u && opc == 9u) kind = 8u;      // FMUL scalar
        else if (U == 0u && opc == 1u) kind = 9u; // FMLA scalar
        else if (U == 0u && opc == 5u) kind = 10u;// FMLS scalar
        if (kind != 0xFFu && (size == 2u || size == 3u)) {
            uint32_t idx = (size == 2u) ? ((H << 1) | L) : H;
            if (size == 3u && L != 0u) return false;
            op->handler = a64_op_neon_elem;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)((M << 4) | rm4);
            op->ra = (uint8_t)((size << 4) | kind);
            op->aux = idx;
            return true;
        }
        return false;
    }

    // C2. NEON Scalar Shift by Immediate: (insn & 0xDF800400) == 0x5F000400 with immh != 0
    if ((insn & 0xDF800400u) == 0x5F000400u) return a64_decode_neon_shift_imm2(insn, op, true);

    // All remaining Advanced SIMD vector groups require bit28 == 0
    if ((insn & 0x10000000u) != 0u) return false;

    // C3. NEON Across Lanes: (insn & 0x9F3E0C00) == 0x0E300800
    if ((insn & 0x9F3E0C00u) == 0x0E300800u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 0x1Fu;
        uint32_t kind = 0xFFu;
        bool int_ok = size < 2u || (size == 2u && Q);
        if (opc == 0x03u && int_ok) kind = A64_RD_ADDLV;                 // SADDLV / UADDLV
        else if (opc == 0x0Au && int_ok) kind = A64_RD_MAXV;             // SMAXV / UMAXV
        else if (opc == 0x1Au && int_ok) kind = A64_RD_MINV;             // SMINV / UMINV
        else if (opc == 0x1Bu && int_ok && U == 0u) kind = A64_RD_ADDV;  // ADDV
        else if (U == 1u && Q && (size & 1u) == 0u) {                    // single precision, 4S only
            if (opc == 0x0Fu) kind = (size >> 1) ? A64_RD_FMINV : A64_RD_FMAXV;
            else if (opc == 0x0Cu) kind = (size >> 1) ? A64_RD_FMINNMV : A64_RD_FMAXNMV;
            size = 2u;
        }
        if (kind == 0xFFu) return false;
        op->handler = a64_op_neon_reduce;
        op->rd = (uint8_t)rd;
        op->rn = (uint8_t)rn;
        op->ra = (uint8_t)(size | (Q << 2));
        op->aux = kind | (U << 4);
        return true;
    }

    // C4. NEON Three Different (long, wide, narrowing high): (insn & 0x9F200C00) == 0x0E200000
    if ((insn & 0x9F200C00u) == 0x0E200000u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 0xFu;
        // Not here: SQDMLAL (9), SQDMLSL (11), SQDMULL (13), PMULL (14).
        if (size == 3u || !(opc <= 8u || opc == 10u || opc == 12u)) return false;
        op->handler = a64_op_neon_widen3;
        op->rd = (uint8_t)rd;
        op->rn = (uint8_t)rn;
        op->rm = (uint8_t)rm;
        op->ra = (uint8_t)(size | (Q << 2));
        op->aux = opc | (U << 4);
        return true;
    }

    // D. NEON Modified Immediate: (insn & 0x9FF80400) == 0x0F000400 (immh == 0, bit10 == 1)
    if ((insn & 0x9FF80400u) == 0x0F000400u) {
        uint32_t cmode = (insn >> 12) & 0xFu;
        uint32_t abc = (insn >> 16) & 7u;
        uint32_t defgh = (insn >> 5) & 0x1Fu;
        uint32_t imm8 = (abc << 5) | defgh;
        if (cmode == 15u && U == 1u && Q == 0u) return false; // FMOV .2D requires Q=1
        uint64_t imm = 0; uint32_t kind = 0;
        if (a64_neon_expand_imm(U, cmode, imm8, &imm, &kind)) {
            op->handler = a64_op_neon_movi;
            op->rd = (uint8_t)rd;
            op->ra = (uint8_t)kind;
            op->aux = Q;
            op->imm = imm;
            return true;
        }
        return false;
    }

    // E. NEON Copy (DUP/INS/SMOV/UMOV): (insn & 0x9FE08400) == 0x0E000400 (U=0 for Q=0/1; U=1,Q=1 for INS elem)
    if ((insn & 0x9FE08400u) == 0x0E000400u && !(U && !Q)) {
        uint32_t imm5 = (insn >> 16) & 0x1Fu;
        uint32_t imm4 = (insn >> 11) & 0xFu;
        if (imm5 == 0u) return false;
        uint32_t size = (uint32_t)__builtin_ctz(imm5);
        if (size > 3u) return false;
        uint32_t idx_d = imm5 >> (size + 1u);
        if (U == 1u) { // INS (element): Q=1, U=1
            uint32_t idx_s = imm4 >> size;
            op->handler = a64_op_neon_copy;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)((1u << 5) | (size << 3) | 5u);
            op->aux = (idx_s << 4) | idx_d;
            return true;
        }
        uint32_t kind = 0xFFu;
        if (imm4 == 0u)      kind = 0u; // DUP (element)
        else if (imm4 == 1u) kind = 1u; // DUP (general)
        else if (imm4 == 5u && (size < 3u) && (Q || size < 2u)) kind = 2u; // SMOV
        else if (imm4 == 7u && ((Q && size == 3u) || (!Q && size < 3u))) kind = 3u; // UMOV
        else if (imm4 == 3u && Q == 1u) kind = 4u; // INS (general)
        if (kind != 0xFFu) {
            if ((kind == 0u || kind == 1u) && size == 3u && Q == 0u) return false; // 1D invalid for vector DUP
            op->handler = a64_op_neon_copy;
            op->rd = (kind == 2u || kind == 3u) ? a64_rd_zr(rd) : (uint8_t)rd;
            op->rn = (kind == 1u || kind == 4u) ? a64_rn_zr(rn) : (uint8_t)rn;
            op->ra = (uint8_t)((Q << 5) | (size << 3) | kind);
            op->aux = (kind == 4u) ? idx_d : (idx_d << 4);
            return true;
        }
        return false;
    }

    // F. NEON Permute (UZP/TRN/ZIP): (insn & 0x9F208C00) == 0x0E000800 (U==0)
    if ((insn & 0xBF208C00u) == 0x0E000800u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 7u;
        if (size == 3u && Q == 0u) return false;
        if (opc == 1u || opc == 2u || opc == 3u || opc == 5u || opc == 6u || opc == 7u) {
            op->handler = a64_op_neon_perm;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((Q << 6) | (size << 4) | opc);
            return true;
        }
        return false;
    }

    // G0. NEON TBL / TBX: (insn & 0xBFE08C00) == 0x0E000000 (bit15=0, bits[11:10]=00; bits[14:13]=len, bit12=is_tbx)
    if ((insn & 0xBFE08C00u) == 0x0E000000u) {
        uint32_t len = (insn >> 13) & 3u;
        uint32_t is_tbx = (insn >> 12) & 1u;
        op->handler = a64_op_neon_tbl;
        op->rd = (uint8_t)rd;
        op->rn = (uint8_t)rn;
        op->rm = (uint8_t)rm;
        op->ra = (uint8_t)((Q << 4) | (is_tbx << 3) | len);
        return true;
    }

    // G. NEON EXT: (insn & 0xBFE08400) == 0x2E000000 (U=1, bits[24:21]=0000, bit15=0, bit10=0)
    if ((insn & 0xBFE08400u) == 0x2E000000u) {
        uint32_t imm4 = (insn >> 11) & 0xFu;
        if (!Q && (imm4 & 8u)) return false;
        op->handler = a64_op_neon_perm;
        op->rd = (uint8_t)rd;
        op->rn = (uint8_t)rn;
        op->rm = (uint8_t)rm;
        op->ra = (uint8_t)(Q << 6); // kind=0 -> EXT
        op->aux = imm4;
        return true;
    }

    // H. NEON Vector 3-Same: (insn & 0x9F200400) == 0x0E200400 (bit24=0, bit21=1, bit10=1)
    if ((insn & 0x9F200400u) == 0x0E200400u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 11) & 0x1Fu;
        // Bitwise ops: opc == 0x03 (AND/BIC/ORR/ORN for U=0; EOR/BSL/BIT/BIF for U=1)
        if (opc == 0x03u) {
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((Q << 4) | (U << 2) | size);
            if (U == 0u && size == 2u && rn == rm) {
                op->handler = Q ? a64_op_neon_mov_16b : a64_op_neon_mov_8b;
            } else {
                op->handler = a64_op_neon_bit;
            }
            return true;
        }
        // Floating-point 3-same ops (sz = size & 1, hi_sz = size >> 1)
        uint32_t is_d = size & 1u;
        bool hi_sz = (size >> 1) != 0u;
        if (!(is_d && !Q)) {
            uint32_t fkind = 0xFFu;
            if (!hi_sz) {
                if (U == 0u) {
                    if (opc == 0x1Au) fkind = 0u;      // FADD
                    else if (opc == 0x19u) fkind = 4u; // FMLA
                    else if (opc == 0x1Eu) fkind = 6u; // FMAX
                    else if (opc == 0x18u) fkind = 8u; // FMAXNM
                    else if (opc == 0x1Cu) fkind = 10u;// FCMEQ
                    else if (opc == 0x1Fu) fkind = 16u;// FRECPS
                    else if (opc == 0x1Bu) fkind = 18u;// FMULX
                } else {
                    if (opc == 0x1Bu) fkind = 2u;      // FMUL
                    else if (opc == 0x1Fu) fkind = 3u; // FDIV
                    else if (opc == 0x1Cu) fkind = 11u;// FCMGE
                    else if (opc == 0x1Au) fkind = 19u;// FADDP
                    else if (opc == 0x1Du) fkind = 13u;// FACGE
                }
            } else {
                if (U == 0u) {
                    if (opc == 0x1Au) fkind = 1u;      // FSUB
                    else if (opc == 0x19u) fkind = 5u; // FMLS
                    else if (opc == 0x1Eu) fkind = 7u; // FMIN
                    else if (opc == 0x18u) fkind = 9u; // FMINNM
                    else if (opc == 0x1Fu) fkind = 17u;// FRSQRTS
                } else {
                    if (opc == 0x1Cu) fkind = 12u;     // FCMGT
                    else if (opc == 0x1Au) fkind = 15u;// FABD
                    else if (opc == 0x1Du) fkind = 14u;// FACGT
                }
            }
            if (fkind != 0xFFu) {
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->rm = (uint8_t)rm;
                op->ra = (uint8_t)((Q << 6) | (is_d << 5) | fkind);
#if defined(__aarch64__)
                if (Q && !is_d) {
                    if (fkind == 0u)      { op->handler = a64_op_neon_fadd_4s; return true; }
                    else if (fkind == 1u) { op->handler = a64_op_neon_fsub_4s; return true; }
                    else if (fkind == 2u) { op->handler = a64_op_neon_fmul_4s; return true; }
                    else if (fkind == 4u) { op->handler = a64_op_neon_fmla_4s; return true; }
                    else if (fkind == 5u) { op->handler = a64_op_neon_fmls_4s; return true; }
                }
#endif
                op->handler = a64_op_neon_fp3;
                return true;
            }
        }
        // Pairwise ops (ADDP / SMAXP / SMINP / UMAXP / UMINP / FMAXP / FMINP / FMAXNMP / FMINNMP)
        uint32_t pkind = 0xFFu;
        uint32_t psize = size;
        if (opc == 0x17u && U == 0u && !(size == 3u && !Q)) pkind = 0u;                      // ADDP
        else if (opc == 0x14u && size < 3u) pkind = U ? 3u : 1u;                             // SMAXP / UMAXP
        else if (opc == 0x15u && size < 3u) pkind = U ? 4u : 2u;                             // SMINP / UMINP
        else if (U == 1u && opc == 0x1Eu && !(is_d && !Q)) { pkind = hi_sz ? 6u : 5u; psize = is_d; } // FMAXP / FMINP
        else if (U == 1u && opc == 0x18u && !(is_d && !Q)) { pkind = hi_sz ? 8u : 7u; psize = is_d; } // FMAXNMP / FMINNMP
        if (pkind != 0xFFu) {
            op->handler = a64_op_neon_pairwise;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((Q << 6) | (psize << 4) | pkind);
            return true;
        }
        // Integer 3-same ops
        uint32_t ikind = 0xFFu;
        uint32_t aux = 0u;
        if (opc == 0x10u) ikind = U ? 1u : 0u;                          // ADD / SUB
        else if (opc == 0x13u && U == 0u && size < 3u) ikind = 2u;      // MUL
        else if (opc == 0x12u && size < 3u) ikind = U ? 4u : 3u;        // MLA / MLS
        else if (opc == 0x11u && U == 1u) ikind = 5u;                   // CMEQ
        else if (opc == 0x06u) ikind = U ? 8u : 6u;                     // CMGT / CMHI
        else if (opc == 0x07u) ikind = U ? 9u : 7u;                     // CMGE / CMHS
        else if (opc == 0x11u && U == 0u) ikind = 10u;                  // CMTST
        else if (opc == 0x0Cu && size < 3u) ikind = U ? 13u : 11u;      // SMAX / UMAX
        else if (opc == 0x0Du && size < 3u) ikind = U ? 14u : 12u;      // SMIN / UMIN
        else if (opc == 0x08u) { ikind = 15u; aux = U; }                // SSHL / USHL
        if (ikind != 0xFFu && !(size == 3u && !Q)) {
            op->handler = a64_op_neon_int3;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)((Q << 6) | (size << 4) | ikind);
            op->aux = aux;
            return true;
        }
        uint32_t skind = 0xFFu;
        if (opc == 0x01u) skind = 4u;        // SQADD / UQADD
        else if (opc == 0x05u) skind = 5u;   // SQSUB / UQSUB
        else if (opc == 0x09u) skind = 2u;   // SQSHL / UQSHL
        else if (opc == 0x0Au) skind = 1u;   // SRSHL / URSHL
        else if (opc == 0x0Bu) skind = 3u;   // SQRSHL / UQRSHL
        if (skind != 0xFFu && !(size == 3u && !Q)) {
            op->handler = a64_op_neon_sat3;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)rm;
            op->ra = (uint8_t)(size | (Q << 2));
            op->aux = skind | (U << 4);
            return true;
        }
        return false;
    }

    // I. NEON Vector Indexed Element: (insn & 0x9F000400) == 0x0F000000 (bit24=1, bit10=0)
    if ((insn & 0x9F000400u) == 0x0F000000u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t L = (insn >> 21) & 1u;
        uint32_t M = (insn >> 20) & 1u;
        uint32_t rm4 = (insn >> 16) & 15u;
        uint32_t opc = (insn >> 12) & 15u;
        uint32_t H = (insn >> 11) & 1u;
        uint32_t kind = 0xFFu;
        if (U == 0u && opc == 9u) kind = 0u;       // FMUL
        else if (U == 0u && opc == 1u) kind = 1u;  // FMLA
        else if (U == 0u && opc == 5u) kind = 2u;  // FMLS
        else if (U == 1u && opc == 9u) kind = 3u;  // FMULX
        else if (U == 0u && opc == 8u) kind = 4u;  // MUL
        else if (U == 1u && opc == 0u) kind = 5u;  // MLA
        else if (U == 1u && opc == 4u) kind = 6u;  // MLS
        if ((opc == 2u || opc == 6u || opc == 10u) && (size == 1u || size == 2u)) { // SMLAL/UMLAL, SMLSL/UMLSL, SMULL/UMULL
            op->handler = a64_op_neon_widen3;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->rm = (uint8_t)((size == 1u) ? rm4 : ((M << 4) | rm4));
            op->ra = (uint8_t)(size | (Q << 2) | 8u);
            op->aux = (opc == 2u ? 8u : opc == 6u ? 10u : 12u) | (U << 4) |
                      (((size == 1u) ? ((H << 2) | (L << 1) | M) : ((H << 1) | L)) << 8);
            return true;
        }
        if (kind != 0xFFu) {
            bool is_fp = (kind <= 3u);
            if (is_fp && (size == 2u || (size == 3u && Q && L == 0u))) {
                uint32_t idx = (size == 2u) ? ((H << 1) | L) : H;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->rm = (uint8_t)((M << 4) | rm4);
                op->ra = (uint8_t)((Q << 6) | (size << 4) | kind);
                op->aux = idx;
#if defined(__aarch64__)
                if (Q && size == 2u) {
                    if (kind == 0u)      { op->handler = a64_op_neon_fmul_4s_elem; return true; }
                    else if (kind == 1u) { op->handler = a64_op_neon_fmla_4s_elem; return true; }
                    else if (kind == 2u) { op->handler = a64_op_neon_fmls_4s_elem; return true; }
                }
#endif
                op->handler = a64_op_neon_elem;
                return true;
            }
            if (!is_fp && (size == 1u || size == 2u)) {
                uint32_t idx = (size == 1u) ? ((H << 2) | (L << 1) | M) : ((H << 1) | L);
                uint32_t vrm = (size == 1u) ? rm4 : ((M << 4) | rm4);
                op->handler = a64_op_neon_elem;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->rm = (uint8_t)vrm;
                op->ra = (uint8_t)((Q << 6) | (size << 4) | kind);
                op->aux = idx;
                return true;
            }
        }
        return false;
    }

    // J. NEON Vector 2-Reg Misc: (insn & 0x9F3E0C00) == 0x0E200800
    if ((insn & 0x9F3E0C00u) == 0x0E200800u) {
        uint32_t size = (insn >> 22) & 3u;
        uint32_t opc = (insn >> 12) & 0x1Fu;
        uint32_t sz_fp = size & 1u;
        bool hi_sz = (size >> 1) != 0u;
        uint32_t kind = 0xFFu;
        uint32_t out_sz = size;
        uint32_t aux = 0u;

        // FP 2-reg misc
        if (!hi_sz) {
            if (opc == 0x1Du) { kind = U ? 1u : 0u; out_sz = sz_fp; }       // SCVTF / UCVTF
            else if (opc == 0x1Au) { kind = U ? 5u : 4u; out_sz = sz_fp; }  // FCVTNU / FCVTNS
            else if (opc == 0x1Bu) { kind = U ? 7u : 6u; out_sz = sz_fp; }  // FCVTMU / FCVTMS
            else if (opc == 0x17u && !U && size == 1u) { kind = 11u; out_sz = 0u; }   // FCVTL / FCVTL2 (2S->2D)
            else if (opc == 0x16u && !U && size == 1u) { kind = 12u; out_sz = 0u; }   // FCVTN / FCVTN2 (2D->2S)
            else if (opc == 0x18u) { kind = 22u; out_sz = sz_fp; aux = U ? 4u : 0u; } // FRINTA / FRINTN
            else if (opc == 0x19u) { kind = 22u; out_sz = sz_fp; aux = U ? 6u : 2u; } // FRINTX / FRINTM
        } else {
            if (opc == 0x1Bu) { kind = U ? 3u : 2u; out_sz = sz_fp; }       // FCVTZU / FCVTZS
            else if (opc == 0x0Cu) { kind = 20u; out_sz = sz_fp; aux = U ? 1u : 0u; } // FCMGE/GT #0
            else if (opc == 0x0Du) { kind = 20u; out_sz = sz_fp; aux = U ? 3u : 2u; } // FCMLE/EQ #0
            else if (opc == 0x0Eu && !U) { kind = 20u; out_sz = sz_fp; aux = 4u; }    // FCMLT #0
            else if (opc == 0x0Fu && !U) { kind = 8u; out_sz = sz_fp; }     // FABS
            else if (opc == 0x0Fu && U)  { kind = 9u; out_sz = sz_fp; }     // FNEG
            else if (opc == 0x1Fu && U)  { kind = 10u; out_sz = sz_fp; }    // FSQRT
            else if (opc == 0x1Du) { kind = 21u; out_sz = sz_fp; aux = U; } // FRECPE / FRSQRTE
            else if (opc == 0x18u && !U) { kind = 22u; out_sz = sz_fp; aux = 1u; }    // FRINTP
            else if (opc == 0x19u) { kind = 22u; out_sz = sz_fp; aux = U ? 5u : 3u; } // FRINTI / FRINTZ
        }
        // Integer 2-reg misc
        if (kind == 0xFFu) {
            if (opc == 0x05u && U == 1u && size == 0u) { kind = 13u; }      // NOT / MVN
            else if (opc == 0x0Bu && U == 1u) { kind = 14u; }               // NEG
            else if (opc == 0x0Bu && U == 0u) { kind = 15u; }               // ABS
            else if (opc == 0x05u && U == 0u && size == 0u) { kind = 16u; } // CNT
            else if (opc == 0x00u && U == 0u && size <= 2u) { kind = 17u; aux = 0u; } // REV64
            else if (opc == 0x00u && U == 1u && size <= 1u) { kind = 17u; aux = 1u; } // REV32
            else if (opc == 0x01u && U == 0u && size == 0u) { kind = 17u; aux = 2u; } // REV16
            else if (opc == 0x12u && U == 0u && size <= 2u) { kind = 18u; } // XTN / XTN2
            else if (opc == 0x08u) { kind = 19u; aux = U ? 1u : 0u; }       // CMGE / CMGT #0
            else if (opc == 0x09u) { kind = 19u; aux = U ? 3u : 2u; }       // CMLE / CMEQ #0
            else if (opc == 0x0Au && !U) { kind = 19u; aux = 4u; }          // CMLT #0
        }
        if (kind == 0xFFu) {
            uint32_t ikind = 0xFFu, iflags = 0u;
            if (opc == 0x02u && size < 3u) { ikind = A64_M2_ADDLP; iflags = U; }              // SADDLP / UADDLP
            else if (opc == 0x06u && size < 3u) { ikind = A64_M2_ADALP; iflags = U; }         // SADALP / UADALP
            else if (opc == 0x04u && size < 3u) ikind = U ? A64_M2_CLZ : A64_M2_CLS;
            else if (opc == 0x05u && U == 1u && size == 1u) ikind = A64_M2_RBIT;
            else if (opc == 0x07u && !(size == 3u && !Q)) ikind = U ? A64_M2_SQNEG : A64_M2_SQABS;
            else if (opc == 0x14u && size < 3u) { ikind = A64_M2_NARROW; iflags = U ? 3u : 0u; }  // SQXTN / UQXTN (+2)
            else if (opc == 0x12u && U == 1u && size < 3u) { ikind = A64_M2_NARROW; iflags = 2u; } // SQXTUN (+2)
            else if (opc == 0x13u && U == 1u && size < 3u) ikind = A64_M2_SHLL;               // SHLL (+2)
            if (ikind != 0xFFu) {
                op->handler = a64_op_neon_2misc_int;
                op->rd = (uint8_t)rd;
                op->rn = (uint8_t)rn;
                op->ra = (uint8_t)((ikind == A64_M2_RBIT ? 0u : size) | (Q << 2));
                op->aux = ikind | (iflags << 8);
                return true;
            }
        }
        if (kind != 0xFFu) {
            // Check Q=0 validity for 64-bit elements
            bool needs_q = (kind <= 10u || kind == 20u || kind == 21u || kind == 22u) ? (out_sz == 1u)
                         : (kind == 14u || kind == 15u || kind == 19u) ? (out_sz == 3u) : false;
            if (needs_q && !Q) return false;
            op->handler = a64_op_neon_2misc;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)((Q << 7) | (out_sz << 5) | kind);
            op->aux = aux;
            return true;
        }
        return false;
    }

    // K. NEON Shift by Immediate: (insn & 0x9F800400) == 0x0F000400 with immh != 0
    if ((insn & 0x9F800400u) == 0x0F000400u) {
        uint32_t immh = (insn >> 19) & 0xFu;
        uint32_t immb = (insn >> 16) & 7u;
        uint32_t opc = (insn >> 11) & 0x1Fu;
        if (immh == 0u) return false;
        uint32_t size = 31u - (uint32_t)__builtin_clz(immh); // 0=B,1=H,2=S,3=D
        uint32_t esize_bits = 8u << size;
        uint32_t imm7 = (immh << 3) | immb;
        uint32_t sh_l = imm7 - esize_bits;
        uint32_t sh_r = (2u * esize_bits) - imm7;
        uint32_t kind = 0xFFu;
        uint32_t sh = 0u;
        if (opc == 0x0Au && U == 0u) { kind = 0u; sh = sh_l; }                       // SHL
        else if (opc == 0x00u)       { kind = U ? 2u : 1u; sh = sh_r; }              // SSHR / USHR
        else if (opc == 0x02u)       { kind = U ? 9u : 8u; sh = sh_r; }              // SSRA / USRA
        else if (opc == 0x14u && size < 3u) { kind = U ? 4u : 3u; sh = sh_l; }       // SSHLL / USHLL (+2)
        else if (opc == 0x10u && U == 0u && size < 3u) { kind = 5u; sh = sh_r; }     // SHRN (+2)
        else if (opc == 0x0Au && U == 1u) { kind = 6u; sh = sh_l; }                  // SLI
        else if (opc == 0x08u && U == 1u) { kind = 7u; sh = sh_r; }                  // SRI
        if (kind != 0xFFu) {
            if (size == 3u && !Q) return false;
            op->handler = a64_op_neon_shift_imm;
            op->rd = (uint8_t)rd;
            op->rn = (uint8_t)rn;
            op->ra = (uint8_t)((Q << 6) | (size << 4) | kind);
            op->aux = sh;
            return true;
        }
        return a64_decode_neon_shift_imm2(insn, op, false);
    }

    return false;
}
