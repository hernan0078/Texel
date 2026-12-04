// Cortex-A9 workloads for the native iPhone interpreter comparison.
#include <stdio.h>
#include <stdint.h>
#include <time.h>
#include <unicorn/unicorn.h>

enum { code = 0x81000000u, data = 0x82000000u };

struct service {
    uint32_t number, pc;
    int calls;
    uc_err error;
};

static void supervisor_call(uc_engine *cpu, uint32_t interrupt, void *opaque)
{
    struct service *svc = opaque;
    uint32_t cpsr = 0, instruction = 0;
    svc->calls++;
    svc->error = uc_reg_read(cpu, UC_ARM_REG_PC, &svc->pc);
    if (!svc->error)
        svc->error = uc_reg_read(cpu, UC_ARM_REG_CPSR, &cpsr);
    unsigned size = cpsr & 0x20 ? 2 : 4;
    if (!svc->error)
        svc->error = uc_mem_read(cpu, svc->pc - size, &instruction, size);
    if (interrupt != 2)
        svc->error = UC_ERR_EXCEPTION;
    svc->number = instruction & (size == 2 ? 0xff : 0xffffff);
    uc_emu_stop(cpu);
}

// Each framework exports only this function, keeping the two engines independent.
__attribute__((visibility("default")))
double vita_workload(int thumb, uint32_t iterations, char *failure, size_t capacity)
{
    // add, eor with rotate, add, subs, bne, svc
    static const uint32_t arm_loop[] = {0xe2811007, 0xe02113e1, 0xe0833001,
                                        0xe2500001, 0x1afffffa, 0xef00005a};
    // ldr, adds, str, adds, subs, bne, svc
    static const uint16_t thumb_loop[] = {0x6813, 0x185b, 0x6013, 0x3103, 0x3801, 0xd1f9, 0xdf3c};
    // mov r3, #1; ldr r3, [r2] -- the fault must restore PC to the load.
    static const uint32_t fault_code[] = {0xe3a03001, 0xe5923000};
    // Thumb-2 MOVW/MOVT, 1.0f + 2.0f in VFP, and a NEON integer vector add.
    static const uint16_t vector_code[] = {
        0xf245, 0x6078, 0xf2c1, 0x2034, 0xeeb7, 0x0a00, 0xeef0, 0x0a00,
        0xee30, 0x1a20, 0xee11, 0x1a10, 0xef80, 0x4051, 0xef24, 0x4844,
        0xee14, 0x3a10, 0xdf3c
    };
    // Preserve the comparison flags across the ARM and both Thumb YIELD encodings.
    static const uint32_t arm_yield[] = {0xe3a00001, 0xe3500001, 0xe320f001, 0x02800001, 0xef00005a};
    static const uint16_t thumb_yield[] = {0x2001, 0x2801, 0xbf10, 0xf3af, 0x8001, 0xd100, 0x3001, 0xdf3c};
    const unsigned size = thumb ? sizeof(thumb_loop) : sizeof(arm_loop);
    const void *program = thumb ? (const void *)thumb_loop : (const void *)arm_loop;
    struct service svc = {0};
    uc_engine *cpu = NULL;
    uc_hook hook;
    uc_err err;
    double rate = -1;
    uint32_t count = iterations, sum = 0, value = 1, address = data;
    uint32_t actual_sum, actual_value, word;
    struct timespec begin, end;

#define CHECK(call) do { \
    err = (call); \
    if (err != UC_ERR_OK) { snprintf(failure, capacity, "%s: %s", #call, uc_strerror(err)); goto done; } \
} while (0)
    CHECK(uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu));
    CHECK(uc_ctl_set_cpu_model(cpu, UC_CPU_ARM_CORTEX_A9));
    CHECK(uc_ctl_set_tcg_buffer_size(cpu, 8u * 1024 * 1024));
    CHECK(uc_mem_map(cpu, code, 4096, UC_PROT_READ | UC_PROT_EXEC));
    CHECK(uc_mem_map(cpu, data, 4096, UC_PROT_READ | UC_PROT_WRITE));
    CHECK(uc_mem_write(cpu, code, program, size));
    CHECK(uc_hook_add(cpu, &hook, UC_HOOK_INTR, (void *)supervisor_call, &svc, 1, 0));
    CHECK(uc_reg_write(cpu, UC_ARM_REG_R0, &count));
    CHECK(uc_reg_write(cpu, UC_ARM_REG_R1, &value));
    CHECK(uc_reg_write(cpu, UC_ARM_REG_R2, &address));
    clock_gettime(CLOCK_MONOTONIC, &begin);
    CHECK(uc_emu_start(cpu, code | (unsigned)thumb, 0, 0, 0));
    clock_gettime(CLOCK_MONOTONIC, &end);
    for (uint32_t i = 0; i < iterations; ++i) {
        if (thumb) {
            sum += value;
            value += 3;
        } else {
            value += 7;
            value ^= (value >> 7) | (value << 25);
            sum += value;
        }
    }
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R0, &count));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R1, &actual_value));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R3, &actual_sum));
    CHECK(uc_mem_read(cpu, data, &word, sizeof(word)));
    if (count || actual_sum != sum || actual_value != value || word != (thumb ? sum : 0)
        || svc.calls != 1 || svc.error || svc.number != (thumb ? 0x3c : 0x5a) || svc.pc != code + size) {
        snprintf(failure, capacity, "register, memory or SVC mismatch (pc %08x, svc %x)", svc.pc, svc.number);
        goto done;
    }
    CHECK(uc_mem_write(cpu, code + 64, fault_code, sizeof(fault_code)));
    address = 0;
    CHECK(uc_reg_write(cpu, UC_ARM_REG_R2, &address));
    err = uc_emu_start(cpu, code + 64, 0, 0, 0);
    uint32_t pc;
    if (err != UC_ERR_READ_UNMAPPED || uc_reg_read(cpu, UC_ARM_REG_PC, &pc) || pc != code + 68) {
        snprintf(failure, capacity, "unmapped load returned %s or the wrong PC", uc_strerror(err));
        goto done;
    }
    uint32_t cpacr = 0x00f00000, fpexc = 0x40000000;
    CHECK(uc_reg_write(cpu, UC_ARM_REG_C1_C0_2, &cpacr));
    CHECK(uc_reg_write(cpu, UC_ARM_REG_FPEXC, &fpexc));
    CHECK(uc_mem_write(cpu, code + 128, vector_code, sizeof(vector_code)));
    CHECK(uc_emu_start(cpu, (code + 128) | 1u, 0, 0, 0));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R0, &word));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R1, &actual_value));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R3, &actual_sum));
    if (word != 0x12345678 || actual_value != 0x40400000 || actual_sum != 2
        || svc.calls != 2 || svc.error || svc.number != 0x3c) {
        snprintf(failure, capacity, "Thumb-2, VFP or NEON result differs");
        goto done;
    }
    const unsigned yield_size = thumb ? sizeof(thumb_yield) : sizeof(arm_yield);
    CHECK(uc_mem_write(cpu, code + 192, thumb ? (const void *)thumb_yield : (const void *)arm_yield, yield_size));
    CHECK(uc_emu_start(cpu, (code + 192) | (unsigned)thumb, 0, 0, 0));
    CHECK(uc_reg_read(cpu, UC_ARM_REG_R0, &word));
    if (word != 2 || svc.calls != 3 || svc.error || svc.number != (thumb ? 0x3c : 0x5a) || svc.pc != code + 192 + yield_size) {
        snprintf(failure, capacity, "YIELD did not preserve flags and continue to the next instruction");
        goto done;
    }
    double seconds = end.tv_sec - begin.tv_sec + (end.tv_nsec - begin.tv_nsec) / 1e9;
    rate = (iterations * (thumb ? 6.0 : 5.0) + 1) / seconds / 1e6;
done:
    if (cpu) uc_close(cpu);
    return rate;
}
