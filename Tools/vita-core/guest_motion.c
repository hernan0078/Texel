// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_motion.h"
#include "guest_memory.h"
#include <TargetConditionals.h>

_Static_assert(sizeof(struct vita_motion_state) == 0xf8, "SceMotionState ABI");

#if TARGET_OS_IOS
void *vita_motion_device_open(void);
void vita_motion_device_sample(void *device, struct vita_motion_state *state);
void vita_motion_device_close(void *device);
#endif

void vita_motion_close(struct vita_motion *motion)
{
#if TARGET_OS_IOS
    if (motion->device) vita_motion_device_close(motion->device);
#endif
    *motion = (struct vita_motion){0};
}

uint32_t vita_motion_service(struct vita_motion *motion, uc_engine *cpu, uint32_t nid, uint32_t output, uint64_t time)
{
    if (nid == 0x28034ac9) {
        if (motion->sampling) return 0x80360207u;
#if TARGET_OS_IOS
        motion->device = vita_motion_device_open();
#endif
        motion->sampling = 1;
        return 0;
    }
    if (!motion->sampling) return 0x80360206u;
    if (nid == 0xaf32cb1d) { vita_motion_close(motion); return 0; }
    if (!vita_guest_access(cpu, output, sizeof(struct vita_motion_state), UC_PROT_WRITE)) return 0x80360209u;
    struct vita_motion_state state = {.timestamp = (uint32_t)time, .host_timestamp = time,
        .acceleration = {0, 0, -1}, .orientation = {0, 0, 1}, .quaternion = {0, 0, 0, 1}};
    for (int i = 0; i < 16; i += 5) state.rotation[i] = state.north_east_down[i] = 1;
#if TARGET_OS_IOS
    if (motion->device) vita_motion_device_sample(motion->device, &state);
#endif
    return uc_mem_write(cpu, output, &state, sizeof(state)) == UC_ERR_OK ? 0 : 0x80360209u;
}
