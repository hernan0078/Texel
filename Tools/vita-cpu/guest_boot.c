// SPDX-License-Identifier: GPL-3.0-or-later
// Bounded, instruction-counted diagnostic for the same SELF loader used by the player.
#include "../vita-core/guest_image.h"
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

struct startup {
    struct vita_image image;
    uint64_t instructions;
    const struct vita_import *called;
};

static void before_instruction(uc_engine *cpu, uint64_t address, uint32_t size, void *opaque)
{
    (void)size;
    struct startup *s = opaque;
    s->called = vita_find_import(&s->image, (uint32_t)address);
    if (s->called) uc_emu_stop(cpu);
    else ++s->instructions;
}

static int present(const char *guest, const char *file, const char *system)
{
    int fd = vita_open_module(guest, file, system);
    if (fd < 0) return 0;
    close(fd);
    return 1;
}

__attribute__((visibility("default")))
int texel_vita_boot_self_v1(const char *path, const char *system_root, char *report, size_t capacity)
{
    if (!path || !report || !capacity) return 0;
    struct startup run = {0};
    uc_engine *cpu = NULL;
    const uint32_t return_pc = 0x71000000;
    if (!vita_start_cpu(&cpu, return_pc)) {
        snprintf(report, capacity, "Could not initialize the Cortex-A9 interpreter.");
        return 0;
    }
    int fd = open(path, O_RDONLY);
    int loaded = vita_load_image(cpu, fd, 0x81000000, VITA_IMAGE_LIMIT, &run.image, report, capacity);
    if (fd >= 0) close(fd);
    if (!loaded) { uc_close(cpu); return 0; }
    uc_hook hook;
    uint32_t entry = run.image.entry;
    if (uc_hook_add(cpu, &hook, UC_HOOK_CODE, (void *)before_instruction, &run, 1, 0) != UC_ERR_OK) {
        snprintf(report, capacity, "Could not start the guest startup check.");
        vita_unload_image(cpu, &run.image);
        uc_close(cpu);
        return 0;
    }
    uc_err result = uc_emu_start(cpu, entry, return_pc, 2000000, 500000);
    uint32_t pc = 0;
    uc_reg_read(cpu, UC_ARM_REG_PC, &pc);
    char path_arg[96];
    uint32_t reg0 = 0;
    uc_reg_read(cpu, UC_ARM_REG_R0, &reg0);
    if (run.called && run.called->nid == 0x2dcc4afa && vita_read_string(cpu, reg0, path_arg, sizeof(path_arg)) && (!strncmp(path_arg, "app0:", 5) || !strncmp(path_arg, "vs0:", 4)))
        snprintf(report, capacity, "Executed %llu guest instructions. sceKernelLoadStartModule requested %s. %s",
                 (unsigned long long)run.instructions, path_arg, present(path_arg, path, system_root) ?
                 "The module is present. Starting it requires the Vita guest module loader." : "No readable module was found at that location.");
    else if (run.called)
        snprintf(report, capacity, "Executed %llu guest instructions. Startup needs %s function 0x%08X at 0x%08X.",
                 (unsigned long long)run.instructions, run.called->library, run.called->nid, pc);
    else
        snprintf(report, capacity, "Reached %llu guest instructions. Guest PC 0x%08X. %s.",
                 (unsigned long long)run.instructions, pc, result == UC_ERR_OK ?
                 (pc == return_pc ? "The startup routine returned" : "Reached the startup probe limit") : uc_strerror(result));
    vita_unload_image(cpu, &run.image);
    uc_close(cpu);
    return run.instructions > 0;
}
