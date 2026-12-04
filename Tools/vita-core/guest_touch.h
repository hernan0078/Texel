// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <unicorn/unicorn.h>
struct vita_contact { uint8_t id, force; int16_t x, y; uint8_t reserved[8]; uint16_t info; };
struct vita_touch_sample { uint64_t time; uint32_t status, count; struct vita_contact contacts[8]; };
struct vita_gesture_event {
    uint32_t id, state, type, reserved;
    uint64_t time;
    uint16_t contact;
    int16_t x, y;
    uint8_t taps, padding;
    int16_t start_x, start_y, delta_x, delta_y;
    uint8_t reserved_tail[24];
};
struct vita_touch_recognizer {
    uint32_t address, type, port, sequence;
    uint64_t updated, tap_time;
    int16_t rectangle[4], start_x, start_y;
    uint8_t active, count, taps;
    struct vita_gesture_event event;
};
struct vita_touch {
    struct vita_touch_sample samples[2][64];
    uint64_t last_read[2];
    uint8_t mode[2], force[2], down[2], id[2];
    int16_t x[2], y[2];
    uint8_t gestures_ready;
    struct vita_touch_recognizer recognizers[48];
    struct vita_touch_sample previous[2], current[2];
};
void vita_touch_sample_frame(struct vita_touch *touch, uint64_t frame);
uint32_t vita_touch_service(struct vita_touch *touch, uc_engine *cpu, uint64_t frame, uint32_t nid,
                            uint32_t port, uint32_t argument, uint32_t count, int *wait);
uint32_t vita_touch_primitive(struct vita_touch *touch, uc_engine *cpu, uint32_t nid, uint32_t front, uint32_t back);
uint32_t vita_touch_create_recognizer(struct vita_touch *touch, uc_engine *cpu, uint32_t address,
                                      uint32_t type, uint32_t port, uint32_t parameters);
uint32_t vita_touch_recognize(struct vita_touch *touch,uc_engine *cpu,uint32_t nid,uint32_t handle,uint32_t index,uint32_t output);
