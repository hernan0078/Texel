#ifndef TEXEL_JIT_PROBE_H
#define TEXEL_JIT_PROBE_H

#include <stdarg.h>
#include <stddef.h>

/// Tries the ways a process can run code it generates and writes a one-line report into `out`.
void texel_jit_probe(char *out, size_t size);

#endif
