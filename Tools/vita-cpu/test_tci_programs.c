// SPDX-License-Identifier: GPL-3.0-or-later
// Run this against each interpreter and compare the output byte for byte.
#include <inttypes.h>
#include <stdio.h>
#include <unicorn/unicorn.h>

enum { code = 0x10000, data = 0x20000, instructions = 96, words = 32 };

static uint32_t random_word(uint32_t *seed)
{
    *seed ^= *seed << 13;
    *seed ^= *seed >> 17;
    *seed ^= *seed << 5;
    return *seed;
}

static uint32_t arm_op(uint32_t n, unsigned remaining)
{
    unsigned dst = (n >> 3) & 3, lhs = (n >> 5) & 3, rhs = (n >> 7) & 3;
    unsigned offset = (n >> 12) & (words - 1);
    if (n & 8) {
        // Keep integer and floating-point values live across Cortex-A9 helper calls.
        unsigned d = (n >> 8) & 7, a = (n >> 11) & 7, b = (n >> 14) & 7;
        unsigned vd = (d & 1) << 22 | (d >> 1) << 12;
        unsigned vn = (a & 1) << 7 | (a >> 1) << 16;
        unsigned vm = (b & 1) << 5 | (b >> 1);
        switch (n & 7) {
        case 0: case 1: return 0xee300a00 | vd | vn | vm; // vadd.f32
        case 2: return 0xee300a40 | vd | vn | vm; // vsub.f32
        case 3: return 0xee200a00 | vd | vn | vm; // vmul.f32
        case 4: return 0xeeb40a40 | vd | vm; // vcmp.f32
        case 5: return 0xeef1fa10; // vmrs APSR_nzcv, FPSCR
        case 6: return 0xee100a10 | vn | dst << 12; // vmov Rt, Sn
        default: return 0xee000a10 | vn | dst << 12; // vmov Sn, Rt
        }
    }
    switch (n & 7) {
    case 0: return 0xe5940000 | dst << 12 | offset * 4; // ldr
    case 1: return 0xe5840000 | dst << 12 | offset * 4; // str
    case 2: return 0xe0900000 | lhs << 16 | dst << 12 | rhs; // adds
    case 3: return 0xe0300060 | lhs << 16 | dst << 12 | rhs | ((n >> 12) & 31) << 7; // eors, ror
    case 4: return 0xe2500000 | lhs << 16 | dst << 12 | (n >> 24); // subs
    case 5: return 0x02800000 | lhs << 16 | dst << 12 | (n >> 24); // addeq
    case 6: return 0xe0100000 | lhs << 16 | dst << 12 | rhs; // ands
    default: return remaining >= 2 ? 0x1a000000 : 0xe1a00000; // bne over one instruction
    }
}

static uint16_t thumb_op(uint32_t n, unsigned remaining)
{
    unsigned dst = (n >> 3) & 3, lhs = (n >> 5) & 3, rhs = (n >> 7) & 3;
    unsigned offset = (n >> 12) & (words - 1);
    switch (n & 7) {
    case 0: return 0x6820 | offset << 6 | dst; // ldr
    case 1: return 0x6020 | offset << 6 | dst; // str
    case 2: return 0x1800 | rhs << 6 | lhs << 3 | dst; // adds
    case 3: return 0x4040 | rhs << 3 | dst; // eors
    case 4: return 0x3800 | dst << 8 | (n >> 24); // subs
    case 5: return ((n >> 12) & 31) << 6 | lhs << 3 | dst; // lsls
    case 6: return 0x4000 | rhs << 3 | dst; // ands
    default: return remaining >= 2 ? 0xd100 : 0xbf00; // bne over one instruction
    }
}

static int programs(bool thumb, FILE *states)
{
    uint32_t seed = 0x529dca7b, base = data;
    uc_engine *cpu = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu) != UC_ERR_OK) return 0;
    uint32_t cpacr = 0x00f00000, fpexc = 0x40000000;
    int ok = uc_ctl_set_cpu_model(cpu, UC_CPU_ARM_CORTEX_A9) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_C1_C0_2, &cpacr) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_FPEXC, &fpexc) == UC_ERR_OK &&
             uc_mem_map(cpu, code, 4096, UC_PROT_READ | UC_PROT_EXEC) == UC_ERR_OK &&
             uc_mem_map(cpu, data, 4096, UC_PROT_READ | UC_PROT_WRITE) == UC_ERR_OK;
    for (unsigned trial = 0; ok && trial < 2048; ++trial) {
        uint32_t arm[instructions], ram[words], regs[5], fp[8], pc;
        uint16_t compact[instructions];
        for (unsigned i = 0; i < instructions; ++i) {
            uint32_t n = random_word(&seed);
            compact[i] = thumb_op(n, instructions - i);
            arm[i] = arm_op(n, instructions - i);
        }
        for (unsigned i = 0; i < words; ++i) ram[i] = random_word(&seed);
        uint32_t cpsr = (random_word(&seed) & 0xf0000000u) | 0x10;
        uint32_t fpscr = random_word(&seed) & 0x03c00000u;
        size_t length = thumb ? sizeof(compact) : sizeof(arm);
        ok = uc_mem_write(cpu, code, thumb ? (const void *)compact : (const void *)arm, length) == UC_ERR_OK &&
             uc_ctl_remove_cache(cpu, code, code + length) == UC_ERR_OK &&
             uc_mem_write(cpu, data, ram, sizeof(ram)) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_CPSR, &cpsr) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_FPSCR, &fpscr) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_R4, &base) == UC_ERR_OK;
        for (unsigned i = 0; ok && i < 8; ++i) {
            fp[i] = random_word(&seed);
            ok = uc_reg_write(cpu, UC_ARM_REG_S0 + i, &fp[i]) == UC_ERR_OK;
        }
        for (unsigned i = 0; ok && i < 4; ++i) {
            regs[i] = random_word(&seed);
            ok = uc_reg_write(cpu, UC_ARM_REG_R0 + i, &regs[i]) == UC_ERR_OK;
        }
        ok = ok && uc_emu_start(cpu, code | (unsigned)thumb, code + length, 100000, 0) == UC_ERR_OK &&
             uc_reg_read(cpu, UC_ARM_REG_PC, &pc) == UC_ERR_OK && pc == code + length &&
             uc_reg_read(cpu, UC_ARM_REG_CPSR, &cpsr) == UC_ERR_OK &&
             uc_reg_read(cpu, UC_ARM_REG_FPSCR, &fpscr) == UC_ERR_OK &&
             uc_mem_read(cpu, data, ram, sizeof(ram)) == UC_ERR_OK;
        for (unsigned i = 0; ok && i < 5; ++i)
            ok = uc_reg_read(cpu, UC_ARM_REG_R0 + i, &regs[i]) == UC_ERR_OK;
        for (unsigned i = 0; ok && i < 8; ++i)
            ok = uc_reg_read(cpu, UC_ARM_REG_S0 + i, &fp[i]) == UC_ERR_OK;
        if (ok) {
            // Every output register, flag and memory word is part of the comparison.
            fprintf(states, "%u %u %08" PRIx32 " %08" PRIx32 " %08" PRIx32, thumb, trial, pc, cpsr, fpscr);
            for (unsigned i = 0; i < 5; ++i) fprintf(states, " %08" PRIx32, regs[i]);
            for (unsigned i = 0; i < 8; ++i) fprintf(states, " %08" PRIx32, fp[i]);
            for (unsigned i = 0; i < words; ++i) fprintf(states, " %08" PRIx32, ram[i]);
            fputc('\n', states);
        } else {
            fprintf(stderr, "%s program %u stopped early\n", thumb ? "Thumb" : "ARM", trial);
        }
    }
    uc_close(cpu);
    return ok;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "Usage: %s output-states-file\n", argv[0]);
        return 2;
    }
    FILE *states = fopen(argv[1], "wb");
    if (!states) { perror(argv[1]); return 1; }
    bool ok = programs(false, states) && programs(true, states) && !ferror(states);
    if (fclose(states) || !ok) return 1;
    puts("Recorded final state for 4096 ARM and Thumb programs");
    return 0;
}
