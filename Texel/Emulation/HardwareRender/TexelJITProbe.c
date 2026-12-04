// Answers one question on a real device: may this process run code it generates at run time?
// ZETA's program imports exactly the calls a recompiler needs (MAP_JIT memory, mprotect, vm_remap, csops,
// instruction cache flushing), so it either runs generated code or checks and falls back. This probe tries the
// same calls in Texel, step by step, and reports each result. It only executes the generated code when the
// system has already granted executable memory, so a refusal never crashes the app.

#include "TexelJITProbe.h"

#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <unistd.h>

// Private but stable: the call ZETA imports to ask how this process is code-signed.
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define TEXEL_CS_OPS_STATUS 0
#define TEXEL_CS_DEBUGGED 0x10000000u
#define TEXEL_CS_GET_TASK_ALLOW 0x00000004u

// mov w0, #42 ; ret
static const uint32_t probe_code[] = { 0x52800540u, 0xd65f03c0u };

static void append(char *out, size_t size, const char *format, ...) __attribute__((format(printf, 3, 4)));
static void append(char *out, size_t size, const char *format, ...) {
    size_t used = strlen(out);
    if (used >= size) return;
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(out + used, size - used, format, arguments);
    va_end(arguments);
}

static int run(void *entry) {
    sys_icache_invalidate(entry, sizeof(probe_code));
    return ((int (*)(void))entry)();
}

void texel_jit_probe(char *out, size_t size) {
    out[0] = 0;
    const size_t page = (size_t)getpagesize();

    uint32_t status = 0;
    int csResult = csops(getpid(), TEXEL_CS_OPS_STATUS, &status, sizeof(status));
    append(out, size, "csops=%d status=0x%08x debugged=%d get-task-allow=%d; ", csResult, status,
           (status & TEXEL_CS_DEBUGGED) != 0, (status & TEXEL_CS_GET_TASK_ALLOW) != 0);

    // 1. The documented way: MAP_JIT memory.
    void *jit = mmap(NULL, page, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (jit == MAP_FAILED) {
        append(out, size, "map_jit=refused(errno %d %s); ", errno, strerror(errno));
    } else {
        // On iOS a granted MAP_JIT region is writable and executable at once (no per-thread toggle).
        memcpy(jit, probe_code, sizeof(probe_code));
        append(out, size, "map_jit=granted ran=%d; ", run(jit));
        munmap(jit, page);
    }

    // 2. Writable memory turned executable afterwards.
    void *plain = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (plain != MAP_FAILED) {
        memcpy(plain, probe_code, sizeof(probe_code));
        int protect = mprotect(plain, page, PROT_READ | PROT_EXEC);
        if (protect != 0) {
            append(out, size, "mprotect_rx=refused(errno %d); ", errno);
        } else {
            // The call succeeding does not prove the page may run: on a stock device the kernel still refuses
            // unsigned pages at fetch time, which would kill the process. Only run it when the process is
            // marked as debugged, where that is known to work.
            if ((status & TEXEL_CS_DEBUGGED) || getenv("TEXEL_JIT_PROBE_RUN")) {
                // Without the debugged flag this is expected to end the process; the caller logs first.
                fprintf(stderr, "texel-jit about to run unsigned page\n");
                append(out, size, "mprotect_rx=granted ran=%d; ", run(plain));
            } else {
                append(out, size, "mprotect_rx=accepted-not-run(not debugged); ");
            }
        }
        munmap(plain, page);
    }

    // 3. Two views of one memory object: one writable, one executable (what iOS 26+ JIT setups use).
    vm_address_t writable = 0;
    kern_return_t kr = vm_allocate(mach_task_self(), &writable, page, VM_FLAGS_ANYWHERE);
    if (kr == KERN_SUCCESS) {
        vm_address_t executable = 0;
        vm_prot_t current = 0, maximum = 0;
        kr = vm_remap(mach_task_self(), &executable, page, 0, VM_FLAGS_ANYWHERE, mach_task_self(), writable, FALSE,
                      &current, &maximum, VM_INHERIT_NONE);
        if (kr != KERN_SUCCESS) {
            append(out, size, "vm_remap=refused(kr %d); ", kr);
        } else {
            kern_return_t protect = vm_protect(mach_task_self(), executable, page, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
            append(out, size, "vm_remap=ok max=0x%x protect_rx=%s; ", maximum, protect == KERN_SUCCESS ? "accepted" : "refused");
            vm_deallocate(mach_task_self(), executable, page);
        }
        vm_deallocate(mach_task_self(), writable, page);
    }
}
