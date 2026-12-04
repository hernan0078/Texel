// SPDX-License-Identifier: GPL-3.0-or-later
// A persistent Cortex-A9 guest. SceDisplay reads pixels written by the guest;
// SceCtrl samples the host controller at the libretro frame boundary.
#include "guest_image.h"
#include "vita_player.h"
#include "guest_sfo.h"
#include "guest_io.h"
#include "guest_heap.h"
#include "guest_gxm.h"
#include "guest/gxm_uniform.h"
#include "guest_audio.h"
#include "guest_memory.h"
#include "guest_touch.h"
#include "guest_motion.h"
#include "guest_mutex.h"
#include "guest_threads.h"
#include "vita_guest_libc.inc"
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Provided by the pinned Unicorn interpreter fork.
uc_err uc_embedder_set_block_exits(uc_engine *cpu, bool enabled);

enum { max_modules = 32, max_blocks = 128, max_depth = 8, max_total = 256 * 1024 * 1024,
       cdram_capacity = 128 * 1024 * 1024 };
static const uint32_t return_pc = 0x71000000;
static const uint32_t bad_address = 0x80020006u;
struct module { struct vita_image image; struct vita_player *owner; char path[256]; };
struct module_call { uc_context *caller; uint32_t resume, status, id, uid, caller_tls; int memory, preload; uint32_t sysmodule; };
struct module_stack { struct module_call calls[max_depth]; unsigned depth; };
struct block { uint32_t base, size, uid; int cdram; };
struct display { uint32_t size, base, pitch, format, width, height; };
struct parameter_lock { uint32_t owner, voice, module, buffer; };
// A FIOS overlay maps a path prefix (dst) onto another (src), as SceFios2User's sceFiosOverlay*02 calls describe.
struct fios_overlay { int32_t id; uint8_t type, order; char dst[292], src[292]; };
enum { fios_overlay_limit = 64 };

struct vita_player {
    uc_engine *cpu;
    struct module modules[max_modules];
    struct module_stack module_stacks[vita_task_limit];
    struct vita_threads threads;
    struct block blocks[max_blocks];
    unsigned module_count, mode;
    struct { unsigned id, sysmodule; } preloads[2];
    unsigned preload_count, next_preload;
    int bgm_acquired, bulk_memory;
    unsigned cpu_budget_us;
    uint32_t sku_flag;
    uint32_t language;                                           // SCE_SYSTEM_PARAM_LANG, from TEXEL_VITA_LANGUAGE
    uint8_t system_modules[0x56];
    unsigned stream_initializers[2];
    enum { import_exits, import_transient_exits, import_range, import_all } import_mode;
    size_t used, cdram_used, pixel_capacity;
    uint32_t next_module, next_block, next_uid, pc;
    uint64_t vblank, last_display_vblank, presentations;
    char executable[PATH_MAX], system[PATH_MAX], error[256], runtime_error[192];
    struct vita_pad pad;
    struct vita_sfo sfo;
    struct { uint32_t init[16], boot[10]; int ready; } app_util;
    struct { uint32_t sdk, language, enter_button, reserved[8]; } dialog_config;
    struct { uint32_t status; uint64_t finish_at; } trophy_dialog;
    struct { int ready, basic, score, pending; uint32_t callback, data; } np;
    struct { int initialized, control; uint32_t ssl_pool, http_pool; } network;
    struct vita_io io;
    struct { struct fios_overlay list[fios_overlay_limit]; unsigned count; int32_t next_id; } fios;
    struct vita_heap heap;
    struct parameter_lock parameters[64];
    struct vita_mspace *spaces;
    struct vita_mutex_table mutexes;
    struct vita_gxm gxm;
    struct vita_audio audio;
    struct vita_touch touch;
    struct vita_motion motion;
    struct display display;
    uint32_t *pixels;
    const struct vita_import *called;
};

static uint32_t reg(uc_engine *cpu, int id)
{
    uint32_t value = 0;
    uc_reg_read(cpu, id, &value);
    return value;
}

static void put(uc_engine *cpu, int id, uint32_t value) { uc_reg_write(cpu, id, &value); }

static uint32_t write_guest(uc_engine *cpu, uint32_t addr, const void *bytes, size_t size)
{
    if (!addr || size > UINT64_C(0x100000000) - addr || uc_mem_write(cpu, addr, bytes, size) != UC_ERR_OK) return bad_address;
    return 0;
}

static void entered_import(uc_engine *cpu, uint64_t pc, uint32_t size, void *context)
{
    (void)size;
    struct module *m = context;
    const struct vita_import *function = vita_find_import(&m->image, (uint32_t)pc);
    if (function) {
        m->owner->called = function;
        uc_emu_stop(cpu);
    }
}

static bool guest_memory_fault(uc_engine *cpu, uc_mem_type type, uint64_t address, int size, int64_t value, void *context)
{
    (void)value;
    struct vita_player *p = context;
    const char *action = (type == UC_MEM_WRITE_UNMAPPED || type == UC_MEM_WRITE_PROT) ? "write" :
                         (type == UC_MEM_FETCH_UNMAPPED || type == UC_MEM_FETCH_PROT) ? "fetch" : "read";
    snprintf(p->error, sizeof(p->error), "Vita CPU stopped at 0x%08X on a %d-byte %s at 0x%08llX.",
             reg(cpu, UC_ARM_REG_PC), size, action, (unsigned long long)address);
    return false;
}

static int link_import_stops(struct vita_player *p, struct module *added)
{
    if (p->import_mode == import_range || p->import_mode == import_all) {
        if (!added->image.count) return 1;
        uint64_t begin = p->import_mode == import_all ? 1 : added->image.imports[0].address;
        uint64_t end = p->import_mode == import_all ? 0 : added->image.imports[added->image.count - 1].address;
        uc_hook hook;
        return uc_hook_add(p->cpu, &hook, UC_HOOK_BLOCK, (void *)entered_import, added, begin, end) == UC_ERR_OK;
    }

    // An import is a guest stop address. Yield before the ARM stub can run,
    // including when a host timeslice happens to end at the very same address.
    size_t count = 1;
    for (unsigned i = 0; i <= p->module_count; ++i) count += p->modules[i].image.count;
    uint64_t *stops = calloc(count, sizeof(*stops));
    if (!stops) return 0;
    size_t at = 0;
    stops[at++] = return_pc;
    for (unsigned i = 0; i <= p->module_count; ++i) {
        const struct vita_image *image = &p->modules[i].image;
        for (size_t j = 0; j < image->count; ++j) stops[at++] = image->imports[j].address;
    }
    int transient = p->import_mode == import_transient_exits;
    uc_err status = transient ? uc_ctl_exits_enable(p->cpu) : uc_ctl_exits_enable_persistent(p->cpu);
    int ok = status == UC_ERR_OK && uc_ctl_set_exits(p->cpu, stops, count) == UC_ERR_OK &&
             (!transient || uc_ctl_flush_tb(p->cpu) == UC_ERR_OK);
    free(stops);
    return ok;
}

static int add_module(struct vita_player *p, int fd, const char *path)
{
    if (p->module_count >= max_modules) { snprintf(p->error, sizeof(p->error), "Too many loaded Vita modules."); return 0; }
    struct module *mod = &p->modules[p->module_count];
    if (!vita_load_image(p->cpu, fd, p->next_module, max_total - p->used, &mod->image, p->error, sizeof(p->error))) return 0;
    mod->owner = p;
    if (!link_import_stops(p, mod)) {
        vita_unload_image(p->cpu, &mod->image);
        snprintf(p->error, sizeof(p->error), "Could not link the Vita module imports.");
        return 0;
    }
    snprintf(mod->path, sizeof(mod->path), "%s", path);
    p->used += mod->image.mapped;
    // Choose a new arena only for images mapped into the relocatable-module region.
    for (unsigned i = 0; i < VITA_SEGMENTS; ++i) {
        const struct vita_segment *seg = &mod->image.segments[i];
        if (seg->mapped && seg->page >= p->next_module && seg->page < 0x60000000u) {
            uint64_t end = (uint64_t)seg->page + seg->mapped;
            if (end < 0x60000000u) p->next_module = (uint32_t)end;
        }
    }
    ++p->module_count;
    return 1;
}

static void preload_runtime(struct vita_player *p);

static struct module_stack *current_modules(struct vita_player *p)
{
    return &p->module_stacks[p->threads.active];
}

static uint32_t thread_id(struct vita_player *p)
{
    struct module_stack *stack = current_modules(p);
    return stack->depth ? stack->calls[stack->depth - 1].uid : p->threads.tasks[p->threads.active].id;
}

static uint64_t guest_time(const struct vita_player *p)
{
    return p->vblank * 1000000 / 60;
}

static int bind_module(struct vita_player *p, unsigned index)
{
    struct vita_image *added = &p->modules[index].image;
    int changed = 0;
    for (unsigned i = 0; i < p->module_count; ++i) {
        struct vita_image *resident = &p->modules[i].image;
        if (!vita_bind_variables(p->cpu, resident, added, &changed) ||
            (i != index && !vita_bind_variables(p->cpu, added, resident, &changed))) {
            snprintf(p->error, sizeof(p->error), "Could not link a Vita data symbol in %.26s.", added->name);
            return 0;
        }
    }
    if (changed && uc_ctl_flush_tb(p->cpu) != UC_ERR_OK) {
        snprintf(p->error, sizeof(p->error), "Could not update the Vita interpreter after linking a module.");
        return 0;
    }
    return 1;
}

struct vita_player *vita_player_open(const char *path, const char *system, char *error, size_t capacity)
{
    if (!path || strlen(path) >= PATH_MAX || (system && strlen(system) >= PATH_MAX)) {
        snprintf(error, capacity, "The Vita executable or system folder path is invalid.");
        return NULL;
    }
    struct vita_player *p = calloc(1, sizeof(*p));
    if (!p) { snprintf(error, capacity, "Could not allocate the Vita player."); return NULL; }
    const char *bulk = getenv("TEXEL_VITA_BULK_MEMORY");
    p->bulk_memory = !bulk || strcmp(bulk, "off");
    const char *budget = getenv("TEXEL_VITA_CPU_BUDGET_US");
    p->cpu_budget_us = budget && !strcmp(budget, "15000") ? 15000 : 16000;
    // The game language Texel chose (SCE_SYSTEM_PARAM_LANG: 0 Japanese, 1 US English ... 19 Turkish); US English otherwise.
    const char *language = getenv("TEXEL_VITA_LANGUAGE");
    char *language_end = NULL;
    unsigned long language_value = language && *language ? strtoul(language, &language_end, 10) : 1;
    p->language = language_end && *language_end == 0 && language_value <= 19 ? (uint32_t)language_value : 1;
    const char *scan = getenv("TEXEL_VITA_IMPORT_SCAN");
    if (scan && !strcmp(scan, "all")) p->import_mode = import_all;
    else if (scan && !strcmp(scan, "range")) p->import_mode = import_range;
    else if (scan && !strcmp(scan, "transient")) p->import_mode = import_transient_exits;
    snprintf(p->executable, sizeof(p->executable), "%s", path);
    if (system) snprintf(p->system, sizeof(p->system), "%s", system);
    if (!vita_start_cpu(&p->cpu, return_pc)) {
        snprintf(error, capacity, "Could not start the Vita CPU interpreter.");
        free(p);
        return NULL;
    }
    const char *block_exits = getenv("TEXEL_VITA_BLOCK_EXITS");
    // Fixed import addresses stop translation at the stub. The only memory
    // hook reports terminal faults, so a completed access never requests a stop.
    if (p->import_mode == import_exits && (!block_exits || strcmp(block_exits, "0"))) {
        if (uc_embedder_set_block_exits(p->cpu, true) != UC_ERR_OK) {
            snprintf(error, capacity, "Could not configure the Vita CPU exit checks.");
            uc_close(p->cpu);
            free(p);
            return NULL;
        }
    }
    vita_io_init(&p->io, path, system);
    uc_hook fault_hook;
    if (uc_hook_add(p->cpu, &fault_hook, UC_HOOK_MEM_INVALID, (void *)guest_memory_fault, p, 1, 0) != UC_ERR_OK) {
        snprintf(error, capacity, "Could not monitor Vita guest memory.");
        vita_player_close(p);
        return NULL;
    }
    size_t libc_pages = (sizeof(guest_libc) + 4095) & ~(size_t)4095;
    if (uc_mem_map(p->cpu, GUEST_LIBC_BASE, libc_pages, UC_PROT_READ | UC_PROT_EXEC) != UC_ERR_OK ||
        uc_mem_map(p->cpu, GUEST_LIBC_BSS, GUEST_LIBC_BSS_SIZE, UC_PROT_READ | UC_PROT_WRITE) != UC_ERR_OK ||
        uc_mem_write(p->cpu, GUEST_LIBC_BASE, guest_libc, sizeof(guest_libc)) != UC_ERR_OK) {
        snprintf(error, capacity, "Could not map the Vita C library.");
        vita_player_close(p);
        return NULL;
    }
    p->next_module = 0x40000000;
    p->next_block = 0x90000000;
    p->next_uid = 0x1000;
    int fd = open(path, O_RDONLY | O_NONBLOCK);
    int loaded = add_module(p, fd, "app0:eboot.bin");
    if (fd >= 0) close(fd);
    if (!loaded) {
        snprintf(error, capacity, "%s", p->error[0] ? p->error : "Could not start the Vita guest.");
        vita_player_close(p);
        return NULL;
    }
    p->sfo = vita_sfo_open(path);
    p->pc = p->modules[0].image.entry;
    if (!vita_threads_init(&p->threads, p->cpu, &p->modules[0].image, &p->used, max_total, &p->next_uid))
        snprintf(p->error, sizeof(p->error), "Could not initialize Vita thread-local memory.");
    else if (bind_module(p, 0)) preload_runtime(p);
    if (p->error[0]) {
        snprintf(error, capacity, "%s", p->error);
        vita_player_close(p);
        return NULL;
    }
    return p;
}

void vita_player_set_sku_flag(struct vita_player *p, uint32_t value)
{
    p->sku_flag = value;
}

int vita_player_set_save_root(struct vita_player *p, const char *directory)
{
    size_t size = 0;
    return p && vita_io_mount_save(&p->io, directory, vita_sfo_string(&p->sfo, 12, &size));
}

void vita_player_panel_touch(struct vita_player *p, unsigned port, int16_t x, int16_t y, int pressed)
{
    if (port > 1) return;
    struct vita_touch *t = &p->touch;
    if (pressed && !t->down[port]) t->id[port] = (t->id[port] + 1) & 127;
    t->down[port] = !!pressed;
    t->x[port] = (int16_t)(((int32_t)x + 32768) * 1919 / 65535);
    t->y[port] = (int16_t)((port ? 108 : 0) + ((int32_t)y + 32768) * (port ? 781 : 1087) / 65535);
}

void vita_player_touch(struct vita_player *p, int16_t x, int16_t y, int pressed)
{
    vita_player_panel_touch(p, 0, x, y, pressed);
}

void vita_player_close(struct vita_player *p)
{
    if (!p) return;
    for (unsigned t = 0; t < vita_task_limit; ++t) {
        struct module_stack *stack = &p->module_stacks[t];
        for (unsigned i = 0; i < stack->depth; ++i) uc_context_free(stack->calls[i].caller);
    }
    vita_motion_close(&p->motion);
    vita_audio_close(&p->audio);
    vita_gxm_close(&p->gxm);
    vita_threads_close(&p->threads);
    for (unsigned i = 0; i < p->module_count; ++i) vita_unload_image(p->cpu, &p->modules[i].image);
    uc_close(p->cpu);
    vita_heap_destroy(&p->heap);
    while (p->spaces) vita_mspace_destroy(&p->spaces, p->spaces->heap.base);
    vita_io_close(&p->io);
    free(p->sfo.bytes);
    free(p->pixels);
    free(p);
}

static void finish_call(struct vita_player *p, uint32_t result)
{
    put(p->cpu, UC_ARM_REG_R0, result);
    p->pc = reg(p->cpu, UC_ARM_REG_LR);
}

static void enter_module(struct vita_player *p, unsigned id, uint32_t argc, uint32_t argv, uint32_t status, int preload)
{
    if (!bind_module(p, id - 1)) return;
    struct module_stack *stack = current_modules(p);
    struct module_call *call = &stack->calls[stack->depth];
    *call = (struct module_call){.id = id, .status = status, .preload = preload,
        .caller_tls = reg(p->cpu, UC_ARM_REG_C13_C0_3), .uid = p->next_uid++,
        .resume = preload ? p->pc : reg(p->cpu, UC_ARM_REG_LR)};
    if (uc_context_alloc(p->cpu, &call->caller) != UC_ERR_OK || uc_context_save(p->cpu, call->caller) != UC_ERR_OK) {
        if (call->caller) uc_context_free(call->caller);
        snprintf(p->error, sizeof(p->error), "Could not save the caller of the Vita module.");
        return;
    }
    ++stack->depth;
    call->memory = vita_map_stack(&p->threads, call->uid, 0x100000);
    if (call->memory < 0) { snprintf(p->error, sizeof(p->error), "Could not allocate the Vita module startup stack."); return; }
    vita_enter_stack(&p->threads, (unsigned)call->memory);
    put(p->cpu, UC_ARM_REG_LR, return_pc);
    put(p->cpu, UC_ARM_REG_R0, argc);
    put(p->cpu, UC_ARM_REG_R1, argv);
    p->pc = p->modules[id - 1].image.entry;
}

static void start_next_preload(struct vita_player *p)
{
    if (p->next_preload < p->preload_count) {
        unsigned id = p->preloads[p->next_preload++].id;
        enter_module(p, id, 0, 0, 0, 1);
    }
}

static void preload_runtime(struct vita_player *p)
{
    const struct vita_image *main = &p->modules[0].image;
    static const struct { const char *name; uint32_t disabled; unsigned sysmodule; } runtimes[] = {
        {"libc.suprx", 0x00010000, 0}, {"libfios2.suprx", 0x00200000, 0x10}
    };
    int needed[2] = {0};
    for (size_t i = 0; i < main->count; ++i) {
        const char *library = main->imports[i].library;
        if (!strcmp(library, "SceLibc") || !strcmp(library, "SceLibstdcxx")) needed[0] = 1;
        if (!strcmp(library, "SceFios2")) needed[0] = needed[1] = 1;
    }
    const char *dirs[] = {"app0:sce_module/", "vs0:sys/external/"};
    for (unsigned i = 0; i < 2; ++i) {
        if (!needed[i] || (main->preload_disabled & runtimes[i].disabled)) continue;
        for (unsigned j = 0; j < 2; ++j) {
            char path[80];
            snprintf(path, sizeof(path), "%s%s", dirs[j], runtimes[i].name);
            int fd = vita_open_module(path, p->executable, p->system[0] ? p->system : NULL);
            if (fd < 0) continue;
            int loaded = add_module(p, fd, path);
            close(fd);
            if (loaded) {
                if (!i) p->runtime_error[0] = 0;
                p->preloads[p->preload_count].id = p->module_count;
                p->preloads[p->preload_count++].sysmodule = runtimes[i].sysmodule;
                break;
            }
            if (!i) snprintf(p->runtime_error, sizeof(p->runtime_error), "Texel could not load libc.suprx. %.144s", p->error);
            p->error[0] = 0; // Games using only implemented services can still run.
        }
    }
    start_next_preload(p);
}

static void start_module(struct vita_player *p, uint32_t path_address, uint32_t argc, uint32_t argv)
{
    char guest[256];
    if (!vita_read_string(p->cpu, path_address, guest, sizeof(guest))) { finish_call(p, bad_address); return; }
    for (unsigned i = 0; i < p->module_count; ++i) {
        if (!strcmp(guest, p->modules[i].path)) { finish_call(p, i + 1); return; }
    }
    int fd = vita_open_module(guest, p->executable, p->system[0] ? p->system : NULL);
    if (fd < 0) { finish_call(p, 0x80010002u); return; }
    if (current_modules(p)->depth >= max_depth) { close(fd); snprintf(p->error, sizeof(p->error), "Vita module startup nesting limit reached."); return; }
    uint32_t status, sp = reg(p->cpu, UC_ARM_REG_SP);
    if (uc_mem_read(p->cpu, (uint64_t)sp + 4, &status, sizeof(status)) != UC_ERR_OK) {
        close(fd); finish_call(p, bad_address); return;
    }
    int loaded = add_module(p, fd, guest);
    close(fd);
    if (loaded) enter_module(p, p->module_count, argc, argv, status, 0);
}

static void return_from_module(struct vita_player *p)
{
    struct module_stack *stack = current_modules(p);
    if (!stack->depth) {
        uint32_t finished=thread_id(p);
        vita_thread_exit(&p->threads, reg(p->cpu, UC_ARM_REG_R0), guest_time(p), 0);
        vita_gxm_queue_done(&p->gxm,&p->threads,finished);
        return;
    }
    struct module_call *call = &stack->calls[--stack->depth];
    uint32_t value = reg(p->cpu, UC_ARM_REG_R0);
    uc_context_restore(p->cpu, call->caller);
    uc_context_free(call->caller);
    vita_unmap_stack(&p->threads, (unsigned)call->memory);
    put(p->cpu, UC_ARM_REG_C13_C0_3, call->caller_tls);
    p->pc = call->resume;
    if (call->sysmodule) {
        p->system_modules[call->sysmodule] = value == 0;
        put(p->cpu, UC_ARM_REG_R0, value ? 0x805a10ffu : 0);
        return;
    }
    if (call->preload) {
        if (value != 0) {
            snprintf(p->error, sizeof(p->error), "Vita module %.27s did not stay resident (0x%08X).", p->modules[call->id-1].image.name, value);
        } else {
            unsigned sysmodule = p->preloads[p->next_preload-1].sysmodule;
            if (sysmodule) p->system_modules[sysmodule] = 1;
            start_next_preload(p);
        }
        return;
    }
    uint32_t status_error = call->status ? write_guest(p->cpu, call->status, &value, sizeof(value)) : 0;
    put(p->cpu, UC_ARM_REG_R0, status_error ? status_error : call->id);
}

static void sysmodule_service(struct vita_player *p, uint32_t nid, uint32_t id)
{
    static const char *const filenames[0x56] = {
        [2]="libhttp", [3]="libssl", [6]="libfiber", [0x0b]="libngs", [0x0e]="libpgf", [0x0f]="apputil",
        [0x10]="libfios2", [0x11]="libime", [0x12]="np_basic", [0x13]="libsystemgesture",
        [0x14]="liblocation", [0x15]="np", [0x4c]="avplayer"
    };
    if (!id || id >= sizeof(p->system_modules)) { finish_call(p, 0x805a1000u); return; }
    if (nid == 0x53099b7a) { finish_call(p, p->system_modules[id] == 1 ? 0 : 0x805a1001u); return; }
    if (nid == 0x31d87805) {
        if (p->system_modules[id] != 1) { finish_call(p, 0x805a1001u); return; }
        p->system_modules[id] = 0;
        finish_call(p, 0);
        return;
    }
    if (p->system_modules[id] == 1 || id == 0x0f || id == 0x13 || id == 0x15) {
        p->system_modules[id] = 1;
        finish_call(p, 0);
        return;
    }
    if (p->system_modules[id] == 2) { // Another guest thread is starting this module.
        vita_thread_sleep(&p->threads, (p->vblank + 1) * 1000000 / 60);
        p->pc = reg(p->cpu, UC_ARM_REG_PC) | ((reg(p->cpu, UC_ARM_REG_CPSR) >> 5) & 1);
        return;
    }
    const char *name = filenames[id];
    if (name && current_modules(p)->depth < max_depth) {
        const char *dirs[] = {"app0:sce_module/", "vs0:sys/external/"};
        for (unsigned j = 0; j < 2; ++j) {
            char path[96];
            snprintf(path,sizeof(path),"%s%s.suprx",dirs[j],name);
            for (unsigned i=0;i<p->module_count;++i) {
                if (!strcmp(p->modules[i].path,path)) { p->system_modules[id]=1; finish_call(p,0); return; }
            }
            int fd = vita_open_module(path,p->executable,p->system[0] ? p->system : NULL);
            if (fd < 0) continue;
            int loaded = add_module(p,fd,path);
            close(fd);
            if (!loaded) {
                if (j == 0) return;
                // An optional firmware image can still be protected. Use the built-in
                // service or return the module-load error to the calling game.
                p->error[0] = 0;
                continue;
            }
            struct module_stack *stack = current_modules(p);
            unsigned depth = stack->depth;
            enter_module(p,p->module_count,0,0,0,0);
            if (stack->depth > depth) { stack->calls[depth].sysmodule=id; p->system_modules[id]=2; }
            return;
        }
    }
    if (id == 0x0b) { // The built-in NGS interface is available when there is no guest module.
        p->system_modules[id] = 1;
        finish_call(p, 0);
    } else finish_call(p, 0x805a10ffu);
}

static uint32_t alloc_block(struct vita_player *p, uint32_t type, uint32_t size)
{
    int cdram = type == 0x09404060 || type == 0x09408040 || type == 0x09408060;
    size_t remaining = cdram ? cdram_capacity - p->cdram_used : max_total - p->used;
    uint64_t bytes = ((uint64_t)size + 4095) & ~UINT64_C(4095);
    if (!bytes || bytes > remaining || (uint64_t)p->next_block + bytes > 0xf0000000u) return 0x80024502u;
    for (unsigned i = 0; i < max_blocks; ++i) {
        if (p->blocks[i].uid) continue;
        uint32_t protection = type == 0x09408040 ? UC_PROT_READ : UC_PROT_READ | UC_PROT_WRITE;
        if (uc_mem_map(p->cpu, p->next_block, bytes, protection) != UC_ERR_OK) return 0x80024502u;
        p->blocks[i] = (struct block){p->next_block, (uint32_t)bytes, p->next_uid++, cdram};
        p->next_block += (uint32_t)bytes;
        if (cdram) p->cdram_used += bytes;
        else p->used += bytes;
        return p->blocks[i].uid;
    }
    return 0x80024502u;
}

static uint32_t block_action(struct vita_player *p, uint32_t uid, uint32_t destination, int release)
{
    for (unsigned i = 0; i < max_blocks; ++i) {
        struct block *b = &p->blocks[i];
        if (!b->uid || b->uid != uid) continue;
        if (!release) return write_guest(p->cpu, destination, &b->base, sizeof(b->base));
        if (uc_mem_unmap(p->cpu, b->base, b->size) != UC_ERR_OK) return bad_address;
        if (b->cdram) p->cdram_used -= b->size;
        else p->used -= b->size;
        b->uid = 0;
        return 0;
    }
    return 0x80024501u;
}

static uint32_t set_display(struct vita_player *p, uint32_t address, uint32_t sync)
{
    if (!address) { p->display.base = 0; return 0; }
    struct display d;
    if (uc_mem_read(p->cpu, address, &d, sizeof(d)) != UC_ERR_OK) return 0x80290002u;
    if (d.size < sizeof(d) || d.size > 28) return 0x80290001u;
    if (sync > 1) return 0x80290006u;
    if (d.format) return 0x80290003u;
    if (d.width < 480 || d.height < 272 || d.width > 1920 || d.height > 1088) return 0x80290005u;
    if (d.pitch < d.width || d.pitch > 4096) return 0x80290004u;
    if (!d.base || (uint64_t)d.base + ((uint64_t)(d.height - 1) * d.pitch + d.width) * 4 > UINT64_C(0x100000000)) return 0x80290002u;
    p->display = d;
    p->last_display_vblank = p->vblank;
    ++p->presentations;
    return 0;
}

uint64_t vita_player_presentations(const struct vita_player *p)
{
    return p->presentations;
}

static uint32_t read_pad(struct vita_player *p, uint32_t port, uint32_t address, uint32_t count)
{
    if (port > 1) return 0x80340020u;
    if (!count || count > 64) return 0x80340001u;
    struct sample { uint64_t time; struct vita_pad pad; uint8_t reserved[16]; };
    _Static_assert(sizeof(struct sample) == 32, "SceCtrlData layout");
    struct sample sample = { .time = p->vblank * 1000000 / 60, .pad = p->pad };
    if (!p->mode) sample.pad.lx = sample.pad.ly = sample.pad.rx = sample.pad.ry = 128;
    uint32_t err = write_guest(p->cpu, address, &sample, sizeof(sample));
    return err ? err : 1; // One buffered sample is available for this refresh.
}

static uint32_t module_list(struct vita_player *p, uint32_t ids, uint32_t count_ptr)
{
    uint32_t capacity = 0;
    if (!count_ptr || uc_mem_read(p->cpu, count_ptr, &capacity, 4) != UC_ERR_OK) return bad_address;
    uint32_t count = p->module_count;
    if (ids) {
        if (count > capacity) count = capacity;
        uint32_t handles[max_modules];
        for (unsigned i = 0; i < count; ++i) handles[i] = i + 1 == p->module_count ? 1 : i + 2;
        if (write_guest(p->cpu, ids, handles, count * sizeof(*handles))) return bad_address;
    }
    return write_guest(p->cpu, count_ptr, &count, sizeof(count));
}

static uint32_t module_info(struct vita_player *p, uint32_t uid, uint32_t destination)
{
    struct segment_info { uint32_t size, flags, base, memory, file, reserved; };
    struct module_info {
        uint32_t size, id, attributes;
        char name[28];
        uint32_t reserved, start, stop, exit, exidx_top, exidx_end, extab_top, extab_end, tls, tls_file, tls_size;
        char path[256];
        struct segment_info segments[4];
        uint32_t state;
    };
    _Static_assert(sizeof(struct module_info) == 0x1b8, "SceKernelModuleInfo ABI");
    if (!uid || uid > p->module_count) return 0x8002d082u;
    const struct module *m = &p->modules[uid - 1];
    const struct vita_image *image = &m->image;
    struct module_info info = {.size = sizeof(info), .id = uid, .attributes = image->attributes,
        .start = image->entry, .stop = image->stop, .exidx_top = image->exidx_top, .exidx_end = image->exidx_end,
        .extab_top = image->extab_top, .extab_end = image->extab_end, .tls = image->tls,
        .tls_file = image->tls_file, .tls_size = image->tls_size};
    memcpy(info.name, image->name, sizeof(info.name));
    snprintf(info.path, sizeof(info.path), "%s", m->path);
    for (unsigned i = 0; i < 4; ++i) {
        const struct vita_segment *seg = &image->segments[i];
        if (!seg->size) continue;
        uint32_t flags = ((seg->protection & UC_PROT_READ) ? 4 : 0) | (seg->protection & UC_PROT_WRITE) | ((seg->protection & UC_PROT_EXEC) ? 1 : 0);
        info.segments[i] = (struct segment_info){24, flags, seg->address, seg->size, seg->filesz, 0};
    }
    return write_guest(p->cpu, destination, &info, sizeof(info));
}

static int imports_standard_stream(const struct vita_player *p, int wide)
{
    for (unsigned i = 0; i < p->module_count; ++i) {
        const struct vita_image *image = &p->modules[i].image;
        for (size_t j = 0; j < image->variable_count; ++j) {
            const struct vita_var_import *v = &image->variables[j];
            if (v->bound) continue;
            switch (v->nid) {
            case 0x768f2944: case 0x14b35a37: case 0xd361a52a: case 0xb3867bb4:
                if (!wide) return 1;
                break;
            case 0x8054bc8e: case 0x8b2001f7: case 0x8e04c18c: case 0x4f726424:
                if (wide) return 1;
                break;
            }
        }
    }
    return 0;
}

static void *data_span(struct vita_player *p, uint32_t address, uint32_t length, unsigned permissions)
{
    if (p->heap.memory && address >= p->heap.base && address - p->heap.base < p->heap.mapped &&
        length <= p->heap.mapped - (address - p->heap.base)) {
        return p->heap.memory + (address - p->heap.base);
    }
    return uc_embedder_ram_view(p->cpu, address, length, permissions);
}

static bool bulk_memory_call(struct vita_player *p, uint32_t nid, uint32_t a, uint32_t b, uint32_t length)
{
    unsigned char *dest;
    const unsigned char *src;
    uint32_t result = a;
    switch (nid) {
    case 0x6dc1f0d8: case 0x632980d7:
        dest = data_span(p, a, length, UC_PROT_WRITE);
        if (!dest) return false;
        memset(dest, (unsigned char)b, length);
        break;
    case 0x7205bfdb: case 0x14e9dbd7: case 0xaf5c218d: case 0x736753c8:
    case 0x7747f6d7: case 0x9cc2bfdf: {
        bool compare = nid == 0x7747f6d7 || nid == 0x9cc2bfdf;
        dest = data_span(p, a, length, compare ? UC_PROT_READ : UC_PROT_WRITE);
        src = data_span(p, b, length, UC_PROT_READ);
        if (!dest || !src) return false;
        if (compare) {
            result = 0;
            if (memcmp(dest, src, length)) {
                size_t i = 0;
                while (dest[i] == src[i]) ++i;
                result = (uint32_t)((int)dest[i] - (int)src[i]);
            }
        } else memmove(dest, src, length);
        break;
    }
    default: return 0;
    }
    finish_call(p, result);
    return 1;
}

static int ensure_heap(struct vita_player *p)
{
    return vita_heap_init(&p->heap, p->cpu, &p->used, max_total);
}

static bool set_uniform_in_ram(struct vita_player *p, uint32_t buffer, uint32_t parameter, uint32_t offset)
{
    uint32_t count = reg(p->cpu, UC_ARM_REG_R3), sp = reg(p->cpu, UC_ARM_REG_SP);
    const void *descriptor = uc_embedder_ram_view(p->cpu, parameter, sizeof(struct parameter), UC_PROT_READ);
    const void *argument = uc_embedder_ram_view(p->cpu, sp, sizeof(uint32_t), UC_PROT_READ);
    if (!descriptor || !argument || !count) return false;
    struct parameter info;
    uint32_t source;
    memcpy(&info, descriptor, sizeof(info));
    memcpy(&source, argument, sizeof(source));
    if (!source || (source & 3) || !buffer || info.resource > 65535 ||
        info.array_size > 65536 || count > 4 * info.array_size) return false;

    // Each vector occupies at most 16 bytes, including Vita array padding.
    // Leave overlapping spans and memory outside ordinary RAM to the guest.
    size_t capacity = 4 * info.resource + 16 * info.array_size;
    size_t bytes = (size_t)count * sizeof(float);
    if (source < (uint64_t)buffer + capacity && buffer < (uint64_t)source + bytes) return false;
    const float *values = uc_embedder_ram_view(p->cpu, source, bytes, UC_PROT_READ);
    uint8_t *dest = uc_embedder_ram_view(p->cpu, buffer, capacity, UC_PROT_WRITE);
    if (!values || ((uintptr_t)values % _Alignof(float)) || !dest) return false;
    finish_call(p, vita_uniform_store(dest, &info, offset, count, values));
    return true;
}


// Applies the overlays whose order is in [low, high], lowest order first, each replacing a matching dst prefix.
static void fios_resolve(const struct vita_player *p, char *path, size_t capacity, uint32_t low, uint32_t high)
{
    for (unsigned i = 0; i < p->fios.count; ++i) {
        const struct fios_overlay *o = &p->fios.list[i];
        size_t prefix = strlen(o->dst);
        if (o->order < low || o->order > high || !prefix || strncmp(path, o->dst, prefix)) continue;
        char resolved[1024];
        snprintf(resolved, sizeof(resolved), "%s%s", o->src, path + prefix);
        snprintf(path, capacity, "%s", resolved);
    }
}

// sceFiosOverlayResolveSync02 and ResolveWithRangeSync02: write the resolved path, cut to max_path bytes.
static uint32_t fios_resolve_call(struct vita_player *p, uint32_t in, uint32_t out, uint32_t max_path,
                                  uint32_t low, uint32_t high)
{
    char path[1024];
    if (!out || !max_path || !vita_read_string(p->cpu, in, path, sizeof(path))) return bad_address;
    fios_resolve(p, path, sizeof(path), low, high);
    size_t length = strlen(path) + 1;
    if (length > max_path) { length = max_path; path[length - 1] = 0; }
    return write_guest(p->cpu, out, path, length);
}

static struct fios_overlay *fios_find(struct vita_player *p, int32_t id, unsigned *index)
{
    for (unsigned i = 0; i < p->fios.count; ++i)
        if (p->fios.list[i].id == id) { if (index) *index = i; return &p->fios.list[i]; }
    return NULL;
}

// Keeps the list sorted by order; among equal orders the newest comes first.
static void fios_insert(struct vita_player *p, struct fios_overlay overlay)
{
    unsigned at = 0;
    while (at < p->fios.count && p->fios.list[at].order < overlay.order) ++at;
    memmove(&p->fios.list[at + 1], &p->fios.list[at], (p->fios.count - at) * sizeof(overlay));
    p->fios.list[at] = overlay;
    p->fios.count++;
}

static void service(struct vita_player *p, const struct vita_import *function)
{
    for (unsigned i = 0; i < p->module_count; ++i) {
        uint32_t target = vita_find_export(&p->modules[i].image, function);
        if (target) {
            // These three standard libc calls return the destination. Other
            // exports and buffers with guest-visible side effects run in ARM.
            uint32_t nid = function->nid;
            if (p->bulk_memory && (nid == 0x7205bfdb || nid == 0xaf5c218d || nid == 0x6dc1f0d8) &&
                !strcmp(function->library, "SceLibc") && !strcmp(p->modules[i].image.name, "SceLibc") &&
                bulk_memory_call(p, nid, reg(p->cpu, UC_ARM_REG_R0), reg(p->cpu, UC_ARM_REG_R1),
                                 reg(p->cpu, UC_ARM_REG_R2))) return;
            p->pc = target;
            return;
        }
    }
    uint32_t a = reg(p->cpu, UC_ARM_REG_R0), b = reg(p->cpu, UC_ARM_REG_R1), c = reg(p->cpu, UC_ARM_REG_R2);
    uint32_t result = 0;
    uint32_t implementation = guest_libc_entry(function->nid);
    if (implementation) {
        if (p->bulk_memory && function->nid == 0x65dd0c84 && set_uniform_in_ram(p, a, b, c)) return;
        if (p->bulk_memory && bulk_memory_call(p, function->nid, a, b, c)) return;
        p->pc = implementation;
        return;
    }
    switch (function->nid) {
    case 0x5e60b2b3: case 0x5ed60dee: case 0x65d88619: case 0x3483e01d:
    case 0xabb11cf9: case 0x90dd73c3: case 0x579c349b: case 0x3794ed15: {
        // Every C++ translation unit can construct one of these even if the program
        // never uses an iostream. Actual stream objects must come from a guest runtime.
        uint32_t nid = function->nid;
        int wide = nid == 0xabb11cf9 || nid == 0x90dd73c3 || nid == 0x579c349b || nid == 0x3794ed15;
        int construct = nid == 0x5e60b2b3 || nid == 0x5ed60dee || nid == 0xabb11cf9 || nid == 0x90dd73c3;
        if (imports_standard_stream(p, wide)) {
            snprintf(p->error, sizeof(p->error), "This game accesses Vita C++ standard stream objects. %.180s", p->runtime_error);
            return;
        }
        unsigned *count = &p->stream_initializers[wide];
        if (construct && *count != UINT_MAX) ++*count;
        if (!construct && *count) --*count;
        result = a;
        break;
    }
    case 0xd0310e31: case 0x4ed1056f: case 0xd18e461d: { // ARM C++ guard acquire, release, abort
        uint32_t guard;
        if (uc_mem_read(p->cpu, a, &guard, sizeof(guard)) != UC_ERR_OK) { result = bad_address; break; }
        if (function->nid == 0xd0310e31) {
            if (guard & 1) break;
            if (guard & 0x100) { snprintf(p->error, sizeof(p->error), "Recursive Vita C++ static initialization."); return; }
            guard |= 0x100;
            result = 1;
        } else {
            guard &= ~0x100u;
            if (function->nid == 0x4ed1056f) guard |= 1;
        }
        uint32_t failure = write_guest(p->cpu, a, &guard, sizeof(guard));
        if (failure) result = failure;
        break;
    }
    case 0x45cf2a73: case 0x79a121d1: case 0x14ef65a0: case 0x9dcf50f5: case 0xe0ac8776: case 0xe9b572b7:
        // Vita3K exposes no voice definitions with NGS mixing disabled.
        result=0; break;
    case 0x477318c0: case 0x6ce8b36f: { // NGS disabled, Vita3K's one-byte work area.
        uint32_t location = function->nid==0x477318c0 ? c : b;
        uint32_t bytes = 1;
        result=write_guest(p->cpu,location,&bytes,4);
        break;
    }
    case 0x0a92e4ec: case 0xed14cf4a: case 0xfe1a98e9: case 0xd668b49c: {
        // A muted graph has no active DSP rack, voice, or routing handles.
        uint32_t out = function->nid==0xfe1a98e9 ? c :
                       function->nid==0xd668b49c ? b : reg(p->cpu,UC_ARM_REG_R3);
        uint32_t handle = 0;
        result=write_guest(p->cpu,out,&handle,4);
        break;
    }
    case 0x98703dbc: case 0x5551410d: { // Muted patches have zero channels and voices are idle.
        const uint32_t empty[6]={0};
        if (b) result=write_guest(p->cpu,b,empty,sizeof(empty));
        if (!result && c && function->nid==0x98703dbc) result=write_guest(p->cpu,c,empty,20);
        break;
    }
    case 0xc9b8c0b4: {
        uint32_t size=reg(p->cpu,UC_ARM_REG_R3);
        if (size>65536 || !vita_guest_access(p->cpu,c,size,UC_PROT_WRITE)) {result=0x804a0002;break;}
        uint8_t empty[256]={0};
        for (uint32_t off=0;off<size;off+=sizeof(empty)) {
            size_t len=size-off<sizeof(empty) ? size-off : sizeof(empty);
            if ((result=write_guest(p->cpu,c+off,empty,len))) break;
        }
        break;
    }
    case 0xab6bef8f: {                                           // sceNgsVoiceLockParams
        uint32_t out = reg(p->cpu, UC_ARM_REG_R3);
        if (!vita_guest_access(p->cpu, out, 8, UC_PROT_WRITE)) { result = 0x804a0002u; break; }
        result = 0x804a0001u;
        if (!ensure_heap(p)) break;
        for (unsigned i = 0; i < sizeof(p->parameters)/sizeof(*p->parameters); ++i) {
            if (p->parameters[i].buffer) continue;
            uint32_t address = vita_heap_alloc(&p->heap, 4096, 16, 1);
            if (!address) break;
            // Vita3K's muted graph returns a ten-byte parameter buffer in a page-sized allocation.
            uint32_t info[2] = {address, 10};
            if (write_guest(p->cpu, out, info, sizeof(info))) { vita_heap_free(&p->heap, address); break; }
            p->parameters[i] = (struct parameter_lock){thread_id(p), a, b, address};
            result = 0;
            break;
        }
        break;
    }
    case 0x3d46d8a7: {                                           // sceNgsVoiceUnlockParams
        for (unsigned i = 0; i < sizeof(p->parameters)/sizeof(*p->parameters); ++i) {
            struct parameter_lock *lock = &p->parameters[i];
            if (lock->buffer && lock->owner == thread_id(p) && lock->voice == a && lock->module == b) {
                vita_heap_free(&p->heap, lock->buffer);
                *lock = (struct parameter_lock){0};
                break;
            }
        }
        break;
    }
    case 0x4cbe08f3:                                             // The muted graph has no invalid parameters.
    case 0x4a25bebc: case 0x684f080c: case 0x0e291aad: case 0x1ddbebeb: case 0x24e909a8:
    case 0x54cfb981: case 0xa0f5402d: case 0xbb13373d: case 0xd7786e99: case 0xfa0a0f34: case 0x9ab87e71:
        // Muted NGS scheduling and routing operations do not produce samples.
        result=0; break;
    case 0x2a9fa501:
        result = vita_audio_at9_section(p->cpu, a, b, c, reg(p->cpu, UC_ARM_REG_R3));
        break;
    case 0x5bc341e4:
        result=vita_audio_open(&p->audio,&p->next_uid,a,b,c,reg(p->cpu,UC_ARM_REG_R3)); break;
    case 0x28034ac9: case 0xbdb32767: case 0xaf32cb1d:
        result = vita_motion_service(&p->motion, p->cpu, function->nid, a, guest_time(p)); break;
    case 0x02db3f5f: case 0x64167f11: case 0x69e2e6b5: {
        int retry=0;
        result=vita_audio_service(&p->audio,p->cpu,function->nid,a,b,c,&retry);
        if (retry) {
            vita_thread_sleep(&p->threads,(p->vblank+1)*1000000/60);
            p->pc=function->address | ((reg(p->cpu,UC_ARM_REG_CPSR)>>5)&1);
            return;
        }
        break;
    }
    case 0x34516838: case 0x4ebc6977: case 0x56f5cba5: case 0xb397aa24:
    case 0xbfe0f28f: case 0xc49fd33f: case 0xc8d2a4de: case 0xd55c6f4c: case 0xff142071:
        // This player has no trophy database. Let titles run their normal no-trophies path.
        result=0x80551601; break;
    case 0xeb03e265: case 0xea3cc286: { // sceNetInit / sceNetTerm
        uint32_t config[3];
        if (function->nid == 0xea3cc286) {
            if (!p->network.initialized) result = 0x804101c8u;
            p->network.initialized = 0;
        } else if (p->network.initialized) result = 0x80410110u;
        else if (!a || uc_mem_read(p->cpu, a, config, sizeof(config)) != UC_ERR_OK ||
                 (int32_t)config[1] < 0x4000 || config[2] ||
                 !vita_guest_access(p->cpu, config[0], config[1], UC_PROT_WRITE)) result = 0x80410116u;
        else p->network.initialized = 1;
        if (result) {
            uint32_t address = reg(p->cpu, UC_ARM_REG_C13_C0_3) - vita_kernel_tls_size + 0x40 * sizeof(uint32_t);
            uint32_t error_number = result & 0xff;
            write_guest(p->cpu, address, &error_number, sizeof(error_number));
        }
        break;
    }
    case 0x495ca1db:                                           // sceNetCtlInit
        if (p->network.control) result = 0x80412102u;
        else p->network.control = 1;
        break;
    case 0xcd188648: p->network.control = 0; break;            // sceNetCtlTerm
    case 0x6d26ac68: {                                         // sceNetCtlInetGetState
        const uint32_t disconnected = 0;
        if (!p->network.control) result = 0x80412101u;
        else if (!a || write_guest(p->cpu, a, &disconnected, sizeof(disconnected))) result = 0x80412107u;
        break;
    }
    case 0x3c733316:                                           // sceSslInit
    case 0x214926d9: {                                         // sceHttpInit
        int ssl = function->nid == 0x3c733316;
        uint32_t *pool = ssl ? &p->network.ssl_pool : &p->network.http_pool;
        if (*pool) result = ssl ? 0x80435020u : 0x80431020u;
        else if (!a) result = ssl ? 0x804351feu : 0x804311feu;
        else *pool = a;
        break;
    }
    case 0x03ce6e3a:                                           // sceSslTerm
    case 0xc9076666: {                                         // sceHttpTerm
        int ssl = function->nid == 0x03ce6e3a;
        uint32_t *pool = ssl ? &p->network.ssl_pool : &p->network.http_pool;
        if (!*pool) result = ssl ? 0x80435001u : 0x80431001u;
        *pool = 0;
        break;
    }
    case 0x04d9f484: {                                         // sceNpInit
        uint32_t config[3];
        if (p->np.ready) result = 0x80550001u;
        else if (a && (uc_mem_read(p->cpu, a, config, sizeof(config)) != UC_ERR_OK ||
                       (config[0] && !vita_guest_access(p->cpu, config[0], 12, UC_PROT_READ))))
            result = 0x80550003u;
        else p->np.ready = 1;
        break;
    }
    case 0x19e40ae1:                                           // sceNpTerm
        memset(&p->np, 0, sizeof(p->np));
        break;
    case 0xefb91a99: p->np.basic = 1; break;                   // sceNpBasicInit
    case 0x389bcb3b: p->np.basic = 0; break;                   // sceNpBasicTerm
    case 0x0433069f: p->np.score = 1; break;                   // sceNpScoreInit
    case 0x2050f98f: p->np.score = 0; break;                   // sceNpScoreTerm
    case 0x5685f225: // sceNpScoreCreateTitleCtx requires an online NP identity
        result = p->np.score ? 0x80550509u : 0x80550002u;
        break;
    case 0xbecd35c8: // sceCommonDialogSetConfigParam
        if (!a) result = 0x80020402u;
        else if (!vita_guest_access(p->cpu, a, sizeof(p->dialog_config), UC_PROT_READ) ||
                 uc_mem_read(p->cpu, a, &p->dialog_config, sizeof(p->dialog_config)) != UC_ERR_OK) result = 0x80020403u;
        break;
    case 0x9e2c02c9: { // sceNpTrophySetupDialogInit
        uint32_t options;
        if (p->trophy_dialog.status) result = 0x80020401u;
        else if (!a || !vita_guest_access(p->cpu, a, 0x58, UC_PROT_READ) ||
                 uc_mem_read(p->cpu, (uint64_t)a + 0x54, &options, sizeof(options)) != UC_ERR_OK) result = 0x80020403u;
        else {
            p->trophy_dialog.status = 1;
            p->trophy_dialog.finish_at = p->vblank + ((options & 1) ? 180 : 1);
        }
        break;
    }
    case 0xc3a59547: result = p->trophy_dialog.status; break;
    case 0x4107019e: case 0x6e258046: case 0x8027292a:
        result = 0; break; // No message, save-data, or network-check dialog has been opened.
    case 0xa81082dd: // sceNpTrophySetupDialogTerm
        if (!p->trophy_dialog.status) result = 0x80020411u;
        else if (p->trophy_dialog.status != 2) result = 0x80020410u;
        else p->trophy_dialog.status = 0;
        break;
    case 0x90530f2f: // sceCommonDialogUpdate
        if (!a) result = 0x80020402u;
        else if (!vita_guest_access(p->cpu, a, 0x60, UC_PROT_READ)) result = 0x80020403u;
        else if (p->trophy_dialog.status == 1 && p->vblank >= p->trophy_dialog.finish_at) p->trophy_dialog.status = 2;
        break;
    case 0x54060df6: {                                         // sceNpGetServiceState
        const uint32_t signed_out = 1;
        if (!p->np.ready) result = 0x80550002u;
        else if (!a || write_guest(p->cpu, a, &signed_out, sizeof(signed_out))) result = 0x80550003u;
        break;
    }
    case 0x3c94b4b4:                                           // sceNpManagerGetNpId
        result = p->np.ready ? 0x80550509u : 0x80550502u;
        break;
    case 0x44239c35:                                           // sceNpRegisterServiceStateCallback
        if (!p->np.ready) result = 0x80550002u;
        else if (!a || !vita_guest_access(p->cpu, a & ~1u, (a & 1) ? 2 : 4, UC_PROT_EXEC))
            result = 0x80550003u;
        else { p->np.callback = a; p->np.data = b; p->np.pending = 1; }
        break;
    case 0x3b0ae9a9:                                           // sceNpCheckCallback
        if (!p->np.ready) result = 0x80550002u;
        else if (p->np.pending) {
            p->np.pending = 0;
            put(p->cpu, UC_ARM_REG_R0, p->np.callback);
            put(p->cpu, UC_ARM_REG_R1, p->np.data);
            p->pc = GUEST_NOTIFY_NP_OFFLINE;
            return;
        }
        break;
    case 0xd9e6e56c:                                           // sceNpUnregisterServiceStateCallback
        p->np.callback = p->np.data = 0;
        p->np.pending = 0;
        break;
    case 0xafceab96: // Acquire the title's exclusive background music port.
        if (p->bgm_acquired) result=0x80803000;
        else p->bgm_acquired=1;
        break;
    case 0xf3717e37: p->bgm_acquired=0; break;
    case 0xdaffe671: {                                           // sceAppUtilInit
        uint32_t init[16], boot[10];
        if (!a || !b || uc_mem_read(p->cpu, a, init, sizeof(init)) != UC_ERR_OK ||
            uc_mem_read(p->cpu, b, boot, sizeof(boot)) != UC_ERR_OK) { result = 0x80100600u; break; }
        memcpy(p->app_util.init, init, sizeof(init));
        memcpy(p->app_util.boot, boot, sizeof(boot));
        p->app_util.ready = 1;
        break;
    }
    case 0x607647ba: case 0xd1c6ab8e: {                          // sceAppUtilSaveDataDataSave / Remove
        int remove = function->nid == 0xd1c6ab8e;
        uint32_t required = 0;
        if (!p->app_util.ready) result = 0x80100601u;
        else if (!remove && uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), &required, sizeof(required)) != UC_ERR_OK)
            result = 0x80100600u;
        else result = vita_io_save_data(&p->io, p->cpu, remove, a, b, c, required);
        break;
    }
    case 0x93f0d89f:                                             // sceAppUtilSaveDataSlotGetParam
        result = p->app_util.ready ? vita_io_read_save_slot(&p->io, p->cpu, a, b) : 0x80100601u;
        break;
    case 0xcd7fd67a:                                             // sceAppUtilAppParamGetInt
        if (a != 0) result = 0x80100600u;
        else if (!b) result = 0x80100601u;
        else if (write_guest(p->cpu, b, &p->sku_flag, sizeof(p->sku_flag))) result = 0x80100600u;
        break;
    case 0x5dfb9ca0: {                                           // sceAppUtilSystemParamGetInt
        if (!p->app_util.ready) { result = 0x80100601u; break; }
        uint32_t setting;
        if (a == 1) setting = p->language;                      // the game language Texel chose
        else if (a == 2) setting = 1;                           // Cross to confirm
        else if (a == 4) setting = 2;                           // month/day/year
        else if (a == 5) setting = 0;                           // 12-hour clock
        else if (a == 6 || a == 7) {
            time_t now = time(NULL);
            struct tm local;
            if (!localtime_r(&now, &local)) { result = 0x80100600u; break; }
            int dst = local.tm_isdst > 0;
            setting = a == 6 ? (uint32_t)(local.tm_gmtoff / 60 - dst * 60) : (uint32_t)dst;
        } else { result = 0x80100600u; break; }
        if (write_guest(p->cpu, b, &setting, sizeof(setting))) result = 0x80100600u;
        break;
    }
    case 0x6e6aa267: {                                           // sceAppUtilSystemParamGetString
        static const char nickname[] = "Player";
        if (!p->app_util.ready) { result = 0x80100601u; break; }
        if (a != 3 || !b || !c) { result = 0x80100600u; break; }
        size_t length = c < sizeof(nickname) ? c : sizeof(nickname);
        char value[sizeof(nickname)];
        memcpy(value, nickname, length);
        value[length - 1] = 0;
        if (write_guest(p->cpu, b, value, length)) result = 0x80100600u;
        break;
    }
    case 0xb220b00b:                                              // sceAppUtilShutdown
        if (!p->app_util.ready) result = 0x80100601u;
        else memset(&p->app_util, 0, sizeof(p->app_util));
        break;
    case 0xfff8f7f0: { // sceAppMgrIsGameProgram
        size_t length = 0;
        const char *category = vita_sfo_string(&p->sfo, 8, &length);
        result = category && !strcmp(category, "gd");
        break;
    }
    case 0x0c733ae2: {                                           // sceAppMgrAppParamGetString
        size_t length = 0;
        const char *value = vita_sfo_string(&p->sfo, b, &length);
        uint32_t limit = reg(p->cpu, UC_ARM_REG_R3);
        if (!value) result = 0x8080201au;
        else if (length > limit) result = 0x80801000u;
        else result = write_guest(p->cpu, c, value, length);
        break;
    }
    case 0x2ef2581f: result = module_list(p, b, c); break;     // sceKernelGetModuleList
    case 0x36585daf: result = module_info(p, a, b); break;    // sceKernelGetModuleInfo
    case 0x775a0cb2: case 0xf99ed5ac: case 0xe7fb2bf4:  // malloc and C++ new
    case 0xe7ec3d0b: case 0xa9363e6b: case 0x006b54ba: { // calloc, memalign, realloc
        if (!ensure_heap(p)) break;
        if (function->nid == 0x006b54ba) result = vita_heap_resize(&p->heap, a, b);
        else if (function->nid == 0xe7ec3d0b) {
            if ((uint64_t)a * b <= UINT32_MAX) result = vita_heap_alloc(&p->heap, a * b, 16, 1);
        } else if (function->nid == 0xa9363e6b) result = vita_heap_alloc(&p->heap, b, a, 0);
        else result = vita_heap_alloc(&p->heap, a, 16, 0);
        break;
    }
    case 0x54a54eb1: result = vita_heap_size(&p->heap, a); break;
    case 0x5b9bb802: case 0x91b0dc47: case 0x72293931: vita_heap_free(&p->heap, a); break;
    case 0xcef7c575: case 0x3b9e301a: // mspace_create, sceClibMspaceCreate
        result = vita_mspace_create(&p->spaces, p->cpu, a, b);
        break;
    case 0x30cbbc66: case 0xae1a21ec: // Caller owns the backing storage.
        result = vita_mspace_destroy(&p->spaces, a) ? 0 : UINT32_MAX;
        break;
    case 0xe080b96e: case 0x30470bba: case 0x52f780dd: case 0x3cdfd2a3:
    case 0x4633134a: case 0x915da59e: case 0x7ad7a737: case 0xf355f381:
    case 0x86ef7680: case 0x678374ad: case 0x3c847d57: case 0x9c56b4d1:
    case 0x774891d6: case 0x586ac68d: case 0x46a02279: case 0xd1d59701: {
        struct vita_heap *h = vita_mspace_find(p->spaces, a);
        if (!h) break;
        switch (function->nid) {
        case 0xe080b96e: case 0x86ef7680: result = vita_heap_alloc(h, b, 16, 0); break;
        case 0x30470bba: case 0x678374ad:
            if ((uint64_t)b * c <= UINT32_MAX) result = vita_heap_alloc(h, b * c, 16, 1);
            break;
        case 0x52f780dd: case 0x3c847d57: result = vita_heap_alloc(h, c, b, 0); break;
        case 0x3cdfd2a3: case 0x9c56b4d1: vita_heap_free(h, b); break;
        case 0x4633134a: case 0x774891d6: result = vita_heap_resize(h, b, c); break;
        case 0x915da59e: case 0x586ac68d:
            result = vita_heap_resize_aligned(h, b, c, reg(p->cpu, UC_ARM_REG_R3)); break;
        case 0x7ad7a737: case 0x46a02279: result = vita_heap_size(h, b); break;
        case 0xf355f381: case 0xd1d59701: result = vita_heap_empty(h); break;
        }
        break;
    }
    case 0x6c60ac61: case 0xbca5b623: case 0xa9283dd0: case 0xe20ed0f3: {
        char path[1024];
        size_t length = 0;
        const char *title = vita_sfo_string(&p->sfo, 12, &length);
        if (!vita_read_string(p->cpu, a, path, sizeof(path))) result = bad_address;
        else if (function->nid == 0xbca5b623) result = (uint32_t)vita_io_stat(&p->io, p->cpu, path, title, b);
        else if (function->nid == 0xa9283dd0) result = (uint32_t)vita_io_dopen(&p->io, path, title);
        else if (function->nid == 0xe20ed0f3) result = (uint32_t)vita_io_remove_file(&p->io, path);
        else result = (uint32_t)vita_io_open(&p->io, path, b, title);
        break;
    }
    case 0x9c8b6624: result = (uint32_t)vita_io_dread(&p->io, p->cpu, a, b); break;
    case 0x422a221a: result = (uint32_t)vita_io_dclose(&p->io, a); break;
    case 0xfdb32293: result = (uint32_t)vita_io_read(&p->io, p->cpu, a, b, c); break;
    case 0x57f8cd25: result = (uint32_t)vita_io_fstat(&p->io, p->cpu, a, b); break;
    case 0x52315ad7: { // sceIoPread has an aligned 64-bit offset on the guest stack
        int64_t offset;
        if (uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), &offset, sizeof(offset)) != UC_ERR_OK) result = bad_address;
        else result = (uint32_t)vita_io_pread(&p->io, p->cpu, a, b, c, offset);
        break;
    }
    case 0x34efd876: result = (uint32_t)vita_io_write(&p->io, p->cpu, a, b, c); break;
    case 0xc70b8886: result = (uint32_t)vita_io_release(&p->io, a); break;
    case 0x49252b9b: result = (uint32_t)vita_io_seek(&p->io, a, (int32_t)b, c); break;
    case 0x99ba173e: {
        uint32_t whence;
        if (uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), &whence, sizeof(whence)) != UC_ERR_OK) { result = bad_address; break; }
        int64_t offset = (int64_t)(((uint64_t)reg(p->cpu, UC_ARM_REG_R3) << 32) | c);
        int64_t position = vita_io_seek(&p->io, a, offset, whence);
        result = (uint32_t)position;
        put(p->cpu, UC_ARM_REG_R1, (uint32_t)((uint64_t)position >> 32));
        break;
    }
    case 0x4a496bc0: case 0x7f00b590: case 0x127f8302: {           // _FSin, sinf, cosf (Vita hard-float ABI)
        float angle = 0;
        uc_reg_read(p->cpu, UC_ARM_REG_S0, &angle);
        unsigned quadrant = function->nid == 0x4a496bc0 ? a & 3 : (function->nid == 0x127f8302);
        float value = (quadrant & 1) ? cosf(angle) : sinf(angle);
        if (quadrant & 2) value = -value;
        uc_reg_write(p->cpu, UC_ARM_REG_S0, &value);
        break;
    }
    case 0x1cd8f88e: case 0x27eab8c1: case 0x4e09dd53: case 0x56473bc7: case 0x6bbfec89:
    case 0x6dea815a: case 0x75348906: case 0xa98e941b: case 0xba3f6937: case 0xcd7c05bd:
    case 0x4095dbdb: case 0x811ed68b: case 0xfd2a3464: case 0xd5bd8d5c: case 0xd78fc94e: {
        float x = 0, y = 0, value;
        uc_reg_read(p->cpu,UC_ARM_REG_S0,&x);
        uc_reg_read(p->cpu,UC_ARM_REG_S1,&y);
        switch (function->nid) {
        case 0x1cd8f88e: value=fmodf(x,y); break;
        case 0x27eab8c1: value=acosf(x); break;
        case 0x4e09dd53: value=atan2f(x,y); break;
        case 0x56473bc7: value=expf(x); break;
        case 0x6bbfec89: value=ceilf(x); break;
        case 0x6dea815a: value=powf(x,y); break;
        case 0x75348906: value=fabsf(x); break;
        case 0xa98e941b: value=tanf(x); break;
        case 0xba3f6937: value=sqrtf(x); break;
        case 0xcd7c05bd: value=floorf(x); break;
        case 0x4095dbdb: value=log2f(x); break;
        case 0x811ed68b: value=logf(x); break;
        case 0xfd2a3464: value=log10f(x); break;
        case 0xd5bd8d5c: {                                   // _FLog(x, baseflag)
            int32_t base = (int32_t)a;
            value = base < 0 ? log2f(x) : base > 0 ? log10f(x) : logf(x);
            break;
        }
        default: value=atanf(x); break;
        }
        uc_reg_write(p->cpu, UC_ARM_REG_S0, &value); break;
    }
    case 0x640db443: {
        double x=0,y=0;
        uc_reg_read(p->cpu,UC_ARM_REG_D0,&x); uc_reg_read(p->cpu,UC_ARM_REG_D1,&y);
        double value=pow(x,y);
        uc_reg_write(p->cpu,UC_ARM_REG_D0,&value); break;
    }
    case 0xed53334a: case 0x50572fda: case 0x03e23af6: case 0xcb78710d:
    case 0x879e6ebd: case 0x6ed2e2dc: case 0xc2e7ac22: case 0x1269f4ec:
    case 0xc88d44ad: case 0x4ce42ce2: case 0x1a372ec8: case 0x1d8d7945:
    case 0x2bdaa524: case 0x72fc1f54:
        result = vita_kernel_sync(&p->mutexes, &p->threads, &p->next_uid, thread_id(p), function->nid, a,b,c,guest_time(p));
        break;
    case 0x8516d040: {
        char name[64];
        if (a && !vita_read_string(p->cpu,a,name,sizeof(name))) result=bad_address;
        else result=vita_flag_create(&p->mutexes,&p->next_uid,b,c);
        break;
    }
    case 0x5840162c: case 0xec94dff7:
        result=vita_flag_signal(&p->mutexes,&p->threads,a,b,function->nid==0x5840162c?2:0,guest_time(p)); break;
    case 0x83c0e2af: {
        uint32_t timeout;
        if (uc_mem_read(p->cpu,reg(p->cpu,UC_ARM_REG_SP),&timeout,4)!=UC_ERR_OK) result=bad_address;
        else result=vita_flag_wait(&p->mutexes,&p->threads,a,b,c,reg(p->cpu,UC_ARM_REG_R3),timeout,guest_time(p),0);
        break;
    }
    case 0x9dcb4b7a: result = 0x10001; break;                 // sceKernelGetProcessId
    case 0x0fb972f9: result = thread_id(p); break;      // sceKernelGetThreadId
    case 0xc5c11ee7: {                                         // sceKernelCreateThread
        char name[256];
        if (!vita_read_string(p->cpu, a, name, sizeof(name))) { result = bad_address; break; }
        result = vita_thread_create(&p->threads, b, reg(p->cpu, UC_ARM_REG_R3));
        break;
    }
    case 0xf08de149: result = vita_thread_start(&p->threads, a, b, c); break;
    case 0x1bbde3d9: result = vita_thread_delete(&p->threads, a); break;
    case 0xddb395a9: case 0xc54941ed:
        result = vita_thread_join(&p->threads, a, b, c, guest_time(p)); break;
    case 0x0c8a38e1: case 0x1d17decf:
        if (current_modules(p)->depth) { put(p->cpu, UC_ARM_REG_R0, a); return_from_module(p); }
        else vita_thread_exit(&p->threads, a, guest_time(p), function->nid == 0x1d17decf);
        return;
    case 0x4b675d05: case 0x97c4a7c4:
        vita_thread_sleep(&p->threads, guest_time(p) + (a ? a : 1));
        break;
    case 0x48c7eae6: {
        char name[256];
        if (!vita_read_string(p->cpu, b, name, sizeof(name))) { result = bad_address; break; }
        result = vita_cond_create(&p->mutexes, p->cpu, &p->next_uid, a, c, reg(p->cpu, UC_ARM_REG_R3));
        break;
    }
    case 0xe1878282: case 0x8fa54b07:
        result = vita_mutex_wait(&p->mutexes, &p->threads, thread_id(p), a, b, 1, 1, guest_time(p));
        if (!result) vita_mutex_poll(&p->mutexes, &p->threads, guest_time(p));
        break;
    case 0x721f6cb3: case 0x3ac63b9a: case 0xe5241a0c: case 0xfc1a48eb:
        result = vita_cond_signal(&p->mutexes, &p->threads, a, function->nid == 0xe5241a0c,
                                  function->nid == 0x721f6cb3, function->nid == 0xfc1a48eb ? b : 0, guest_time(p));
        if (!result) vita_mutex_poll(&p->mutexes, &p->threads, guest_time(p));
        break;
    case 0xda6ec8ef: {                                        // sceKernelCreateLwMutex
        char name[256];
        if (!vita_read_string(p->cpu, b, name, sizeof(name))) { result = bad_address; break; }
        result = vita_mutex_create(&p->mutexes, p->cpu, &p->next_uid, thread_id(p), a, c, (int32_t)reg(p->cpu, UC_ARM_REG_R3));
        break;
    }
    case 0x244e76d2: case 0x46e7be7b: case 0xa7819967: case 0xa6a2c915: case 0x9ef798c1:
    case 0x91fa6614: case 0x499ea781: case 0x120afc8c: {
        enum vita_mutex_op op;
        uint32_t nid = function->nid;
        if (nid == 0x244e76d2) op = vita_delete;
        else if (nid == 0xa6a2c915 || nid == 0x9ef798c1) op = vita_try_lock;
        else if (nid == 0x46e7be7b || nid == 0xa7819967) op = vita_lock;
        else op = vita_unlock;
        int waiting = 0;
        result = vita_mutex_change(&p->mutexes, p->cpu, thread_id(p), a, (int32_t)b, op, &waiting);
        if (waiting) result = vita_mutex_wait(&p->mutexes, &p->threads, thread_id(p), a, c, (int32_t)b, 0, guest_time(p));
        else if (!result && (op == vita_unlock || op == vita_delete)) vita_mutex_poll(&p->mutexes, &p->threads, guest_time(p));
        break;
    }
    case 0x79a0160a: case 0x53099b7a: case 0x31d87805:
        sysmodule_service(p, function->nid, a); return;
    case 0x2dcc4afa: start_module(p, a, b, c); return;           // sceKernelLoadStartModule
    case 0xb9d5ebde: result = alloc_block(p, b, c); break;       // sceKernelAllocMemBlock
    case 0xb8ef5818: result = block_action(p, a, b, 0); break;   // sceKernelGetMemBlockBase
    case 0xa91e15ee: result = block_action(p, a, 0, 1); break;   // sceKernelFreeMemBlock
    case 0xb0f1e4ec:                                             // sceGxmInitialize
        result = vita_gxm_initialize(&p->gxm, p->cpu, a, p->next_block, max_total - p->used);
        if (!result) { p->next_block += vita_gxm_internal_bytes; p->used += vita_gxm_internal_bytes; }
        break;
    case 0xb627de66: {
        uint32_t worker=p->gxm.worker;
        result = vita_gxm_terminate(&p->gxm, p->cpu);
        if (!result) {
            p->used -= vita_gxm_internal_bytes;
            if (worker) vita_thread_delete(&p->threads,worker);
        }
        break;
    }
    case 0x8bde825a: result = p->gxm.notifications; break;
    case 0xc61e34fc: result = vita_gxm_map(&p->gxm, p->cpu, a, b, c, vita_gxm_data); break;
    case 0xfa437510: result = vita_gxm_map(&p->gxm, p->cpu, a, b, c, vita_gxm_vertex_code); break;
    case 0x008402c6: result = vita_gxm_map(&p->gxm, p->cpu, a, b, c, vita_gxm_fragment_code); break;
    case 0x828c68e8: result = vita_gxm_unmap(&p->gxm, a, vita_gxm_data); break;
    case 0x099134f5: result = vita_gxm_unmap(&p->gxm, a, vita_gxm_vertex_code); break;
    case 0x80ccedbb: result = vita_gxm_unmap(&p->gxm, a, vita_gxm_fragment_code); break;
    case 0xe84ce5b4: result = vita_gxm_create_context(&p->gxm, p->cpu, a, b); break;
    case 0x2a1bcddb: result = vita_gxm_context_type(&p->gxm, p->cpu, a, b); break;
    case 0xeddc5fb2: result = vita_gxm_destroy_context(&p->gxm, a); break;
    case 0x6a6013e1: result = vita_gxm_sync_create(&p->gxm, p->cpu, a); break;
    case 0x889ae88c: result = vita_gxm_sync_destroy(&p->gxm, a); break;
    case 0x207af96b: case 0xb291c959: case 0x0b94c50a: case 0x49553737:
        result = vita_gxm_target_service(&p->gxm, p->cpu, function->nid, a, b); break;
    case 0x69ddff5e: case 0x62312bf8: case 0x45229c39: {
        uint32_t args[] = {a, b, c, reg(p->cpu, UC_ARM_REG_R3)};
        result = vita_gxm_transfer(&p->gxm, p->cpu, function->nid, args, reg(p->cpu, UC_ARM_REG_SP));
        break;
    }
    case 0x60cf708e: case 0x3eb3380b: case 0x814f61eb: case 0xe1ca72ae: case 0x14bd831f: case 0xf32cbf34:
    case 0xfd93209d: case 0x8fa6fe44: case 0xb8645a9a: case 0x70c86868: case 0x31ff8abd:
    case 0xad2f48d9: case 0x895df2e9: case 0xc697cae5: case 0xa824eb24: case 0xc68015e4:
    case 0xea0fc310: case 0x29c34df5: case 0x9eb4380f: case 0x97118913: case 0x7b1fabb6: {
        uint32_t args[] = {a,b,c,reg(p->cpu,UC_ARM_REG_R3)};
        result=vita_gxm_state(&p->gxm,p->cpu,function->nid,args,reg(p->cpu,UC_ARM_REG_SP));
        break;
    }
    case 0x8734ff4e: case 0xfe300e2f: case 0xbc059afc: case 0x0733d8ae: case 0x3d25fce9: {
        uint32_t args[]={a,b,c,reg(p->cpu,UC_ARM_REG_R3)};
        result=vita_gxm_scene(&p->gxm,p->cpu,function->nid,args,reg(p->cpu,UC_ARM_REG_SP));
        if (p->gxm.renderer_error[0]) { snprintf(p->error,sizeof(p->error),"%s",p->gxm.renderer_error); return; }
        break;
    }
    case 0xec5c26b5: case 0xb98c5b0d:
        result=function->nid==0xec5c26b5 ? vita_gxm_queue_add(&p->gxm,&p->threads,a,b,c) : (p->gxm.count?0x805b000c:0);
        if (result==0x805b000c) {
            vita_thread_sleep(&p->threads,(p->vblank+1)*1000000/60);
            p->pc=function->address | ((reg(p->cpu,UC_ARM_REG_CPSR)>>5)&1);
            return;
        }
        break;
    case 0x7a410b64: case 0xf51523cb: result = set_display(p, a, b); break;
    case 0x9423560c: case 0x814c90af: case 0x7d9864a8: case 0x3e796ef5: {
        uint32_t count = function->nid == 0x9423560c || function->nid == 0x814c90af ? 1 : a;
        if (!count || count > INT32_MAX) { result = 0x80290001u; break; }
        uint64_t target = p->last_display_vblank + count;
        if (target > p->vblank) vita_thread_sleep(&p->threads, target * 1000000 / 60);
        break;
    }
    case 0x5795e898: case 0x78b41b92:
        vita_thread_sleep(&p->threads, (p->vblank + 1) * 1000000 / 60); break;
    case 0xdd0a13b8: case 0x05f27764:
        if (!a || a > INT32_MAX) result = 0x80290001u; else vita_thread_sleep(&p->threads, (p->vblank + a) * 1000000 / 60);
        break;
    case 0xb6fde0ba: result = (uint32_t)p->vblank; break;       // sceDisplayGetVcount
    case 0xa08ca60d: { float hz = 60; result = write_guest(p->cpu, a, &hz, sizeof(hz)); break; }
    case 0xa9c3ced6: case 0x67e7ab83: result = read_pad(p, a, b, c); break;
    case 0x851fb144: case 0x13ad2218: case 0x74724147: case 0x5570b83e:
        result=vita_touch_recognize(&p->touch,p->cpu,function->nid,a,b,c); break;
    case 0xc3367370:
        result = vita_touch_create_recognizer(&p->touch, p->cpu, a, b, c, reg(p->cpu,UC_ARM_REG_R3)); break;
    case 0x6078a08b: case 0xb3875104: case 0xfd5a6504: case 0xdf4c665a:
        result = vita_touch_primitive(&p->touch, p->cpu, function->nid, a, b); break;
    case 0x1b9c5d14: case 0x26531526: case 0x10a2ca25: case 0xb18370c2: case 0x41194411:
    case 0xff082df0: case 0x3ad3d0a1: case 0x169a1d58: case 0x39401bea: {
        int wait = 0;
        result = vita_touch_service(&p->touch, p->cpu, p->vblank, function->nid, a, b, c, &wait);
        if (wait) {
            vita_thread_sleep(&p->threads, (p->vblank + 1) * 1000000 / 60);
            p->pc = function->address | ((reg(p->cpu, UC_ARM_REG_CPSR) >> 5) & 1);
            return;
        }
        break;
    }
    case 0xa497b150:                                             // sceCtrlSetSamplingMode
        if (a > 2) result = 0x80340022u; else { result = p->mode; p->mode = a; }
        break;
    case 0xec752aaf: result = write_guest(p->cpu, a, &p->mode, sizeof(uint32_t)); break;
    case 0x811313b3: result = 1000000; break;                    // sceRtcGetTickResolution
    case 0xc995de02: { // sceRtcGetTime64_t
        struct vita_date date;
        if (!vita_guest_access(p->cpu, a, sizeof(date), UC_PROT_READ) ||
            uc_mem_read(p->cpu, a, &date, sizeof(date)) != UC_ERR_OK ||
            !vita_guest_access(p->cpu, b, sizeof(int64_t), UC_PROT_WRITE)) { result = 0x80251001u; break; }
        struct tm utc = {.tm_year = (int)date.year - 1900, .tm_mon = (int)date.month - 1, .tm_mday = date.day,
                         .tm_hour = date.hour, .tm_min = date.minute, .tm_sec = date.second};
        int64_t seconds = timegm(&utc);
        result = write_guest(p->cpu, b, &seconds, sizeof(seconds));
        break;
    }
    case 0x0039be45: case 0xdae8d60f: { // sceKernelLibcTime / time
        time_t wall = time(NULL);
        uint32_t seconds = function->nid == 0x0039be45 ? (uint32_t)wall :
                           wall < INT32_MIN || wall > INT32_MAX ? UINT32_MAX : (uint32_t)wall;
        result = (uint32_t)seconds;
        if (a && write_guest(p->cpu, a, &seconds, sizeof(seconds))) result = UINT32_MAX;
        break;
    }
    case 0x23f79274: {                                           // sceRtcGetCurrentTick, microseconds since AD 1
        struct timespec wall;
        if (clock_gettime(CLOCK_REALTIME, &wall) != 0) { result = 0x80251000u; break; }
        uint64_t tick = ((uint64_t)wall.tv_sec + UINT64_C(62135596800)) * 1000000 + (uint32_t)wall.tv_nsec / 1000;
        result = write_guest(p->cpu, a, &tick, sizeof(tick)); break;
    }
    case 0xb110c123: case 0xf4ee4fa9: {                         // 64-bit process and system clocks
        uint64_t now = p->vblank * 1000000 / 60;
        put(p->cpu, UC_ARM_REG_R1, (uint32_t)(now >> 32)); result = (uint32_t)now; break;
    }
    case 0x4c4672bf: case 0x8af15b5f: {
        uint64_t now=guest_time(p);
        result=write_guest(p->cpu,a,&now,sizeof(now)); break;
    }
    case 0x47f6de49: case 0xe9f973b1: result = (uint32_t)(p->vblank * 1000000 / 60); break;
    case 0x2be3e066: result = p->modules[0].image.process_param; break; // sceKernelGetProcessParam
    case 0x3e9172ea: case 0x629f4fe4: // FIOS application overlays are enabled per thread
    case 0x70321220: case 0x23b8db1d: { // ...and the SceFios2User 02 forms (ThreadSetDisabled02, ThreadIsDisabled02)
        struct module_stack *calls = current_modules(p);
        unsigned index = calls->depth ? (unsigned)calls->calls[calls->depth - 1].memory :
                                        p->threads.tasks[p->threads.active].memory;
        if (function->nid == 0x3e9172ea || function->nid == 0x70321220) p->threads.stacks[index].overlays_disabled = a != 0;
        else result = (uint32_t)p->threads.stacks[index].overlays_disabled;
        break;
    }
    case 0xb02e0b26: { // _sceFiosKernelOverlayGetRecommendedScheduler
        char path[1024] = {0};
        if (!vita_guest_access(p->cpu, c, 8, UC_PROT_READ) ||
            (b && !vita_read_string(p->cpu, b, path, sizeof(path)))) result = bad_address;
        else result = (int32_t)a > 1 && !strncmp(path, "host", 4) &&
                      path[4] >= '0' && path[4] <= '9' && path[5] == ':';
        break;
    }
    case 0x9379e2d5: { // _sceFiosKernelOverlayGetList
        uint32_t opt = reg(p->cpu, UC_ARM_REG_R3), args[3], count = 0;
        if (!vita_guest_access(p->cpu, opt, sizeof(args), UC_PROT_READ) ||
            uc_mem_read(p->cpu, opt, args, sizeof(args)) != UC_ERR_OK) result = bad_address;
        else if (args[2]) result = write_guest(p->cpu, args[2], &count, sizeof(count));
        break;
    }
    // SceFios2User, the overlay calls newer libfios2 modules import (God of War Collection). Same meaning as
    // Vita3K's SceFios2User: an overlay maps one path prefix onto another for this process.
    case 0xf5c1f928: { // sceFiosOverlayGetRecommendedScheduler02(int, const char *path)
        char path[1024] = {0};
        if (b && !vita_read_string(p->cpu, b, path, sizeof(path))) result = bad_address;
        else result = (int32_t)a > 1 && !strncmp(path, "host", 4) &&
                      path[4] >= '0' && path[4] <= '9' && path[5] == ':';
        break;
    }
    case 0x1dd808d1: { // sceFiosOverlayGetList02(pid, minOrder, maxOrder, outIDs, maxIDs, *actualIDs)
        uint32_t extra[2], out = reg(p->cpu, UC_ARM_REG_R3), count = 0;
        int32_t ids[fios_overlay_limit];
        if (uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), extra, sizeof(extra)) != UC_ERR_OK) { result = bad_address; break; }
        for (unsigned i = 0; i < p->fios.count; ++i)
            if (p->fios.list[i].order >= b && p->fios.list[i].order <= c) ids[count++] = p->fios.list[i].id;
        uint32_t copied = count < extra[0] ? count : extra[0];
        if (out && copied) result = write_guest(p->cpu, out, ids, copied * sizeof(ids[0]));
        if (!result && extra[1]) result = write_guest(p->cpu, extra[1], &count, sizeof(count));
        break;
    }
    case 0x6c4be9cd: { // sceFiosOverlayAddForProcess02(pid, const SceFiosProcessOverlay *, *outID)
        uint8_t raw[600];
        if (p->fios.count >= fios_overlay_limit) { result = 0x80010018u; break; } // no memory
        if (!vita_guest_access(p->cpu, b, sizeof(raw), UC_PROT_READ) ||
            uc_mem_read(p->cpu, b, raw, sizeof(raw)) != UC_ERR_OK) { result = bad_address; break; }
        struct fios_overlay overlay = {.id = ++p->fios.next_id, .type = raw[0], .order = raw[1]};
        memcpy(overlay.dst, raw + 16, sizeof(overlay.dst) - 1);
        memcpy(overlay.src, raw + 308, sizeof(overlay.src) - 1);
        if (c && (result = write_guest(p->cpu, c, &overlay.id, sizeof(overlay.id)))) break;
        fios_insert(p, overlay);
        break;
    }
    case 0xe5d1b6f5: { // sceFiosOverlayRemoveForProcess02(pid, id)
        unsigned index;
        if (!fios_find(p, (int32_t)b, &index)) { result = 0x80010002u; break; } // no such overlay
        memmove(&p->fios.list[index], &p->fios.list[index + 1], (p->fios.count - index - 1) * sizeof(p->fios.list[0]));
        p->fios.count--;
        break;
    }
    case 0xca388053: { // sceFiosOverlayModifyForProcess02(pid, id, newOrder)
        unsigned index;
        struct fios_overlay *found = fios_find(p, (int32_t)b, &index);
        if (!found) { result = 0x80010002u; break; }
        struct fios_overlay overlay = *found;
        overlay.order = (uint8_t)c;
        memmove(&p->fios.list[index], &p->fios.list[index + 1], (p->fios.count - index - 1) * sizeof(overlay));
        p->fios.count--;
        fios_insert(p, overlay);
        break;
    }
    case 0xab7b4213: { // sceFiosOverlayGetInfoForProcess02(pid, id, SceFiosProcessOverlay *out)
        const struct fios_overlay *found = fios_find(p, (int32_t)b, NULL);
        uint8_t raw[600] = {0};
        if (!found) { result = 0x80010002u; break; }
        raw[0] = found->type; raw[1] = found->order;
        int16_t dst = (int16_t)strlen(found->dst), src = (int16_t)strlen(found->src);
        memcpy(raw + 2, &src, 2); memcpy(raw + 4, &dst, 2); memcpy(raw + 8, &a, 4);
        memcpy(raw + 16, found->dst, strlen(found->dst));
        memcpy(raw + 308, found->src, strlen(found->src));
        result = write_guest(p->cpu, c, raw, sizeof(raw));
        break;
    }
    case 0x9c3aaaf0: { // sceFiosOverlayResolveSync02(pid, mode, inPath, outPath, maxPath)
        uint32_t max_path;
        if (uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), &max_path, sizeof(max_path)) != UC_ERR_OK) result = bad_address;
        else result = fios_resolve_call(p, c, reg(p->cpu, UC_ARM_REG_R3), max_path, 0, 255);
        break;
    }
    case 0x61c4aac4: { // sceFiosOverlayResolveWithRangeSync02(pid, mode, inPath, outPath, maxPath, minOrder, maxOrder)
        uint32_t extra[3];
        if (uc_mem_read(p->cpu, reg(p->cpu, UC_ARM_REG_SP), extra, sizeof(extra)) != UC_ERR_OK) result = bad_address;
        else result = fios_resolve_call(p, c, reg(p->cpu, UC_ARM_REG_R3), extra[0], extra[1], extra[2]);
        break;
    }
    case 0xcc18fbae: { // sceKernelChangeThreadVfpException
        uint32_t address = reg(p->cpu, UC_ARM_REG_C13_C0_3) - vita_kernel_tls_size + 4 * sizeof(uint32_t);
        uint32_t previous;
        if (((a | b) & 0xf7ffff60u) || (a & b)) result = 0x80020005u;
        else if (uc_mem_read(p->cpu, address, &previous, sizeof(previous)) != UC_ERR_OK) result = bad_address;
        else {
            uint32_t mask = (previous & ~a) | b;
            result = write_guest(p->cpu, address, &mask, sizeof(mask));
            if (!result) result = previous;
        }
        break;
    }
    case 0xb295eb61: // sceKernelGetTLSAddr
        result = a <= 0x100 ? reg(p->cpu, UC_ARM_REG_C13_C0_3) - vita_kernel_tls_size + 4 * a : 0;
        break;
    case 0x7595d9aa: snprintf(p->error, sizeof(p->error), "The Vita program exited."); return;
    default: {
        // These optional social services are offline. The game can handle a missing system export.
        if (!strcmp(function->library, "SceNearUtil") || !strcmp(function->library, "SceNpActivity")) {
            result = 0x8002d00bu; // SCE_KERNEL_ERROR_MODULEMGR_NO_FUNC_NID
            break;
        }
        struct module_stack *stack = current_modules(p);
        snprintf(p->error, sizeof(p->error), "Vita module %.27s needs %s function 0x%08X.",
                 p->modules[stack->depth ? stack->calls[stack->depth-1].id-1 : 0].image.name, function->library, function->nid);
        return;
    }
    }
    finish_call(p, result);
}

static uint64_t micros(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int present(struct vita_player *p, struct vita_frame *frame)
{
    const struct display *d = &p->display;
    if (!d->base) return 1;
    size_t count = (size_t)d->width * d->height;
    if (count > p->pixel_capacity) {
        void *memory = realloc(p->pixels, count * sizeof(*p->pixels));
        if (!memory) return 0;
        p->pixels = memory;
        p->pixel_capacity = count;
    }
    size_t stride = (size_t)d->pitch * 4, row_bytes = (size_t)d->width * 4;
    const uint8_t *guest = uc_embedder_ram_view(p->cpu, d->base, (d->height - 1) * stride + row_bytes, UC_PROT_READ);
    if (!guest && stride == row_bytes) {
        if (uc_mem_read(p->cpu, d->base, p->pixels, count * sizeof(*p->pixels)) != UC_ERR_OK) return 0;
        guest = (const uint8_t *)p->pixels;
    }
    for (unsigned y = 0; y < d->height; ++y) {
        uint32_t *out = p->pixels + (size_t)y * d->width;
        const uint8_t *row = guest ? guest + y * stride : (const uint8_t *)out;
        if (!guest && uc_mem_read(p->cpu, (uint64_t)d->base + y * stride, out, row_bytes) != UC_ERR_OK) return 0;
        for (unsigned x = 0; x < d->width; ++x) {
            uint32_t abgr;
            memcpy(&abgr, row + x * 4, sizeof(abgr));
            out[x] = ((abgr & 0xff) << 16) | (abgr & 0xff00) | ((abgr >> 16) & 0xff);
        }
    }
    *frame = (struct vita_frame){p->pixels, d->width, d->height};
    return 1;
}

int vita_player_step(struct vita_player *p, struct vita_pad pad, struct vita_frame *frame, char *error, size_t capacity)
{
    *frame = (struct vita_frame){0};
    p->pad = pad;
    ++p->vblank;
    vita_audio_mix(&p->audio);
    vita_touch_sample_frame(&p->touch, p->vblank);
    vita_threads_wake(&p->threads, guest_time(p));
    if (p->mutexes.next_order) vita_mutex_poll(&p->mutexes, &p->threads, guest_time(p));
    uint64_t deadline = micros() + p->cpu_budget_us, quantum = 0;
    while (!p->error[0]) {
        uint64_t now = micros();
        if (now >= deadline) break;
        if (!p->threads.running) { snprintf(p->error, sizeof(p->error), "The Vita program exited."); break; }
        unsigned previous = p->threads.active;
        int competing = 0;
        if (p->threads.running > 1) {
            for (unsigned i = 0; i < vita_task_limit; ++i) {
                if (i != previous && p->threads.tasks[i].state == task_ready) { competing = 1; break; }
            }
        }
        if (!competing) quantum = 0;
        int rotate = competing && quantum && now >= quantum;
        int scheduled = vita_threads_schedule(&p->threads, &p->pc, rotate);
        if (scheduled < 0) snprintf(p->error, sizeof(p->error), "Could not switch Vita thread registers.");
        if (scheduled <= 0) break;
        if (competing && (!quantum || rotate || previous != p->threads.active)) quantum = now + 2000;
        uint64_t until = competing && quantum < deadline ? quantum : deadline;
        p->called = NULL;
        uc_err status = uc_emu_start(p->cpu, p->pc, return_pc, until - now, 0);
        uint32_t pc = reg(p->cpu, UC_ARM_REG_PC);
        if ((p->import_mode == import_exits || p->import_mode == import_transient_exits) &&
            status == UC_ERR_OK && pc != return_pc) {
            for (unsigned i = 0; i < p->module_count && !p->called; ++i)
                p->called = vita_find_import(&p->modules[i].image, pc);
        }
        if (p->called) {
            uint32_t nid = p->called->nid;
            unsigned running = p->threads.running;
            service(p, p->called);
            // Starting a worker enqueues it. Give its caller a slice to return from the kernel.
            if (nid == 0xf08de149 && p->threads.running > running) quantum = 0;
        }
        else if (status != UC_ERR_OK) {
            if (p->error[0]) break;
            snprintf(p->error, sizeof(p->error), "Vita CPU stopped at 0x%08X: %s.", pc, uc_strerror(status));
        } else if (pc == return_pc) return_from_module(p);
        else {
            p->pc = pc | ((reg(p->cpu, UC_ARM_REG_CPSR) >> 5) & 1);
            if (until == deadline) break;
        }
    }
    if (!p->error[0] && !present(p, frame)) snprintf(p->error, sizeof(p->error), "The Vita framebuffer is not readable.");
    if (p->error[0]) { snprintf(error, capacity, "%s", p->error); return 0; }
    return 1;
}

size_t vita_player_audio(const struct vita_player *p,const int16_t **samples)
{
    *samples=p->audio.mix;
    return p->audio.mixed;
}
