// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <unicorn/unicorn.h>

struct vita_motion_state {
    uint32_t timestamp;
    float acceleration[3], angular_velocity[3];
    uint8_t reserved1[12];
    float quaternion[4], rotation[16], north_east_down[16];
    uint32_t reserved2;
    float orientation[3];
    uint64_t host_timestamp;
    uint8_t reserved3[36], magnetic_stability, unknown, reserved4[2];
};
struct vita_motion { void *device; int sampling; };
uint32_t vita_motion_service(struct vita_motion *motion, uc_engine *cpu, uint32_t nid, uint32_t output, uint64_t time);
void vita_motion_close(struct vita_motion *motion);
