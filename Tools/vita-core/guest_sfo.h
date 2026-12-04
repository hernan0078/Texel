// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>
struct vita_sfo { uint8_t *bytes; size_t size; };
struct vita_sfo vita_sfo_open(const char *executable);
const char *vita_sfo_string(const struct vita_sfo *sfo, unsigned parameter, size_t *length);
