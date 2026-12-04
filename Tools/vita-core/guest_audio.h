// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <unicorn/unicorn.h>
#include <stdint.h>

enum { vita_audio_ports=8, vita_audio_interval=800 };
struct vita_audio_port {
    int16_t *samples;
    uint32_t rate, frames, channels, capacity, head, queued, phase, volume[2], uid;
};
struct vita_audio {
    struct vita_audio_port ports[vita_audio_ports];
    int16_t mix[vita_audio_interval*2];
    uint32_t mixed;
};
uint32_t vita_audio_open(struct vita_audio *audio,uint32_t *next_uid,uint32_t type,uint32_t frames,uint32_t rate,uint32_t mode);
uint32_t vita_audio_service(struct vita_audio *audio,uc_engine *cpu,uint32_t nid,uint32_t uid,uint32_t a,uint32_t b,int *retry);
void vita_audio_mix(struct vita_audio *audio);
uint32_t vita_audio_at9_section(uc_engine *cpu, uint32_t start, uint32_t count, uint32_t config, uint32_t output);
void vita_audio_close(struct vita_audio *audio);
