// The Switch kernel owns guest RAM. AArch64 guest code runs on Texel's direct
// pre-decoded threaded interpreter (with Unicorn as a 1-instruction rare-opcode
// fallback and TEXEL_SWITCH_INTERP=classic rollback); AArch32 uses Unicorn TCI.
#include <unicorn/unicorn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "a64/a64_internal.h"

// Provided by the pinned Unicorn fork. Each engine shares RAM with other guest threads.
extern uc_err uc_embedder_set_parallel_cpus(uc_engine *uc, bool enabled);

typedef bool (*track_page_fn)(void *, uint64_t, int);
typedef bool (*resolve_window_fn)(void *, uintptr_t, uint64_t *, uintptr_t *);
typedef uint64_t (*counter_fn)(void *, int);

typedef struct {
    uc_engine *uc;
    bool a64;
    bool use_direct;
    int cache_mib;
    uintptr_t ram;
    resolve_window_fn resolve_window;
    uintptr_t *window_hosts;
    size_t last_window;
    unsigned window_shift;
    uint64_t ram_size;
    const uint64_t *page_table;
    uint64_t page_count;
    unsigned leaf_bits;
    void *owner;
    track_page_fn track;
    counter_fn counter;
    uint32_t trap;
    uint64_t fault_address;
    // What the fallback Unicorn last saw: the guest memory epoch (its TLB) and the block cache epoch (its code).
    uint32_t uc_memory_epoch;
    uint32_t uc_cache_epoch;
    A64State direct;
} switch_cpu;

static bool use_classic_interp(void) {
    const char *env = getenv("TEXEL_SWITCH_INTERP");
    return env && strcmp(env, "classic") == 0;
}

static uint64_t read_pte(const switch_cpu *cpu, uint64_t page) {
    const uint64_t *table = cpu->page_table;
    if (cpu->leaf_bits) {
        uintptr_t leaf = __atomic_load_n((const uintptr_t *)table + (page >> cpu->leaf_bits), __ATOMIC_ACQUIRE);
        if (!leaf) return 0;
        table = (const uint64_t *)leaf;
        page &= (UINT64_C(1) << cpu->leaf_bits) - 1;
    }
    return __atomic_load_n(table + page, __ATOMIC_ACQUIRE);
}

// Map each touched guest physical window into this interpreter once. Every vCPU maps
// the same Mach-backed pages, so inter-thread reads and atomics stay coherent.
static bool physical_page(switch_cpu *cpu, uintptr_t host, uint64_t *physical) {
    if (!cpu->resolve_window) {
        if (host < cpu->ram || host - cpu->ram >= cpu->ram_size) return false;
        *physical = host - cpu->ram;
        return true;
    }
    if (!host) return false;
    size_t index = cpu->last_window;
    uintptr_t window_size = (uintptr_t)1 << cpu->window_shift;
    uintptr_t base = cpu->window_hosts[index];
    if (base && host - base < window_size) {
        *physical = ((uint64_t)index << cpu->window_shift) + (host - base);
        return true;
    }
    if (!cpu->resolve_window(cpu->owner, host, physical, &base) || *physical >= cpu->ram_size) return false;
    index = *physical >> cpu->window_shift;
    if (!cpu->window_hosts[index]) {
        uint64_t start = (uint64_t)index << cpu->window_shift;
        uint64_t length = cpu->ram_size - start;
        if (length > window_size) length = window_size;
        if (!base || uc_mem_map_ptr(cpu->uc, start, length, UC_PROT_ALL, (void *)base) != UC_ERR_OK) return false;
        cpu->window_hosts[index] = base;
    }
    cpu->last_window = index;
    return true;
}

static bool translate(uc_engine *uc, uint64_t address, uc_mem_type type,
                      uc_tlb_entry *entry, void *opaque) {
    (void)uc;
    switch_cpu *cpu = opaque;
    uint64_t page = address >> 12;
    cpu->fault_address = address;
    if (page >= cpu->page_count) return false;
    uint64_t pte = read_pte(cpu, page);
    uint64_t tags = pte >> 62;
    bool writing = type == UC_MEM_WRITE;
    if ((tags & (writing ? 3 : 1)) && type != UC_MEM_FETCH) {
        if (!cpu->track(cpu->owner, address & ~UINT64_C(4095), writing)) return false;
        pte = read_pte(cpu, page);
    }
    uint64_t host = pte & UINT64_C(0x0000ffffffffffff);
    uint64_t physical;
    if (!physical_page(cpu, host, &physical)) return false;
    entry->paddr = physical + (address & 4095);
    entry->perms = writing ? (UC_PROT_READ | UC_PROT_WRITE) : (type == UC_MEM_FETCH ? UC_PROT_EXEC : UC_PROT_READ);
    return true;
}

static void on_trap(uc_engine *uc, uint32_t number, void *opaque) {
    ((switch_cpu *)opaque)->trap = number;
    uc_emu_stop(uc);
}

static uint32_t read_system(uc_engine *uc, uc_arm64_reg dst,
                            const uc_arm64_cp_reg *reg, void *opaque) {
    if (reg->op0 != 3 || reg->op1 != 3 || reg->crn != 14 || reg->crm != 0 ||
        reg->op2 > 2) return 0;
    switch_cpu *cpu = opaque;
    uint64_t value = cpu->counter(cpu->owner, reg->op2 == 0);
    if (dst != UC_ARM64_REG_XZR) uc_reg_write(uc, dst, &value);
    return 1;
}

static uc_err init_unicorn(switch_cpu *cpu, int cache_mib) {
    if (cpu->uc) return UC_ERR_OK;
    if (cpu->resolve_window && !cpu->window_hosts) {
        uint64_t count = ((cpu->ram_size - 1) >> cpu->window_shift) + 1;
        if (count > SIZE_MAX / sizeof(uintptr_t)) return UC_ERR_ARG;
        cpu->window_hosts = calloc((size_t)count, sizeof(uintptr_t));
        if (!cpu->window_hosts) return UC_ERR_NOMEM;
    }
    uc_err error = uc_open(cpu->a64 ? UC_ARCH_ARM64 : UC_ARCH_ARM, UC_MODE_ARM, &cpu->uc);
    uc_hook hook;
    if (!error) error = uc_ctl_set_tcg_buffer_size(cpu->uc, (size_t)cache_mib << 20);
    if (!error && !cpu->a64) error = uc_ctl_set_cpu_model(cpu->uc, UC_CPU_ARM_CORTEX_A15);
    if (!error) error = uc_ctl_tlb_mode(cpu->uc, UC_TLB_VIRTUAL);
    if (!error) error = uc_embedder_set_parallel_cpus(cpu->uc, true);
    if (!error) error = uc_ctl_exits_enable(cpu->uc);
    if (!error && !cpu->resolve_window) error = uc_mem_map_ptr(cpu->uc, 0, cpu->ram_size, UC_PROT_ALL, (void *)cpu->ram);
    if (!error) error = uc_hook_add(cpu->uc, &hook, UC_HOOK_TLB_FILL, translate, cpu, 1, 0);
    if (!error) error = uc_hook_add(cpu->uc, &hook, UC_HOOK_INTR, on_trap, cpu, 1, 0);
    if (!error && cpu->a64)
        error = uc_hook_add(cpu->uc, &hook, UC_HOOK_INSN, read_system, cpu, 1, 0, UC_ARM64_INS_MRS);
    if (!error && cpu->a64) {
        uc_arm64_cp_reg sctlr = { .op0 = 3, .crn = 1 };
        error = uc_reg_read(cpu->uc, UC_ARM64_REG_CP_REG, &sctlr);
        sctlr.val |= (1u << 14) | (1u << 15) | (1u << 26);
        if (!error) error = uc_reg_write(cpu->uc, UC_ARM64_REG_CP_REG, &sctlr);
        uint64_t cpacr = 3u << 20;
        if (!error) error = uc_reg_write(cpu->uc, UC_ARM64_REG_CPACR_EL1, &cpacr);
        uc_arm64_cp_reg cntkctl = { .op0 = 3, .crn = 14, .crm = 1, .val = 3 };
        if (!error) error = uc_reg_write(cpu->uc, UC_ARM64_REG_CP_REG, &cntkctl);
    }
    if (!error && !cpu->a64) {
        uint32_t enable = 0x40000000;
        error = uc_reg_write(cpu->uc, UC_ARM_REG_FPEXC, &enable);
    }
    if (error && cpu->uc) {
        uc_close(cpu->uc);
        cpu->uc = NULL;
    }
    return error;
}

// Lazy Unicorn 1-instruction fallback for any rare/unimplemented AArch64 encoding.
static int a64_unicorn_fallback(A64State *s, uint32_t insn) {
    (void)insn;
    switch_cpu *cpu = (switch_cpu *)s->fallback_opaque;
    if (!cpu->uc) {
        uc_err err = init_unicorn(cpu, 2); // 2 MiB is plenty for rare fallback single-stepping
        if (err != UC_ERR_OK) return err;
    }
    // Unicorn keeps its own TLB and translated code, flushed between slices only. Within a slice the direct engine
    // drops its TLB at the next block after another thread maps, unmaps or retags memory, and starts a new block
    // cache epoch after a reset; the fallback follows both, so it never reads through a page that has since been
    // remapped or re-armed for tracking, or runs an instruction translated before the code changed.
    uint32_t memory_epoch = __atomic_load_n(&g_a64_memory_epoch, __ATOMIC_ACQUIRE);
    if (cpu->uc_memory_epoch != memory_epoch) {
        uc_ctl_flush_tlb(cpu->uc);
        cpu->uc_memory_epoch = memory_epoch;
    }
    if (cpu->uc_cache_epoch != s->cache_epoch) {
        uc_ctl_flush_tb(cpu->uc);
        cpu->uc_cache_epoch = s->cache_epoch;
    }
    // Sync A64State -> Unicorn
    static const int gpr_ids[31] = {
        UC_ARM64_REG_X0, UC_ARM64_REG_X1, UC_ARM64_REG_X2, UC_ARM64_REG_X3,
        UC_ARM64_REG_X4, UC_ARM64_REG_X5, UC_ARM64_REG_X6, UC_ARM64_REG_X7,
        UC_ARM64_REG_X8, UC_ARM64_REG_X9, UC_ARM64_REG_X10, UC_ARM64_REG_X11,
        UC_ARM64_REG_X12, UC_ARM64_REG_X13, UC_ARM64_REG_X14, UC_ARM64_REG_X15,
        UC_ARM64_REG_X16, UC_ARM64_REG_X17, UC_ARM64_REG_X18, UC_ARM64_REG_X19,
        UC_ARM64_REG_X20, UC_ARM64_REG_X21, UC_ARM64_REG_X22, UC_ARM64_REG_X23,
        UC_ARM64_REG_X24, UC_ARM64_REG_X25, UC_ARM64_REG_X26, UC_ARM64_REG_X27,
        UC_ARM64_REG_X28, UC_ARM64_REG_X29, UC_ARM64_REG_X30
    };
    void *gpr_ptrs[31];
    for (int i = 0; i < 31; i++) gpr_ptrs[i] = &s->x[i];
    uc_reg_write_batch(cpu->uc, (int *)gpr_ids, gpr_ptrs, 31);
    uc_reg_write(cpu->uc, UC_ARM64_REG_SP, &s->x[A64_REG_SP]);
    uint64_t pstate = s->nzcv;
    uc_reg_write(cpu->uc, UC_ARM64_REG_PSTATE, &pstate);
    uint64_t fpcr = s->fpcr, fpsr = s->fpsr;
    uc_reg_write(cpu->uc, UC_ARM64_REG_FPCR, &fpcr);
    uc_reg_write(cpu->uc, UC_ARM64_REG_FPSR, &fpsr);
    uc_reg_write(cpu->uc, UC_ARM64_REG_TPIDR_EL0, &s->tpidr_el0);
    uc_reg_write(cpu->uc, UC_ARM64_REG_TPIDRRO_EL0, &s->tpidrro_el0);

    static int vec_ids[32];
    static bool vec_init = false;
    if (!vec_init) {
        for (int i = 0; i < 32; i++) vec_ids[i] = UC_ARM64_REG_Q0 + i;
        vec_init = true;
    }
    void *vec_ptrs[32];
    for (int i = 0; i < 32; i++) vec_ptrs[i] = &s->v[i];
    uc_reg_write_batch(cpu->uc, vec_ids, vec_ptrs, 32);

    cpu->trap = 0;
    cpu->fault_address = 0;
    uc_err err = uc_emu_start(cpu->uc, s->pc, UINT64_MAX, 0, 1);

    // Sync Unicorn -> A64State
    uc_reg_read_batch(cpu->uc, (int *)gpr_ids, gpr_ptrs, 31);
    uc_reg_read(cpu->uc, UC_ARM64_REG_SP, &s->x[A64_REG_SP]);
    uc_reg_read(cpu->uc, UC_ARM64_REG_PC, &s->pc);
    uc_reg_read(cpu->uc, UC_ARM64_REG_PSTATE, &pstate);
    s->nzcv = (uint32_t)(pstate & 0xF0000000u);
    uc_reg_read(cpu->uc, UC_ARM64_REG_FPCR, &fpcr);
    uc_reg_read(cpu->uc, UC_ARM64_REG_FPSR, &fpsr);
    s->fpcr = (uint32_t)(fpcr & 0x07F79F00u);
    s->fpsr = (uint32_t)(fpsr & 0xF800009Fu);
    uc_reg_read(cpu->uc, UC_ARM64_REG_TPIDR_EL0, &s->tpidr_el0);
    uc_reg_read(cpu->uc, UC_ARM64_REG_TPIDRRO_EL0, &s->tpidrro_el0);
    uc_reg_read_batch(cpu->uc, vec_ids, vec_ptrs, 32);

    s->trap = cpu->trap;
    s->fault_addr = cpu->fault_address;
    s->excl_size = 0;
    return err;
}

int nx_cpu_create_with_windows(switch_cpu **out, int a64, void *ram, uint64_t size,
                  const uint64_t *table, int bits, int leaf_bits, int cache_mib, void *owner,
                  track_page_fn track, counter_fn counter, unsigned window_shift, resolve_window_fn resolve) {
    *out = NULL;
    if ((resolve && (window_shift < 12 || window_shift > 31)) || (!resolve && !ram) || !table || bits < 12 || bits > 48 || !size || (size & 4095)) return UC_ERR_ARG;
    if (leaf_bits < 0 || leaf_bits > 20) return UC_ERR_ARG;
    if (cache_mib < 1 || cache_mib > 64) return UC_ERR_ARG;
    switch_cpu *cpu = calloc(1, sizeof(*cpu));
    if (!cpu) return UC_ERR_NOMEM;
    cpu->a64 = a64 != 0;
    cpu->cache_mib = cache_mib;
    cpu->window_shift = window_shift;
    cpu->resolve_window = resolve;
    cpu->ram = (uintptr_t)ram;
    cpu->ram_size = size;
    cpu->page_table = table;
    cpu->leaf_bits = (unsigned)leaf_bits;
    cpu->page_count = UINT64_C(1) << (bits - 12);
    cpu->owner = owner;
    cpu->track = track;
    cpu->counter = counter;
    cpu->use_direct = cpu->a64 && !use_classic_interp();

    if (cpu->use_direct) {
        a64_state_init(&cpu->direct, table, cpu->page_count, cpu->leaf_bits,
                       owner, track, counter, a64_unicorn_fallback, cpu);
        if (!cpu->direct.cache) {
            free(cpu);
            return UC_ERR_NOMEM;
        }
    } else {
        uc_err error = init_unicorn(cpu, cache_mib);
        if (error) {
            free(cpu->window_hosts);
            free(cpu);
            return error;
        }
    }
    *out = cpu;
    return UC_ERR_OK;
}

int nx_cpu_create(switch_cpu **out, int a64, void *ram, uint64_t size,
                  const uint64_t *table, int bits, int leaf_bits, int cache_mib, void *owner,
                  track_page_fn track, counter_fn counter) {
    return nx_cpu_create_with_windows(out, a64, ram, size, table, bits, leaf_bits, cache_mib,
                                      owner, track, counter, 0, NULL);
}

void nx_cpu_destroy(switch_cpu *cpu) {
    if (!cpu) return;
    if (cpu->use_direct) a64_state_destroy(&cpu->direct);
    if (cpu->uc) uc_close(cpu->uc);
    free(cpu->window_hosts);
    free(cpu);
}

int nx_cpu_flush(switch_cpu *cpu, int code) {
    if (cpu->use_direct) {
        a64_tlb_flush(&cpu->direct);
        if (code) a64_cache_invalidate(cpu->direct.cache);
        if (cpu->uc) {
            uc_err err = code ? uc_ctl_flush_tb(cpu->uc) : UC_ERR_OK;
            return err ? err : uc_ctl_flush_tlb(cpu->uc);
        }
        return UC_ERR_OK;
    }
    uc_err err = code ? uc_ctl_flush_tb(cpu->uc) : UC_ERR_OK;
    return err ? err : uc_ctl_flush_tlb(cpu->uc);
}

// Called when the guest's mappings or code changed (both generations only grow). The direct AArch64 engine shares
// one decoded-block cache per process, so it is reset once per change instead of once per guest thread. Unicorn
// keeps a private translation cache per thread, so that is always flushed.
int nx_cpu_flush_generation(switch_cpu *cpu, int64_t mapping, int64_t code) {
    if (cpu->use_direct) {
        a64_tlb_flush(&cpu->direct);
        a64_cache_invalidate_generation(cpu->direct.cache, mapping, code);
        if (cpu->uc) {
            uc_err err = uc_ctl_flush_tb(cpu->uc);
            return err ? err : uc_ctl_flush_tlb(cpu->uc);
        }
        return UC_ERR_OK;
    }
    return nx_cpu_flush(cpu, 1);
}

// Ends the thread's current slice at its next block (direct engine). Called from another host thread when the kernel
// pauses or reschedules this guest thread; the slice used to run up to 32,768 more instructions first, while the
// kernel already treated the thread as stopped and read its registers (garbage collectors in Unity and Mono games).
void nx_cpu_request_interrupt(switch_cpu *cpu) {
    if (cpu && cpu->use_direct) {
        __atomic_store_n(&cpu->direct.interrupt_requested, 1u, __ATOMIC_SEQ_CST);
        __atomic_fetch_add(&g_a64_attention, 1u, __ATOMIC_SEQ_CST); // what running threads check at each block
    }
}

// Diagnostic: print the first read of each 512-byte piece of this guest range (see a64_watch_note).
extern uint64_t g_a64_watch_va, g_a64_watch_size;
void nx_cpu_memory_changed(void);
void nx_cpu_watch(uint64_t va, uint64_t size) {
    g_a64_watch_va = va;
    g_a64_watch_size = size;
    nx_cpu_memory_changed(); // every thread drops its TLB at its next block, so reads of the range reach the watch
}

// Called by the memory manager after it maps, unmaps or retags the guest pages of [va, va + size), and before it
// advances the generation that guest threads compare between slices (see a64_check_memory_epoch): every thread
// drops its TLB entries for those pages at its next block.
void nx_cpu_memory_changed_range(uint64_t va, uint64_t size) {
    if (size == 0u) return;
    uint64_t first = va >> 12, last = (va + (size - 1u)) >> 12;
    a64_memory_changed(first, last < first ? UINT64_MAX : last - first + 1u);
}

// The same for all of guest memory.
void nx_cpu_memory_changed(void) {
    a64_memory_changed(0u, UINT64_MAX);
}

// Called at the start of a slice when tracking protection changed since this thread's last slice and nothing else
// did (a mapping or code change goes through nx_cpu_flush_generation). The direct engine has already dropped, or
// drops at its first block, the TLB entries of the retagged pages (nx_cpu_memory_changed_range), and its Unicorn
// fallback flushes its own TLB whenever the memory epoch moved; what is left is the exclusive monitor, which a
// change between slices has always cleared. The classic engine flushes Unicorn's TLB as before.
int nx_cpu_tracking_changed(switch_cpu *cpu) {
    if (cpu->use_direct) {
        cpu->direct.excl_size = 0;
        return UC_ERR_OK;
    }
    return uc_ctl_flush_tlb(cpu->uc);
}

int nx_cpu_run(switch_cpu *cpu, uint64_t pc, uint32_t limit, uint32_t *trap, uint64_t *fault) {
    // Test switch TEXEL_A64_STATS=1: every 65,536 slices, print the instruction count and the instructions that
    // most often fell back to Unicorn (a64_format_stats).
    static int stats = -1;
    static uint32_t stats_calls;
    if (__builtin_expect(stats < 0, 0)) stats = getenv("TEXEL_A64_STATS") ? 1 : 0;
    if (__builtin_expect(stats, 0) && (__atomic_add_fetch(&stats_calls, 1u, __ATOMIC_RELAXED) & 0xffffu) == 0u) {
        char line[1024];
        a64_format_stats(line, (int)sizeof(line));
        fprintf(stderr, "a64 stats: %s\n", line);
    }
    if (cpu->use_direct) {
        return a64_run(&cpu->direct, pc, limit, trap, fault);
    }
    cpu->trap = 0;
    cpu->fault_address = 0;
    uc_err err = uc_emu_start(cpu->uc, pc, UINT64_MAX, 0, limit);
    *trap = cpu->trap;
    *fault = cpu->fault_address;
    return err;
}

// For tests and benchmarks: like nx_cpu_run, but the direct engine stops at the first block boundary after `budget`
// instructions (any value from 1 up), instead of after its usual 32,768-instruction slice.
int nx_cpu_run_for(switch_cpu *cpu, uint64_t pc, uint32_t budget, uint32_t *trap, uint64_t *fault) {
    if (!cpu->use_direct || budget == 0u || budget > 0x7fffffffu) return nx_cpu_run(cpu, pc, budget, trap, fault);
    cpu->direct.test_budget = (int32_t)budget;
    return a64_run(&cpu->direct, pc, 2u, trap, fault);
}

enum { REG_PC = 32, REG_STATE, REG_FPCR, REG_FPSR, REG_TLS, REG_TLS_RO, REG_VECTOR = 64 };

static int register_id(bool a64, unsigned index) {
    if (a64) {
        if (index < 29) return UC_ARM64_REG_X0 + index;
        if (index >= REG_VECTOR && index < REG_VECTOR + 32) return UC_ARM64_REG_Q0 + index - REG_VECTOR;
        switch (index) {
        case 29: return UC_ARM64_REG_X29;
        case 30: return UC_ARM64_REG_X30;
        case 31: return UC_ARM64_REG_SP;
        case REG_PC: return UC_ARM64_REG_PC;
        case REG_STATE: return UC_ARM64_REG_PSTATE;
        case REG_FPCR: return UC_ARM64_REG_FPCR;
        case REG_FPSR: return UC_ARM64_REG_FPSR;
        case REG_TLS: return UC_ARM64_REG_TPIDR_EL0;
        case REG_TLS_RO: return UC_ARM64_REG_TPIDRRO_EL0;
        }
    } else {
        if (index < 13) return UC_ARM_REG_R0 + index;
        if (index >= REG_VECTOR && index < REG_VECTOR + 16) return UC_ARM_REG_Q0 + index - REG_VECTOR;
        switch (index) {
        case 13: return UC_ARM_REG_SP;
        case 14: return UC_ARM_REG_LR;
        case 15: case REG_PC: return UC_ARM_REG_PC;
        case REG_STATE: return UC_ARM_REG_CPSR;
        case REG_FPCR: case REG_FPSR: return UC_ARM_REG_FPSCR;
        case REG_TLS: return UC_ARM_REG_C13_C0_2;
        case REG_TLS_RO: return UC_ARM_REG_C13_C0_3;
        }
    }
    return 0;
}

int nx_cpu_format_stats(char *buf, int cap) {
    return a64_format_stats(buf, cap);
}

// Exact count of guest instructions the direct engine has run in this process (benchmarks and tests).
uint64_t nx_cpu_native_insns(void) {
    return a64_native_insns();
}

// How many instruction pairs the decoder has given a combined handler so far (tests).
uint64_t nx_cpu_fused_pairs(void) {
    return a64_fused_pairs();
}

#ifdef A64_PROFILE
// Profiling builds only: add this CPU's cache counters to the totals and rewrite the TEXEL_A64_PROFILE report now.
void nx_cpu_profile_dump(switch_cpu *cpu) {
    if (cpu && cpu->use_direct) a64_prof_dump_now(&cpu->direct);
}
#endif

#ifdef A64_DIAG
#include <pthread.h>
void a64_diag_log(const char *fmt, ...);
#endif

int nx_cpu_reg(switch_cpu *cpu, unsigned index, void *value, int write) {
    if (cpu->use_direct) {
        A64State *s = &cpu->direct;
#ifdef A64_DIAG
        // Nothing may read or write a guest thread's registers while that thread runs guest code.
        if (__atomic_load_n(&s->in_run, __ATOMIC_ACQUIRE) != 0u && s->run_thread != (void *)pthread_self())
            a64_diag_log("REG: register %u %s from another host thread while thread %p runs this CPU (pc of its slice "
                         "start or last exit 0x%llx)", index, write ? "written" : "read", s->run_thread,
                         (unsigned long long)s->pc);
#endif
        if (index < 31) {
            if (write) memcpy(&s->x[index], value, 8);
            else memcpy(value, &s->x[index], 8);
            return UC_ERR_OK;
        }
        if (index == 31) {
            if (write) memcpy(&s->x[A64_REG_SP], value, 8);
            else memcpy(value, &s->x[A64_REG_SP], 8);
            return UC_ERR_OK;
        }
        if (index >= REG_VECTOR && index < REG_VECTOR + 32) {
            if (write) memcpy(&s->v[index - REG_VECTOR], value, 16);
            else memcpy(value, &s->v[index - REG_VECTOR], 16);
            return UC_ERR_OK;
        }
        uint64_t tmp = 0;
        switch (index) {
        case REG_PC:
            if (write) memcpy(&s->pc, value, 8); else memcpy(value, &s->pc, 8);
            return UC_ERR_OK;
        case REG_STATE:
            if (write) { memcpy(&tmp, value, 8); s->nzcv = (uint32_t)(tmp & 0xF0000000u); }
            else { tmp = s->nzcv; memcpy(value, &tmp, 8); }
            return UC_ERR_OK;
        case REG_FPCR:
            if (write) { memcpy(&tmp, value, 8); s->fpcr = (uint32_t)(tmp & 0x07F79F00u); }
            else { tmp = s->fpcr; memcpy(value, &tmp, 8); }
            return UC_ERR_OK;
        case REG_FPSR:
            if (write) { memcpy(&tmp, value, 8); s->fpsr = (uint32_t)(tmp & 0xF800009Fu); }
            else { tmp = s->fpsr; memcpy(value, &tmp, 8); }
            return UC_ERR_OK;
        case REG_TLS:
            if (write) memcpy(&s->tpidr_el0, value, 8); else memcpy(value, &s->tpidr_el0, 8);
            return UC_ERR_OK;
        case REG_TLS_RO:
            if (write) memcpy(&s->tpidrro_el0, value, 8); else memcpy(value, &s->tpidrro_el0, 8);
            return UC_ERR_OK;
        }
        return UC_ERR_ARG;
    }
    int reg = register_id(cpu->a64, index);
    if (!reg) return UC_ERR_ARG;
    return write ? uc_reg_write(cpu->uc, reg, value) : uc_reg_read(cpu->uc, reg, value);
}
