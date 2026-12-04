// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>

struct vita_player;
uint64_t vita_player_presentations(const struct vita_player *player);
struct vita_pad { uint32_t buttons; uint8_t lx, ly, rx, ry; };
struct vita_frame { const uint32_t *pixels; unsigned width, height; };

struct vita_player *vita_player_open(const char *path, const char *system, char *error, size_t capacity);
int vita_player_set_save_root(struct vita_player *player, const char *directory);
void vita_player_set_sku_flag(struct vita_player *player, uint32_t value);
void vita_player_panel_touch(struct vita_player *player, unsigned port, int16_t x, int16_t y, int pressed);
void vita_player_touch(struct vita_player *player, int16_t x, int16_t y, int pressed);
void vita_player_close(struct vita_player *player);
// A step advances one display refresh. A null frame means the guest hasn't submitted one.
int vita_player_step(struct vita_player *player, struct vita_pad pad, struct vita_frame *frame, char *error, size_t capacity);
size_t vita_player_audio(const struct vita_player *player,const int16_t **samples);
