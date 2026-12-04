// SPDX-License-Identifier: GPL-3.0-or-later
#include <stdio.h>
#include <unicorn/unicorn.h>

uc_err uc_embedder_set_block_exits(uc_engine *, bool);
void *uc_embedder_ram_view(uc_engine *, uint64_t, size_t, uint32_t);

static const uint64_t base = 0x10000;

static int run(uc_engine *cpu, unsigned thumb, unsigned start, unsigned stop,
               uint64_t until)
{
    unsigned step = thumb ? 2 : 4;
    uint32_t total = 0, pc = 0;
    if (uc_reg_write(cpu, UC_ARM_REG_R0, &total) != UC_ERR_OK ||
        uc_emu_start(cpu, (base + start * step) | thumb, until, 100000, 0) != UC_ERR_OK ||
        uc_reg_read(cpu, UC_ARM_REG_R0, &total) != UC_ERR_OK ||
        uc_reg_read(cpu, UC_ARM_REG_PC, &pc) != UC_ERR_OK ||
        total != stop - start || pc != base + stop * step) {
        fprintf(stderr, "%s instructions %u..%u: got count %u, PC %#x\n",
                thumb ? "Thumb" : "ARM", start, stop, total, pc);
        return 0;
    }
    return 1;
}

static int exercise(unsigned thumb, bool block_exits)
{
    // Six increments followed by a branch to itself.
    const uint32_t arm[] = {0xe2800001, 0xe2800001, 0xe2800001, 0xe2800001,
                            0xe2800001, 0xe2800001, 0xeafffffe};
    const uint16_t compact[] = {0x3001, 0x3001, 0x3001, 0x3001, 0x3001, 0x3001, 0xe7fe};
    unsigned step = thumb ? 2 : 4;
    uint64_t stops[] = {base + 4 * step, base + 6 * step};
    uc_engine *cpu = NULL;
    if (uc_open(UC_ARCH_ARM, thumb ? UC_MODE_THUMB : UC_MODE_ARM, &cpu) != UC_ERR_OK) return 0;
    int ok = uc_embedder_set_block_exits(cpu, block_exits) == UC_ERR_OK &&
             uc_mem_map(cpu, base, 4096, UC_PROT_ALL) == UC_ERR_OK &&
             uc_mem_write(cpu, base, thumb ? (const void *)compact : (const void *)arm,
                          thumb ? sizeof(compact) : sizeof(arm)) == UC_ERR_OK &&
             uc_ctl_exits_enable_persistent(cpu) == UC_ERR_OK &&
             uc_ctl_set_exits(cpu, stops, 2) == UC_ERR_OK &&
             run(cpu, thumb, 0, 4, 0) && run(cpu, thumb, 0, 4, 0) &&
             run(cpu, thumb, 4, 4, 0);

    // Put a stop inside the previously translated block and remove the old one.
    stops[0] = base + 2 * step;
    ok = ok && uc_ctl_set_exits(cpu, stops, 2) == UC_ERR_OK &&
         run(cpu, thumb, 0, 2, 0) && run(cpu, thumb, 3, 6, 0);
    // Disabling the list lets both former stop addresses execute again.
    ok = ok && uc_ctl_exits_disable(cpu) == UC_ERR_OK && run(cpu, thumb, 0, 5, base + 5 * step) &&
         uc_ctl_exits_enable_persistent(cpu) == UC_ERR_OK && run(cpu, thumb, 0, 2, 0) &&
         uc_ctl_exits_enable(cpu) == UC_ERR_OK && run(cpu, thumb, 0, 2, 0) &&
         uc_ctl_exits_disable(cpu) == UC_ERR_OK && run(cpu, thumb, 0, 4, base + 4 * step);
    uc_close(cpu);
    return ok;
}

struct fault {
    uint64_t address;
    uint32_t pc;
    uc_mem_type type;
    unsigned count;
};

static bool record_fault(uc_engine *cpu, uc_mem_type type, uint64_t address,
                         int size, int64_t value, void *opaque)
{
    struct fault *fault = opaque;
    (void)value;
    fault->address = address;
    fault->type = type;
    if (size == 4) ++fault->count;
    uc_reg_read(cpu, UC_ARM_REG_PC, &fault->pc);
    return false;
}

static int exercise_fault(unsigned thumb, bool block_exits, bool store, bool mapped)
{
    // Set R0, fault on the following access, then try to overwrite the marker.
    const uint32_t arm[] = {0xe3a00011, store ? 0xe5812000 : 0xe5912000,
                            0xe3a00022, 0xe5830000, 0xeafffffe};
    const uint16_t compact[] = {0x2011, store ? 0x600a : 0x680a, 0x2022, 0x6018, 0xe7fe};
    uint32_t denied = base + 8192, marker = base + 4096, result = 0, pc = 0, after = 0;
    unsigned step = thumb ? 2 : 4;
    uint64_t stop = base + 4 * step;
    uc_err expected = mapped ? (store ? UC_ERR_WRITE_PROT : UC_ERR_READ_PROT) :
                               (store ? UC_ERR_WRITE_UNMAPPED : UC_ERR_READ_UNMAPPED);
    uc_mem_type event = mapped ? (store ? UC_MEM_WRITE_PROT : UC_MEM_READ_PROT) :
                                 (store ? UC_MEM_WRITE_UNMAPPED : UC_MEM_READ_UNMAPPED);
    struct fault fault = {0};
    uc_hook hook;
    uc_engine *cpu = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu) != UC_ERR_OK) return 0;
    int ok = uc_embedder_set_block_exits(cpu, block_exits) == UC_ERR_OK &&
             uc_mem_map(cpu, base, 4096, UC_PROT_READ | UC_PROT_EXEC) == UC_ERR_OK &&
             uc_mem_write(cpu, base, thumb ? (const void *)compact : (const void *)arm,
                          thumb ? sizeof(compact) : sizeof(arm)) == UC_ERR_OK &&
             uc_mem_map(cpu, marker, 4096, UC_PROT_READ | UC_PROT_WRITE) == UC_ERR_OK &&
             (!mapped || uc_mem_map(cpu, denied, 4096, UC_PROT_NONE) == UC_ERR_OK) &&
             uc_reg_write(cpu, UC_ARM_REG_R1, &denied) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_R3, &marker) == UC_ERR_OK &&
             uc_ctl_exits_enable_persistent(cpu) == UC_ERR_OK &&
             uc_ctl_set_exits(cpu, &stop, 1) == UC_ERR_OK &&
             uc_hook_add(cpu, &hook, UC_HOOK_MEM_INVALID, (void *)record_fault, &fault, 1, 0) == UC_ERR_OK &&
             uc_emu_start(cpu, base | thumb, 0, 100000, 0) == expected &&
             fault.type == event && fault.address == denied && fault.count == 1 && fault.pc == base + step &&
             uc_reg_read(cpu, UC_ARM_REG_PC, &pc) == UC_ERR_OK && pc == fault.pc &&
             uc_reg_read(cpu, UC_ARM_REG_R0, &result) == UC_ERR_OK && result == 0x11 &&
             uc_mem_read(cpu, marker, &after, sizeof(after)) == UC_ERR_OK && after == 0;
    if (!ok) fprintf(stderr, "Fault mismatch: Thumb %u, block exits %d, store %d, mapped %d, PC %#x\n",
                     thumb, block_exits, store, mapped, fault.pc);
    uc_close(cpu);
    return ok;
}

static int exercise_data_mapping(void)
{
    const uint32_t rw = UC_PROT_READ | UC_PROT_WRITE, rx = UC_PROT_READ | UC_PROT_EXEC;
    const uint32_t store = 0xe5810000; // str r0, [r1]
    uint32_t target = base + 4096, first = 0xe3a02001, second = 0xe3a02002, observed;
    uc_engine *cpu = NULL;
    if (uc_open(UC_ARCH_ARM, UC_MODE_ARM, &cpu) != UC_ERR_OK) return 0;
    int ok = uc_embedder_set_block_exits(cpu, true) == UC_ERR_OK &&
             uc_mem_map(cpu, base, 4096, rx) == UC_ERR_OK &&
             uc_mem_map(cpu, target, 4096, rw) == UC_ERR_OK &&
             uc_mem_write(cpu, base, &store, sizeof(store)) == UC_ERR_OK &&
             uc_embedder_ram_view(cpu, target, 4096, rw) &&
             !uc_embedder_ram_view(cpu, target + 4095, 2, rw) &&
             !uc_embedder_ram_view(cpu, base, 4, UC_PROT_WRITE) &&
             uc_reg_write(cpu, UC_ARM_REG_R1, &target) == UC_ERR_OK &&
             uc_reg_write(cpu, UC_ARM_REG_R0, &first) == UC_ERR_OK &&
             uc_emu_start(cpu, base, base + 4, 100000, 0) == UC_ERR_OK;
    // Compile the written instruction, then change it again through writable data.
    ok = ok && uc_mem_protect(cpu, target, 4096, rx) == UC_ERR_OK &&
         uc_emu_start(cpu, target, target + 4, 100000, 0) == UC_ERR_OK &&
         uc_reg_read(cpu, UC_ARM_REG_R2, &observed) == UC_ERR_OK && observed == 1 &&
         uc_reg_write(cpu, UC_ARM_REG_R0, &second) == UC_ERR_OK &&
         uc_emu_start(cpu, base, base + 4, 100000, 0) == UC_ERR_WRITE_PROT &&
         uc_mem_protect(cpu, target, 4096, rw) == UC_ERR_OK &&
         uc_emu_start(cpu, base, base + 4, 100000, 0) == UC_ERR_OK &&
         uc_mem_protect(cpu, target, 4096, UC_PROT_ALL) == UC_ERR_OK &&
         !uc_embedder_ram_view(cpu, target, 4, UC_PROT_WRITE) &&
         uc_emu_start(cpu, target, target + 4, 100000, 0) == UC_ERR_OK &&
         uc_reg_read(cpu, UC_ARM_REG_R2, &observed) == UC_ERR_OK && observed == 2;
    ok = ok && uc_reg_write(cpu, UC_ARM_REG_R0, &first) == UC_ERR_OK &&
         uc_emu_start(cpu, base, base + 4, 100000, 0) == UC_ERR_OK &&
         uc_emu_start(cpu, target, target + 4, 100000, 0) == UC_ERR_OK &&
         uc_reg_read(cpu, UC_ARM_REG_R2, &observed) == UC_ERR_OK && observed == 1 &&
         uc_mem_unmap(cpu, target, 4096) == UC_ERR_OK &&
         !uc_embedder_ram_view(cpu, target, 4, UC_PROT_READ) &&
         uc_emu_start(cpu, base, base + 4, 100000, 0) == UC_ERR_WRITE_UNMAPPED;
    if (!ok) fprintf(stderr, "RAM permission transition, code invalidation or unmapping failed\n");
    uc_close(cpu);
    return ok;
}

int main(void)
{
    for (unsigned thumb = 0; thumb < 2; ++thumb) {
        for (unsigned block_exits = 0; block_exits < 2; ++block_exits) {
            if (!exercise(thumb, block_exits)) return 1;
            for (unsigned store = 0; store < 2; ++store)
                for (unsigned mapped = 0; mapped < 2; ++mapped)
                    if (!exercise_fault(thumb, block_exits, store, mapped)) return 1;
        }
    }
    if (!exercise_data_mapping()) return 1;
    puts("ARM/Thumb exits and faults, RAM permissions, code invalidation and unmapping passed");
    return 0;
}
