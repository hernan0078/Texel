// Texel addition (not part of upstream Play--CodeGen). See Jitter_CodeGen_Interp.h.

#include "Jitter_CodeGen_Interp.h"
#include "Jitter.h"
#include <cstring>
#include <cfenv>
#include <cmath>
#include <stdexcept>
#include <string>

#if !defined(__aarch64__)
#error "The interpreter backend relies on the AArch64 calling convention and NEON."
#endif
#include <arm_neon.h>

using namespace Jitter;

namespace
{
	// clang-format off
#define COND_LIST(X) X(EQ) X(NE) X(BL) X(BE) X(AB) X(AE) X(LT) X(LE) X(GT) X(GE)

#define OP_LIST(X) \
	X(RET) X(NOPI) \
	X(MOV32) X(MOV64) X(MOV128) \
	X(ADD) X(SUB) X(AND) X(OR) X(XOR) X(NOT) X(LZC) X(SRA) X(SRL) X(SLL) \
	X(CMP_EQ) X(CMP_NE) X(CMP_BL) X(CMP_BE) X(CMP_AB) X(CMP_AE) X(CMP_LT) X(CMP_LE) X(CMP_GT) X(CMP_GE) \
	X(JMP) \
	X(CJ_EQ) X(CJ_NE) X(CJ_BL) X(CJ_BE) X(CJ_AB) X(CJ_AE) X(CJ_LT) X(CJ_LE) X(CJ_GT) X(CJ_GE) \
	X(CJ64) \
	X(SELECT) X(MUL) X(MULS) X(DIV) X(DIVS) \
	X(RELTOREF) X(ADDREF) X(ISREFNULL) \
	X(LOAD8) X(LOAD16) X(LOAD32) X(LOAD64) X(LOAD128) \
	X(STORE8) X(STORE16) X(STORE32) X(STORE64) X(STORE128) \
	X(ADD64) X(SUB64) X(AND64) X(CMP64) X(MERGETO64) X(EXTLOW64) X(EXTHIGH64) X(SRA64) X(SRL64) X(SLL64) \
	X(MERGETO256) \
	X(FP_ADD) X(FP_SUB) X(FP_MUL) X(FP_DIV) X(FP_SQRT) X(FP_RSQRT) X(FP_RCPL) X(FP_ABS) X(FP_NEG) \
	X(FP_MAX) X(FP_MIN) X(FP_CMP) X(FP_CLAMP) X(FP_TOINT) X(FP_TOSINGLE) X(FP_SETRM) \
	X(MD_MOV_MASKED) X(MD_LOAD_MASKED) X(MD_STORE_MASKED) \
	X(MD_ADD_B) X(MD_ADD_H) X(MD_ADD_W) X(MD_ADDSS_B) X(MD_ADDSS_H) X(MD_ADDSS_W) X(MD_ADDUS_B) X(MD_ADDUS_H) X(MD_ADDUS_W) \
	X(MD_SUB_B) X(MD_SUB_H) X(MD_SUB_W) X(MD_SUBSS_B) X(MD_SUBSS_H) X(MD_SUBSS_W) X(MD_SUBUS_B) X(MD_SUBUS_H) X(MD_SUBUS_W) \
	X(MD_CLAMP_S) \
	X(MD_CMPEQ_B) X(MD_CMPEQ_H) X(MD_CMPEQ_W) X(MD_CMPGT_B) X(MD_CMPGT_H) X(MD_CMPGT_W) \
	X(MD_MIN_H) X(MD_MIN_W) X(MD_MAX_H) X(MD_MAX_W) \
	X(MD_AND) X(MD_BITSELECT) X(MD_OR) X(MD_XOR) X(MD_NOT) \
	X(MD_SRLH) X(MD_SRAH) X(MD_SLLH) X(MD_SRLW) X(MD_SRAW) X(MD_SLLW) \
	X(MD_SRL256) X(MD_MAKECLIP) X(MD_MAKESZ) X(MD_TOINT) X(MD_TOSINGLE) \
	X(MD_EXPAND32) X(MD_EXPANDLANE) \
	X(MD_UNPACK_LOWER_BH) X(MD_UNPACK_LOWER_HW) X(MD_UNPACK_LOWER_WD) \
	X(MD_UNPACK_UPPER_BH) X(MD_UNPACK_UPPER_HW) X(MD_UNPACK_UPPER_WD) \
	X(MD_PACK_HB) X(MD_PACK_WH) \
	X(MD_ADD_S) X(MD_SUB_S) X(MD_MUL_S) X(MD_DIV_S) X(MD_ABS_S) X(MD_NEG_S) X(MD_MIN_S) X(MD_MAX_S) X(MD_CMPLT_S) X(MD_CMPGT_S) \
	X(PARAM_CTX) X(PARAM32) X(PARAM64) X(PARAM_ADDR) X(CALL) X(RETVAL32) X(RETVAL64) X(RETVAL128) \
	X(EXTJMP) X(BREAK)
	// clang-format on

	enum IOP : uint16
	{
#define X(n) I_##n,
		OP_LIST(X)
#undef X
		    I_COUNT
	};

	enum BASE : uint8
	{
		BASE_CTX = 0,
		BASE_FRAME = 1,
		BASE_POOL = 2,
	};

	constexpr uint64 INTERP_MAGIC = 0x54584C4A49545250ULL; // never a valid AArch64 function prologue

	struct HEADER
	{
		uint64 magic;
		uint32 stackSize;
		uint32 poolOffset;
	};

	struct INSN
	{
		uint16 op;
		uint8 cc; //condition, scale, mask or param count
		uint8 bd, b1, b2, b3;
		uint8 pad;
		uint32 od, o1, o2, o3;
		uint32 jmp;
		uint32 pad2;
	};
	static_assert(sizeof(INSN) == 32, "INSN must be 32 bytes");

	struct RET128
	{
		uint64 lo, hi;
	};
	typedef RET128 (*GenericFct)(uint64, uint64, uint64, uint64, uint64, uint64, uint64, uint64);

	template <typename T>
	static inline __attribute__((always_inline)) T rd(const uint8* p)
	{
		T v;
		memcpy(&v, p, sizeof(T));
		return v;
	}

	template <typename T>
	static inline __attribute__((always_inline)) void wr(uint8* p, T v)
	{
		memcpy(p, &v, sizeof(T));
	}

	static inline uint32 Lzc(uint32 v)
	{
		if(static_cast<int32>(v) < 0) v = ~v;
		return (v == 0) ? 31 : (__builtin_clz(v) - 1);
	}

	static inline int32 FpToInt(float f)
	{
		return vcvts_s32_f32(f);
	}

	static inline uint32x4_t Blend(uint32x4_t dst, uint32x4_t src, uint8 mask)
	{
		static const uint32 lane[2] = {0, ~0U};
		const uint32 m[4] = {lane[mask & 1], lane[(mask >> 1) & 1], lane[(mask >> 2) & 1], lane[(mask >> 3) & 1]};
		return vbslq_u32(vld1q_u32(m), src, dst);
	}

	__attribute__((noinline))
	static const uint8* RunOne(const uint8* code, uint8* ctx)
	{
		static const void* const labels[] = {
#define X(n) &&L_##n,
		    OP_LIST(X)
#undef X
		};

		auto header = reinterpret_cast<const HEADER*>(code);
		auto frame = static_cast<uint8*>(__builtin_alloca_with_align(header->stackSize + 32, 256));
		uint8* const bases[3] = {ctx, frame, const_cast<uint8*>(code + header->poolOffset)};
		auto insns = reinterpret_cast<const INSN*>(code + sizeof(HEADER));
		auto i = insns;
		uint64 paramBuf[24];
		uint64* params = paramBuf + 8;
		unsigned int paramCount = 0;
		RET128 rv = {0, 0};

#define PD (bases[i->bd] + i->od)
#define P1 (bases[i->b1] + i->o1)
#define P2 (bases[i->b2] + i->o2)
#define P3 (bases[i->b3] + i->o3)
#define U32_1 rd<uint32>(P1)
#define U32_2 rd<uint32>(P2)
#define U32_3 rd<uint32>(P3)
#define S32_1 rd<int32>(P1)
#define S32_2 rd<int32>(P2)
#define U64_1 rd<uint64>(P1)
#define U64_2 rd<uint64>(P2)
#define F_1 rd<float>(P1)
#define F_2 rd<float>(P2)
#define V8_1 vld1q_u8(P1)
#define V8_2 vld1q_u8(P2)
#define V8_3 vld1q_u8(P3)
#define VU16(x) vreinterpretq_u16_u8(x)
#define VS16(x) vreinterpretq_s16_u8(x)
#define VU32(x) vreinterpretq_u32_u8(x)
#define VS32(x) vreinterpretq_s32_u8(x)
#define VS8(x) vreinterpretq_s8_u8(x)
#define VF(x) vreinterpretq_f32_u8(x)
#define SETD32(v) wr<uint32>(PD, static_cast<uint32>(v))
#define SETD64(v) wr<uint64>(PD, static_cast<uint64>(v))
#define SETDF(v) wr<float>(PD, (v))
#define SETDV(v) vst1q_u8(PD, (v))
#define NEXT           \
	{                  \
		i++;           \
		goto* labels[i->op]; \
	}
#define REFADDR (reinterpret_cast<uint8*>(U64_1) + static_cast<uint64>(U32_2) * i->cc)

		goto* labels[i->op];

	L_RET:
		return nullptr;
	L_NOPI:
	L_BREAK:
		NEXT;

	L_MOV32:
		SETD32(U32_1);
		NEXT;
	L_MOV64:
		SETD64(U64_1);
		NEXT;
	L_MOV128:
		SETDV(V8_1);
		NEXT;

	L_ADD:
		SETD32(U32_1 + U32_2);
		NEXT;
	L_SUB:
		SETD32(U32_1 - U32_2);
		NEXT;
	L_AND:
		SETD32(U32_1 & U32_2);
		NEXT;
	L_OR:
		SETD32(U32_1 | U32_2);
		NEXT;
	L_XOR:
		SETD32(U32_1 ^ U32_2);
		NEXT;
	L_NOT:
		SETD32(~U32_1);
		NEXT;
	L_LZC:
		SETD32(Lzc(U32_1));
		NEXT;
	L_SRA:
		SETD32(S32_1 >> (U32_2 & 31));
		NEXT;
	L_SRL:
		SETD32(U32_1 >> (U32_2 & 31));
		NEXT;
	L_SLL:
		SETD32(U32_1 << (U32_2 & 31));
		NEXT;

#define COND_EQ(a, b, s) ((a) == (b))
#define COND_NE(a, b, s) ((a) != (b))
#define COND_BL(a, b, s) ((a) < (b))
#define COND_BE(a, b, s) ((a) <= (b))
#define COND_AB(a, b, s) ((a) > (b))
#define COND_AE(a, b, s) ((a) >= (b))
#define COND_LT(a, b, s) (static_cast<s>(a) < static_cast<s>(b))
#define COND_LE(a, b, s) (static_cast<s>(a) <= static_cast<s>(b))
#define COND_GT(a, b, s) (static_cast<s>(a) > static_cast<s>(b))
#define COND_GE(a, b, s) (static_cast<s>(a) >= static_cast<s>(b))

#define X(c)                                         \
	L_CMP_##c:                                       \
	{                                                \
		uint32 a = U32_1, b = U32_2;                 \
		SETD32(COND_##c(a, b, int32) ? 1 : 0);       \
		NEXT;                                        \
	}                                                \
	L_CJ_##c:                                        \
	{                                                \
		uint32 a = U32_1, b = U32_2;                 \
		if(COND_##c(a, b, int32))                    \
		{                                            \
			i = insns + i->jmp;                      \
			goto* labels[i->op];                     \
		}                                            \
		NEXT;                                        \
	}
		COND_LIST(X)
#undef X

	L_JMP:
		i = insns + i->jmp;
		goto* labels[i->op];

	L_CJ64:
	{
		uint64 a = U64_1, b = U64_2;
		bool r = false;
		switch(i->cc)
		{
#define X(c)              \
	case CONDITION_##c:   \
		r = COND_##c(a, b, int64); \
		break;
			COND_LIST(X)
#undef X
		}
		if(r)
		{
			i = insns + i->jmp;
			goto* labels[i->op];
		}
		NEXT;
	}

	L_CMP64:
	{
		uint64 a = U64_1, b = U64_2;
		bool r = false;
		switch(i->cc)
		{
#define X(c)              \
	case CONDITION_##c:   \
		r = COND_##c(a, b, int64); \
		break;
			COND_LIST(X)
#undef X
		}
		SETD32(r ? 1 : 0);
		NEXT;
	}

	L_SELECT:
		SETD32(U32_1 ? U32_2 : U32_3);
		NEXT;
	L_MUL:
		SETD64(static_cast<uint64>(U32_1) * static_cast<uint64>(U32_2));
		NEXT;
	L_MULS:
		SETD64(static_cast<int64>(S32_1) * static_cast<int64>(S32_2));
		NEXT;
	L_DIV:
	{
		//Same results as the AArch64 UDIV/MSUB pair (x / 0 = 0, remainder = x)
		uint32 a = U32_1, b = U32_2;
		uint32 q = (b == 0) ? 0 : (a / b);
		uint32 r = a - (q * b);
		SETD64(static_cast<uint64>(q) | (static_cast<uint64>(r) << 32));
		NEXT;
	}
	L_DIVS:
	{
		int32 a = S32_1, b = S32_2;
		uint32 q = 0;
		if(b == 0)
			q = 0;
		else if((a == INT32_MIN) && (b == -1))
			q = static_cast<uint32>(INT32_MIN);
		else
			q = static_cast<uint32>(a / b);
		uint32 r = static_cast<uint32>(a) - (q * static_cast<uint32>(b));
		SETD64(static_cast<uint64>(q) | (static_cast<uint64>(r) << 32));
		NEXT;
	}

	L_RELTOREF:
		SETD64(reinterpret_cast<uint64>(ctx) + U32_1);
		NEXT;
	L_ADDREF:
		SETD64(U64_1 + U32_2);
		NEXT;
	L_ISREFNULL:
		SETD32((U64_1 == 0) ? 1 : 0);
		NEXT;

	L_LOAD8:
		SETD32(rd<uint8>(REFADDR));
		NEXT;
	L_LOAD16:
		SETD32(rd<uint16>(REFADDR));
		NEXT;
	L_LOAD32:
		SETD32(rd<uint32>(REFADDR));
		NEXT;
	L_LOAD64:
		SETD64(rd<uint64>(REFADDR));
		NEXT;
	L_LOAD128:
		SETDV(vld1q_u8(REFADDR));
		NEXT;
	L_STORE8:
		wr<uint8>(REFADDR, static_cast<uint8>(U32_3));
		NEXT;
	L_STORE16:
		wr<uint16>(REFADDR, static_cast<uint16>(U32_3));
		NEXT;
	L_STORE32:
		wr<uint32>(REFADDR, U32_3);
		NEXT;
	L_STORE64:
		wr<uint64>(REFADDR, rd<uint64>(P3));
		NEXT;
	L_STORE128:
		vst1q_u8(REFADDR, V8_3);
		NEXT;

	L_ADD64:
		SETD64(U64_1 + U64_2);
		NEXT;
	L_SUB64:
		SETD64(U64_1 - U64_2);
		NEXT;
	L_AND64:
		SETD64(U64_1 & U64_2);
		NEXT;
	L_MERGETO64:
		SETD64(static_cast<uint64>(U32_1) | (static_cast<uint64>(U32_2) << 32));
		NEXT;
	L_EXTLOW64:
		SETD32(U64_1);
		NEXT;
	L_EXTHIGH64:
		SETD32(U64_1 >> 32);
		NEXT;
	L_SRA64:
		SETD64(static_cast<int64>(U64_1) >> (U32_2 & 63));
		NEXT;
	L_SRL64:
		SETD64(U64_1 >> (U32_2 & 63));
		NEXT;
	L_SLL64:
		SETD64(U64_1 << (U32_2 & 63));
		NEXT;

	L_MERGETO256:
	{
		auto a = V8_1, b = V8_2;
		vst1q_u8(PD, a);
		vst1q_u8(PD + 16, b);
		NEXT;
	}

	L_FP_ADD:
		SETDF(F_1 + F_2);
		NEXT;
	L_FP_SUB:
		SETDF(F_1 - F_2);
		NEXT;
	L_FP_MUL:
		SETDF(F_1 * F_2);
		NEXT;
	L_FP_DIV:
		SETDF(F_1 / F_2);
		NEXT;
	L_FP_SQRT:
		SETDF(vget_lane_f32(vsqrt_f32(vdup_n_f32(F_1)), 0));
		NEXT;
	L_FP_RSQRT:
		SETDF(1.0f / vget_lane_f32(vsqrt_f32(vdup_n_f32(F_1)), 0));
		NEXT;
	L_FP_RCPL:
		SETDF(1.0f / F_1);
		NEXT;
	L_FP_ABS:
		SETD32(U32_1 & 0x7FFFFFFF);
		NEXT;
	L_FP_NEG:
		SETD32(U32_1 ^ 0x80000000);
		NEXT;
	L_FP_MAX:
		SETDF(vget_lane_f32(vmax_f32(vdup_n_f32(F_1), vdup_n_f32(F_2)), 0));
		NEXT;
	L_FP_MIN:
		SETDF(vget_lane_f32(vmin_f32(vdup_n_f32(F_1), vdup_n_f32(F_2)), 0));
		NEXT;
	L_FP_CMP:
	{
		float a = F_1, b = F_2;
		bool r = false;
		switch(i->cc)
		{
		case CONDITION_EQ:
			r = (a == b);
			break;
		case CONDITION_NE:
			r = (a != b);
			break;
		case CONDITION_BL:
			r = (a < b);
			break;
		case CONDITION_BE:
			r = (a <= b);
			break;
		case CONDITION_AB:
			r = (a > b);
			break;
		case CONDITION_AE:
			r = (a >= b);
			break;
		}
		SETD32(r ? 1 : 0);
		NEXT;
	}
	L_FP_CLAMP:
	{
		int32 v = S32_1;
		if(v > 0x7F7FFFFF) v = 0x7F7FFFFF;
		uint32 u = static_cast<uint32>(v);
		if(u > 0xFF7FFFFF) u = 0xFF7FFFFF;
		SETD32(u);
		NEXT;
	}
	L_FP_TOINT:
		SETD32(FpToInt(F_1));
		NEXT;
	L_FP_TOSINGLE:
		SETDF(static_cast<float>(S32_1));
		NEXT;
	L_FP_SETRM:
	{
		//Written straight to FPCR, like the AArch64 backend does
		uint64 fpcr = __builtin_arm_rsr64("FPCR");
		fpcr = (fpcr & ~(3ULL << 22)) | (static_cast<uint64>(i->cc) << 22);
		__builtin_arm_wsr64("FPCR", fpcr);
		NEXT;
	}

	L_MD_MOV_MASKED:
		SETDV(vreinterpretq_u8_u32(Blend(VU32(V8_1), VU32(V8_2), i->cc)));
		NEXT;
	L_MD_LOAD_MASKED:
	{
		auto mem = vld1q_u8(reinterpret_cast<uint8*>(U64_1) + U32_2);
		SETDV(vreinterpretq_u8_u32(Blend(VU32(V8_3), VU32(mem), i->cc)));
		NEXT;
	}
	L_MD_STORE_MASKED:
	{
		auto addr = reinterpret_cast<uint8*>(U64_1) + U32_2;
		auto mem = vld1q_u8(addr);
		vst1q_u8(addr, vreinterpretq_u8_u32(Blend(VU32(mem), VU32(V8_3), i->cc)));
		NEXT;
	}

#define MD3(name, expr) \
	L_##name:           \
	{                   \
		auto a = V8_1;  \
		auto b = V8_2;  \
		(void)a;        \
		(void)b;        \
		SETDV(expr);    \
		NEXT;           \
	}
#define MD2(name, expr) \
	L_##name:           \
	{                   \
		auto a = V8_1;  \
		SETDV(expr);    \
		NEXT;           \
	}
#define R8_16(x) vreinterpretq_u8_u16(x)
#define R8_32(x) vreinterpretq_u8_u32(x)
#define R8_S8(x) vreinterpretq_u8_s8(x)
#define R8_S16(x) vreinterpretq_u8_s16(x)
#define R8_S32(x) vreinterpretq_u8_s32(x)
#define R8_F(x) vreinterpretq_u8_f32(x)

		MD3(MD_ADD_B, vaddq_u8(a, b))
		MD3(MD_ADD_H, R8_16(vaddq_u16(VU16(a), VU16(b))))
		MD3(MD_ADD_W, R8_32(vaddq_u32(VU32(a), VU32(b))))
		MD3(MD_ADDSS_B, R8_S8(vqaddq_s8(VS8(a), VS8(b))))
		MD3(MD_ADDSS_H, R8_S16(vqaddq_s16(VS16(a), VS16(b))))
		MD3(MD_ADDSS_W, R8_S32(vqaddq_s32(VS32(a), VS32(b))))
		MD3(MD_ADDUS_B, vqaddq_u8(a, b))
		MD3(MD_ADDUS_H, R8_16(vqaddq_u16(VU16(a), VU16(b))))
		MD3(MD_ADDUS_W, R8_32(vqaddq_u32(VU32(a), VU32(b))))
		MD3(MD_SUB_B, vsubq_u8(a, b))
		MD3(MD_SUB_H, R8_16(vsubq_u16(VU16(a), VU16(b))))
		MD3(MD_SUB_W, R8_32(vsubq_u32(VU32(a), VU32(b))))
		MD3(MD_SUBSS_B, R8_S8(vqsubq_s8(VS8(a), VS8(b))))
		MD3(MD_SUBSS_H, R8_S16(vqsubq_s16(VS16(a), VS16(b))))
		MD3(MD_SUBSS_W, R8_S32(vqsubq_s32(VS32(a), VS32(b))))
		MD3(MD_SUBUS_B, vqsubq_u8(a, b))
		MD3(MD_SUBUS_H, R8_16(vqsubq_u16(VU16(a), VU16(b))))
		MD3(MD_SUBUS_W, R8_32(vqsubq_u32(VU32(a), VU32(b))))
		MD2(MD_CLAMP_S, R8_32(vminq_u32(vreinterpretq_u32_s32(vminq_s32(VS32(a), vdupq_n_s32(0x7F7FFFFF))), vdupq_n_u32(0xFF7FFFFF))))
		MD3(MD_CMPEQ_B, vceqq_u8(a, b))
		MD3(MD_CMPEQ_H, R8_16(vceqq_u16(VU16(a), VU16(b))))
		MD3(MD_CMPEQ_W, R8_32(vceqq_u32(VU32(a), VU32(b))))
		MD3(MD_CMPGT_B, vcgtq_s8(VS8(a), VS8(b)))
		MD3(MD_CMPGT_H, R8_16(vcgtq_s16(VS16(a), VS16(b))))
		MD3(MD_CMPGT_W, R8_32(vcgtq_s32(VS32(a), VS32(b))))
		MD3(MD_MIN_H, R8_S16(vminq_s16(VS16(a), VS16(b))))
		MD3(MD_MIN_W, R8_S32(vminq_s32(VS32(a), VS32(b))))
		MD3(MD_MAX_H, R8_S16(vmaxq_s16(VS16(a), VS16(b))))
		MD3(MD_MAX_W, R8_S32(vmaxq_s32(VS32(a), VS32(b))))
		MD3(MD_AND, vandq_u8(a, b))
		MD3(MD_OR, vorrq_u8(a, b))
		MD3(MD_XOR, veorq_u8(a, b))
		MD2(MD_NOT, vmvnq_u8(a))
		MD3(MD_BITSELECT, vbslq_u8(V8_3, a, b))
		MD2(MD_SRLH, R8_16(vshlq_u16(VU16(a), vdupq_n_s16(-static_cast<int16>(U32_2 & 15)))))
		MD2(MD_SRAH, R8_S16(vshlq_s16(VS16(a), vdupq_n_s16(-static_cast<int16>(U32_2 & 15)))))
		MD2(MD_SLLH, R8_16(vshlq_u16(VU16(a), vdupq_n_s16(static_cast<int16>(U32_2 & 15)))))
		MD2(MD_SRLW, R8_32(vshlq_u32(VU32(a), vdupq_n_s32(-static_cast<int32>(U32_2 & 31)))))
		MD2(MD_SRAW, R8_S32(vshlq_s32(VS32(a), vdupq_n_s32(-static_cast<int32>(U32_2 & 31)))))
		MD2(MD_SLLW, R8_32(vshlq_u32(VU32(a), vdupq_n_s32(static_cast<int32>(U32_2 & 31)))))
		MD2(MD_TOINT, R8_S32(vcvtq_s32_f32(VF(a))))
		MD2(MD_TOSINGLE, R8_F(vcvtq_f32_s32(VS32(a))))
		MD3(MD_UNPACK_LOWER_BH, vzip1q_u8(b, a))
		MD3(MD_UNPACK_LOWER_HW, R8_16(vzip1q_u16(VU16(b), VU16(a))))
		MD3(MD_UNPACK_LOWER_WD, R8_32(vzip1q_u32(VU32(b), VU32(a))))
		MD3(MD_UNPACK_UPPER_BH, vzip2q_u8(b, a))
		MD3(MD_UNPACK_UPPER_HW, R8_16(vzip2q_u16(VU16(b), VU16(a))))
		MD3(MD_UNPACK_UPPER_WD, R8_32(vzip2q_u32(VU32(b), VU32(a))))
		MD3(MD_PACK_HB, vcombine_u8(vmovn_u16(VU16(b)), vmovn_u16(VU16(a))))
		MD3(MD_PACK_WH, R8_16(vcombine_u16(vmovn_u32(VU32(b)), vmovn_u32(VU32(a)))))
		MD3(MD_ADD_S, R8_F(vaddq_f32(VF(a), VF(b))))
		MD3(MD_SUB_S, R8_F(vsubq_f32(VF(a), VF(b))))
		MD3(MD_MUL_S, R8_F(vmulq_f32(VF(a), VF(b))))
		MD3(MD_DIV_S, R8_F(vdivq_f32(VF(a), VF(b))))
		MD2(MD_ABS_S, R8_F(vabsq_f32(VF(a))))
		MD2(MD_NEG_S, R8_F(vnegq_f32(VF(a))))
		MD3(MD_MIN_S, R8_F(vminq_f32(VF(a), VF(b))))
		MD3(MD_MAX_S, R8_F(vmaxq_f32(VF(a), VF(b))))
		MD3(MD_CMPLT_S, R8_32(vcgtq_f32(VF(b), VF(a))))
		MD3(MD_CMPGT_S, R8_32(vcgtq_f32(VF(a), VF(b))))

	L_MD_SRL256:
	{
		uint32 offset = (U32_2 & 0x7F) / 8;
		SETDV(vld1q_u8(P1 + offset));
		NEXT;
	}
	L_MD_MAKECLIP:
	{
		auto v = VF(V8_1);
		uint32 gt[4], lt[4];
		vst1q_u32(gt, vcgtq_f32(v, VF(V8_2)));
		vst1q_u32(lt, vcgtq_f32(VF(V8_3), v));
		uint32 r = 0;
		for(unsigned int k = 0; k < 3; k++)
		{
			r |= (gt[k] & 1) << (k * 2);
			r |= (lt[k] & 1) << (k * 2 + 1);
		}
		SETD32(r);
		NEXT;
	}
	L_MD_MAKESZ:
	{
		auto v = V8_1;
		uint32 sign[4], zero[4];
		vst1q_u32(sign, vcltzq_s32(VS32(v)));
		vst1q_u32(zero, vceqzq_f32(VF(v)));
		uint32 r = 0;
		for(unsigned int k = 0; k < 4; k++)
		{
			r |= (sign[k] & 1) << (7 - k);
			r |= (zero[k] & 1) << (3 - k);
		}
		SETD32(r);
		NEXT;
	}
	L_MD_EXPAND32:
		SETDV(R8_32(vdupq_n_u32(U32_1)));
		NEXT;
	L_MD_EXPANDLANE:
		SETDV(R8_32(vdupq_n_u32(rd<uint32>(P1 + (i->cc * 4)))));
		NEXT;

	L_PARAM_CTX:
		params[paramCount++] = reinterpret_cast<uint64>(ctx);
		NEXT;
	L_PARAM32:
		params[paramCount++] = U32_1;
		NEXT;
	L_PARAM64:
		params[paramCount++] = U64_1;
		NEXT;
	L_PARAM_ADDR:
		params[paramCount++] = reinterpret_cast<uint64>(P1);
		NEXT;
	L_CALL:
	{
		auto fct = reinterpret_cast<GenericFct>(U64_1);
		const uint64* top = params + paramCount - 1;
		paramCount -= i->cc;
		rv = fct(top[0], top[-1], top[-2], top[-3], top[-4], top[-5], top[-6], top[-7]);
		NEXT;
	}
	L_RETVAL32:
		SETD32(rv.lo);
		NEXT;
	L_RETVAL64:
		SETD64(rv.lo);
		NEXT;
	L_RETVAL128:
		wr<uint64>(PD, rv.lo);
		wr<uint64>(PD + 8, rv.hi);
		NEXT;

	L_EXTJMP:
	{
		//The target is either another bytecode block (block linking) or a native function.
		auto target = reinterpret_cast<const uint8*>(U64_1);
		if(rd<uint64>(target) == INTERP_MAGIC)
		{
			return target;
		}
		reinterpret_cast<void (*)(void*)>(const_cast<uint8*>(target))(ctx);
		return nullptr;
	}
	}

	struct OPERAND
	{
		uint8 base = BASE_POOL;
		uint32 offset = 0;
	};

	enum SYMCLASS
	{
		CLASS_NONE,
		CLASS_CTX,
		CLASS_32,
		CLASS_FP,
		CLASS_REF,
		CLASS_64,
		CLASS_128,
		CLASS_256,
	};

	SYMCLASS GetClass(const SymbolRefPtr& ref)
	{
		if(!ref) return CLASS_NONE;
		switch(ref->GetSymbol()->m_type)
		{
		case SYM_CONTEXT:
			return CLASS_CTX;
		case SYM_CONSTANT:
		case SYM_RELATIVE:
		case SYM_TEMPORARY:
			return CLASS_32;
		case SYM_FP_RELATIVE32:
		case SYM_FP_TEMPORARY32:
			return CLASS_FP;
		case SYM_CONSTANTPTR:
		case SYM_REL_REFERENCE:
		case SYM_TMP_REFERENCE:
			return CLASS_REF;
		case SYM_RELATIVE64:
		case SYM_TEMPORARY64:
		case SYM_CONSTANT64:
			return CLASS_64;
		case SYM_RELATIVE128:
		case SYM_TEMPORARY128:
			return CLASS_128;
		case SYM_TEMPORARY256:
			return CLASS_256;
		default:
			throw std::runtime_error("Interp: register symbols are not supported.");
		}
	}
}

void Jitter::InterpRun(const void* code, void* context)
{
	auto current = static_cast<const uint8*>(code);
	do
	{
		current = RunOne(current, static_cast<uint8*>(context));
	} while(current != nullptr);
}

void CCodeGen_Interp::SetStream(Framework::CStream* stream)
{
	m_stream = stream;
}

void CCodeGen_Interp::RegisterExternalSymbols(CObjectFile*) const
{
}

unsigned int CCodeGen_Interp::GetAvailableRegisterCount() const
{
	return 0;
}

unsigned int CCodeGen_Interp::GetAvailableMdRegisterCount() const
{
	return 0;
}

bool CCodeGen_Interp::Has128BitsCallOperands() const
{
	return true;
}

bool CCodeGen_Interp::CanHold128BitsReturnValueInRegisters() const
{
	return true;
}

bool CCodeGen_Interp::SupportsExternalJumps() const
{
	return true;
}

bool CCodeGen_Interp::SupportsCmpSelect() const
{
	return false;
}

uint32 CCodeGen_Interp::GetPointerSize() const
{
	return 8;
}

void CCodeGen_Interp::GenerateCode(const StatementList& statements, unsigned int stackSize)
{
	std::vector<INSN> insns;
	std::vector<uint64> pool;
	std::map<uint32, uint32> labels;
	std::vector<std::pair<size_t, uint32>> labelRefs;
	//(pool index, target symbol) of dynamic jumps, reported once final offsets are known
	std::vector<std::pair<size_t, uintptr_t>> dynamicJumps;

	insns.reserve(statements.size() + 1);

	const auto addConstant =
	    [&](uint64 value) {
		    pool.push_back(value);
		    OPERAND operand;
		    operand.base = BASE_POOL;
		    operand.offset = static_cast<uint32>((pool.size() - 1) * 8);
		    return operand;
	    };

	const auto encode =
	    [&](const SymbolRefPtr& ref) {
		    OPERAND operand;
		    if(!ref) return operand;
		    auto symbol = ref->GetSymbol().get();
		    switch(symbol->m_type)
		    {
		    case SYM_CONSTANT:
			    return addConstant(symbol->m_valueLow);
		    case SYM_CONSTANT64:
			    return addConstant(symbol->GetConstant64());
		    case SYM_CONSTANTPTR:
			    return addConstant(symbol->GetConstantPtr());
		    case SYM_RELATIVE:
		    case SYM_REL_REFERENCE:
		    case SYM_RELATIVE64:
		    case SYM_RELATIVE128:
		    case SYM_FP_RELATIVE32:
			    operand.base = BASE_CTX;
			    operand.offset = symbol->m_valueLow;
			    return operand;
		    case SYM_TEMPORARY:
		    case SYM_TMP_REFERENCE:
		    case SYM_TEMPORARY64:
		    case SYM_TEMPORARY128:
		    case SYM_TEMPORARY256:
		    case SYM_FP_TEMPORARY32:
			    operand.base = BASE_FRAME;
			    operand.offset = symbol->m_stackLocation;
			    return operand;
		    case SYM_CONTEXT:
			    return operand;
		    default:
			    throw std::runtime_error("Interp: unsupported symbol type.");
		    }
	    };

	const auto fail =
	    [](const STATEMENT& statement) {
		    throw std::runtime_error("Interp: no lowering for statement op " + std::to_string(statement.op) + ".");
	    };

	for(const auto& statement : statements)
	{
		if(statement.op == OP_LABEL)
		{
			labels[statement.jmpBlock] = static_cast<uint32>(insns.size());
			continue;
		}
		if(statement.op == OP_NOP) continue;

		INSN insn = {};
		auto dstClass = GetClass(statement.dst);
		auto src1Class = GetClass(statement.src1);
		auto src2Class = GetClass(statement.src2);
		auto src3Class = GetClass(statement.src3);

		auto dst = statement.dst;
		auto src1 = statement.src1;
		auto src2 = statement.src2;
		auto src3 = statement.src3;
		bool zeroSrc2 = false;

		const auto simple = [&](IOP op) { insn.op = op; };

		switch(statement.op)
		{
		case OP_MOV:
			if(dstClass == CLASS_128)
				simple(I_MOV128);
			else if((dstClass == CLASS_64) || (dstClass == CLASS_REF))
				simple(I_MOV64);
			else
				simple(I_MOV32);
			break;
		case OP_FP_LDCST:
			simple(I_MOV32);
			break;
		case OP_ADD:
			simple(I_ADD);
			break;
		case OP_SUB:
			simple(I_SUB);
			break;
		case OP_AND:
			simple(I_AND);
			break;
		case OP_OR:
			simple(I_OR);
			break;
		case OP_XOR:
			simple(I_XOR);
			break;
		case OP_NOT:
			simple(I_NOT);
			break;
		case OP_LZC:
			simple(I_LZC);
			break;
		case OP_SRA:
			simple(I_SRA);
			break;
		case OP_SRL:
			simple(I_SRL);
			break;
		case OP_SLL:
			simple(I_SLL);
			break;
		case OP_CMP:
			if((statement.jmpCondition < CONDITION_EQ) || (statement.jmpCondition > CONDITION_GE)) fail(statement);
			insn.op = static_cast<uint16>(I_CMP_EQ + (statement.jmpCondition - CONDITION_EQ));
			break;
		case OP_CONDJMP:
			if((statement.jmpCondition < CONDITION_EQ) || (statement.jmpCondition > CONDITION_GE)) fail(statement);
			if((src1Class == CLASS_REF) || (src1Class == CLASS_64))
			{
				insn.op = I_CJ64;
				insn.cc = static_cast<uint8>(statement.jmpCondition);
			}
			else
			{
				insn.op = static_cast<uint16>(I_CJ_EQ + (statement.jmpCondition - CONDITION_EQ));
			}
			labelRefs.push_back(std::make_pair(insns.size(), statement.jmpBlock));
			break;
		case OP_JMP:
			simple(I_JMP);
			labelRefs.push_back(std::make_pair(insns.size(), statement.jmpBlock));
			break;
		case OP_SELECT:
			simple(I_SELECT);
			break;
		case OP_MUL:
			simple(I_MUL);
			break;
		case OP_MULS:
			simple(I_MULS);
			break;
		case OP_DIV:
			simple(I_DIV);
			break;
		case OP_DIVS:
			simple(I_DIVS);
			break;
		case OP_RELTOREF:
			simple(I_RELTOREF);
			break;
		case OP_ADDREF:
			simple(I_ADDREF);
			break;
		case OP_ISREFNULL:
			simple(I_ISREFNULL);
			break;
		case OP_LOADFROMREF:
		case OP_LOAD8FROMREF:
		case OP_LOAD16FROMREF:
			if(statement.op == OP_LOAD8FROMREF)
				simple(I_LOAD8);
			else if(statement.op == OP_LOAD16FROMREF)
				simple(I_LOAD16);
			else if(dstClass == CLASS_128)
				simple(I_LOAD128);
			else if((dstClass == CLASS_64) || (dstClass == CLASS_REF))
				simple(I_LOAD64);
			else
				simple(I_LOAD32);
			if(src2)
			{
				insn.cc = static_cast<uint8>(statement.jmpCondition);
			}
			else
			{
				zeroSrc2 = true;
				insn.cc = 1;
			}
			break;
		case OP_STOREATREF:
		case OP_STORE8ATREF:
		case OP_STORE16ATREF:
		{
			if(src3)
			{
				insn.cc = static_cast<uint8>(statement.jmpCondition);
			}
			else
			{
				//(ref, value) form: move the value to src3 and use a zero index
				src3 = src2;
				src3Class = src2Class;
				src2.reset();
				zeroSrc2 = true;
				insn.cc = 1;
			}
			if(statement.op == OP_STORE8ATREF)
				simple(I_STORE8);
			else if(statement.op == OP_STORE16ATREF)
				simple(I_STORE16);
			else if(src3Class == CLASS_128)
				simple(I_STORE128);
			else if((src3Class == CLASS_64) || (src3Class == CLASS_REF))
				simple(I_STORE64);
			else
				simple(I_STORE32);
		}
		break;
		case OP_ADD64:
			simple(I_ADD64);
			break;
		case OP_SUB64:
			simple(I_SUB64);
			break;
		case OP_AND64:
			simple(I_AND64);
			break;
		case OP_CMP64:
			simple(I_CMP64);
			insn.cc = static_cast<uint8>(statement.jmpCondition);
			break;
		case OP_MERGETO64:
			simple(I_MERGETO64);
			break;
		case OP_EXTLOW64:
			simple(I_EXTLOW64);
			break;
		case OP_EXTHIGH64:
			simple(I_EXTHIGH64);
			break;
		case OP_SRA64:
			simple(I_SRA64);
			break;
		case OP_SRL64:
			simple(I_SRL64);
			break;
		case OP_SLL64:
			simple(I_SLL64);
			break;
		case OP_MERGETO256:
			simple(I_MERGETO256);
			break;
		case OP_FP_ADD_S:
			simple(I_FP_ADD);
			break;
		case OP_FP_SUB_S:
			simple(I_FP_SUB);
			break;
		case OP_FP_MUL_S:
			simple(I_FP_MUL);
			break;
		case OP_FP_DIV_S:
			simple(I_FP_DIV);
			break;
		case OP_FP_SQRT_S:
			simple(I_FP_SQRT);
			break;
		case OP_FP_RSQRT_S:
			simple(I_FP_RSQRT);
			break;
		case OP_FP_RCPL_S:
			simple(I_FP_RCPL);
			break;
		case OP_FP_ABS_S:
			simple(I_FP_ABS);
			break;
		case OP_FP_NEG_S:
			simple(I_FP_NEG);
			break;
		case OP_FP_MAX_S:
			simple(I_FP_MAX);
			break;
		case OP_FP_MIN_S:
			simple(I_FP_MIN);
			break;
		case OP_FP_CMP_S:
			simple(I_FP_CMP);
			insn.cc = static_cast<uint8>(statement.jmpCondition);
			break;
		case OP_FP_CLAMP_S:
			simple(I_FP_CLAMP);
			break;
		case OP_FP_TOINT32_TRUNC_S:
			simple(I_FP_TOINT);
			break;
		case OP_FP_TOSINGLE_I32:
			simple(I_FP_TOSINGLE);
			break;
		case OP_FP_SETROUNDINGMODE:
		{
			simple(I_FP_SETRM);
			//FPCR RMode encoding
			switch(src1->GetSymbol()->m_valueLow)
			{
			case CJitter::ROUND_NEAREST:
				insn.cc = 0;
				break;
			case CJitter::ROUND_PLUSINFINITY:
				insn.cc = 1;
				break;
			case CJitter::ROUND_MINUSINFINITY:
				insn.cc = 2;
				break;
			case CJitter::ROUND_TRUNCATE:
				insn.cc = 3;
				break;
			default:
				fail(statement);
				break;
			}
			src1.reset();
		}
		break;
		case OP_MD_MOV_MASKED:
			simple(I_MD_MOV_MASKED);
			insn.cc = static_cast<uint8>(statement.jmpCondition);
			break;
		case OP_MD_LOADFROMREF_MASKED:
			simple(I_MD_LOAD_MASKED);
			insn.cc = static_cast<uint8>(statement.jmpCondition);
			break;
		case OP_MD_STOREATREF_MASKED:
			simple(I_MD_STORE_MASKED);
			insn.cc = static_cast<uint8>(statement.jmpCondition);
			break;
#define MDCASE(n)       \
	case OP_##n:        \
		simple(I_##n);  \
		break;
			MDCASE(MD_ADD_B)
			MDCASE(MD_ADD_H)
			MDCASE(MD_ADD_W)
			MDCASE(MD_ADDSS_B)
			MDCASE(MD_ADDSS_H)
			MDCASE(MD_ADDSS_W)
			MDCASE(MD_ADDUS_B)
			MDCASE(MD_ADDUS_H)
			MDCASE(MD_ADDUS_W)
			MDCASE(MD_SUB_B)
			MDCASE(MD_SUB_H)
			MDCASE(MD_SUB_W)
			MDCASE(MD_SUBSS_B)
			MDCASE(MD_SUBSS_H)
			MDCASE(MD_SUBSS_W)
			MDCASE(MD_SUBUS_B)
			MDCASE(MD_SUBUS_H)
			MDCASE(MD_SUBUS_W)
			MDCASE(MD_CLAMP_S)
			MDCASE(MD_CMPEQ_B)
			MDCASE(MD_CMPEQ_H)
			MDCASE(MD_CMPEQ_W)
			MDCASE(MD_CMPGT_B)
			MDCASE(MD_CMPGT_H)
			MDCASE(MD_CMPGT_W)
			MDCASE(MD_MIN_H)
			MDCASE(MD_MIN_W)
			MDCASE(MD_MAX_H)
			MDCASE(MD_MAX_W)
			MDCASE(MD_AND)
			MDCASE(MD_BITSELECT)
			MDCASE(MD_OR)
			MDCASE(MD_XOR)
			MDCASE(MD_NOT)
			MDCASE(MD_SRLH)
			MDCASE(MD_SRAH)
			MDCASE(MD_SLLH)
			MDCASE(MD_SRLW)
			MDCASE(MD_SRAW)
			MDCASE(MD_SLLW)
			MDCASE(MD_SRL256)
			MDCASE(MD_MAKECLIP)
			MDCASE(MD_MAKESZ)
			MDCASE(MD_UNPACK_LOWER_BH)
			MDCASE(MD_UNPACK_LOWER_HW)
			MDCASE(MD_UNPACK_LOWER_WD)
			MDCASE(MD_UNPACK_UPPER_BH)
			MDCASE(MD_UNPACK_UPPER_HW)
			MDCASE(MD_UNPACK_UPPER_WD)
			MDCASE(MD_PACK_HB)
			MDCASE(MD_PACK_WH)
			MDCASE(MD_ADD_S)
			MDCASE(MD_SUB_S)
			MDCASE(MD_MUL_S)
			MDCASE(MD_DIV_S)
			MDCASE(MD_ABS_S)
			MDCASE(MD_NEG_S)
			MDCASE(MD_MIN_S)
			MDCASE(MD_MAX_S)
			MDCASE(MD_CMPLT_S)
			MDCASE(MD_CMPGT_S)
#undef MDCASE
		case OP_MD_TOINT32_TRUNC_S:
			simple(I_MD_TOINT);
			break;
		case OP_MD_TOSINGLE_I32:
			simple(I_MD_TOSINGLE);
			break;
		case OP_MD_EXPAND_W:
			if(src1Class == CLASS_128)
			{
				simple(I_MD_EXPANDLANE);
				insn.cc = static_cast<uint8>(src2->GetSymbol()->m_valueLow & 3);
				src2.reset();
			}
			else
			{
				simple(I_MD_EXPAND32);
			}
			break;
		case OP_PARAM:
		case OP_PARAM_RET:
			switch(src1Class)
			{
			case CLASS_CTX:
				simple(I_PARAM_CTX);
				break;
			case CLASS_32:
			case CLASS_FP:
				simple(I_PARAM32);
				break;
			case CLASS_64:
			case CLASS_REF:
				simple(I_PARAM64);
				break;
			case CLASS_128:
				simple(I_PARAM_ADDR);
				break;
			default:
				fail(statement);
				break;
			}
			break;
		case OP_CALL:
			simple(I_CALL);
			if(src2->GetSymbol()->m_valueLow > 8) fail(statement);
			insn.cc = static_cast<uint8>(src2->GetSymbol()->m_valueLow);
			src2.reset();
			break;
		case OP_RETVAL:
			if(dstClass == CLASS_128)
				simple(I_RETVAL128);
			else if((dstClass == CLASS_64) || (dstClass == CLASS_REF))
				simple(I_RETVAL64);
			else
				simple(I_RETVAL32);
			break;
		case OP_EXTERNJMP:
			simple(I_EXTJMP);
			break;
		case OP_EXTERNJMP_DYN:
			simple(I_EXTJMP);
			dynamicJumps.push_back(std::make_pair(pool.size(), src1->GetSymbol()->GetConstantPtr()));
			break;
		case OP_BREAK:
			simple(I_BREAK);
			break;
		default:
			fail(statement);
			break;
		}

		{
			auto operand = encode(dst);
			insn.bd = operand.base;
			insn.od = operand.offset;
		}
		{
			auto operand = encode(src1);
			insn.b1 = operand.base;
			insn.o1 = operand.offset;
		}
		{
			auto operand = zeroSrc2 ? addConstant(0) : encode(src2);
			insn.b2 = operand.base;
			insn.o2 = operand.offset;
		}
		{
			auto operand = encode(src3);
			insn.b3 = operand.base;
			insn.o3 = operand.offset;
		}
		insns.push_back(insn);
	}

	{
		INSN insn = {};
		insn.op = I_RET;
		insns.push_back(insn);
	}

	for(const auto& labelRef : labelRefs)
	{
		auto labelIterator = labels.find(labelRef.second);
		if(labelIterator == std::end(labels))
		{
			throw std::runtime_error("Interp: jump to an unknown label.");
		}
		insns[labelRef.first].jmp = labelIterator->second;
	}

	HEADER header = {};
	header.magic = INTERP_MAGIC;
	header.stackSize = (stackSize + 0x1F) & ~0x1F;
	header.poolOffset = static_cast<uint32>(sizeof(HEADER) + (insns.size() * sizeof(INSN)));

	auto streamBase = static_cast<uint32>(m_stream->GetLength());
	if(m_externalSymbolReferencedHandler)
	{
		for(const auto& dynamicJump : dynamicJumps)
		{
			auto position = streamBase + header.poolOffset + static_cast<uint32>(dynamicJump.first * 8);
			m_externalSymbolReferencedHandler(dynamicJump.second, position, CCodeGen::SYMBOL_REF_TYPE::NATIVE_POINTER);
		}
	}

	m_stream->Write(&header, sizeof(header));
	m_stream->Write(insns.data(), insns.size() * sizeof(INSN));
	if(!pool.empty())
	{
		m_stream->Write(pool.data(), pool.size() * sizeof(uint64));
	}
}
