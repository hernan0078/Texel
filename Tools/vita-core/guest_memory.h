// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <unicorn/unicorn.h>
#include <stdint.h>

int vita_guest_access(uc_engine *cpu, uint32_t address, uint64_t size, unsigned permissions);
// A borrowed span from the pinned interpreter, valid until resuming or remapping memory.
void *uc_embedder_ram_view(uc_engine *cpu, uint64_t address, size_t length, uint32_t permissions);
