// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_memory.h"

int vita_guest_access(uc_engine *cpu, uint32_t address, uint64_t size, unsigned permissions)
{
    uint64_t end = (uint64_t)address + size, cursor = address;
    if (!address || !size || end > (UINT64_C(1) << 32)) return 0;
    uc_mem_region *regions = NULL;
    uint32_t count = 0;
    if (uc_mem_regions(cpu, &regions, &count) != UC_ERR_OK) return 0;
    for (uint32_t i = 0; i < count && cursor < end; ++i) {
        if (regions[i].begin <= cursor && cursor <= regions[i].end &&
            (regions[i].perms & permissions) == permissions) cursor = regions[i].end + 1;
    }
    uc_free(regions);
    return cursor >= end;
}
