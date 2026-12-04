// SPDX-License-Identifier: GPL-3.0-or-later
#include <libretro.h>
#include "vita_player.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static retro_environment_t environment;
static retro_video_refresh_t video;
static retro_input_poll_t poll;
static retro_input_state_t input;
static struct vita_player *player;
static retro_audio_sample_batch_t audio_batch;
static retro_audio_sample_t audio_sample;
static char error[256], game_path[PATH_MAX], system_root[PATH_MAX];
static uint32_t sku_flag;
static struct timespec opened_at;
static bool time_first_frame, trace_input, last_contact;
static bool measure_presents;
static unsigned sample_ticks;
static uint64_t last_presents;
static struct timespec sample_start;

RETRO_API void texel_vita_set_system_root(const char *path) { snprintf(system_root, sizeof(system_root), "%s", path ? path : ""); }
RETRO_API void texel_vita_set_sku_flag(uint32_t value) { sku_flag = value; }
RETRO_API const char *texel_vita_boot_error(void) { return error[0] ? error : NULL; }

void retro_set_environment(retro_environment_t cb) { environment = cb; }
void retro_set_video_refresh(retro_video_refresh_t cb) { video = cb; }
void retro_set_input_poll(retro_input_poll_t cb) { poll = cb; }
void retro_set_input_state(retro_input_state_t cb) { input = cb; }
void retro_set_audio_sample(retro_audio_sample_t cb) { audio_sample=cb; }
void retro_set_audio_sample_batch(retro_audio_sample_batch_t cb) { audio_batch=cb; }
void retro_set_controller_port_device(unsigned port, unsigned device) { (void)port; (void)device; }
unsigned retro_api_version(void) { return RETRO_API_VERSION; }
void retro_init(void) { error[0] = 0; }
void retro_unload_game(void) { vita_player_close(player); player = NULL; game_path[0] = 0; }
void retro_deinit(void) { retro_unload_game(); system_root[0] = 0; sku_flag = 0; }

void retro_get_system_info(struct retro_system_info *info)
{
    *info = (struct retro_system_info){.library_name="Texel Vita", .library_version="1", .valid_extensions="bin|self", .need_fullpath=true};
}
void retro_get_system_av_info(struct retro_system_av_info *info)
{
    info->geometry = (struct retro_game_geometry){960,544,1920,1088,960.0f/544.0f};
    info->timing = (struct retro_system_timing){60,48000};
}
static struct vita_player *open_player(const char *path)
{
    struct vita_player *instance = vita_player_open(path, system_root[0] ? system_root : NULL, error, sizeof(error));
    if (instance) vita_player_set_sku_flag(instance, sku_flag);
    const char *save = NULL;
    if (instance && environment && environment(RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY, &save) && save)
        vita_player_set_save_root(instance, save);
    return instance;
}

bool retro_load_game(const struct retro_game_info *game)
{
    retro_unload_game();
    error[0] = 0;
    if (!game || !game->path || strlen(game->path) >= sizeof(game_path)) return false;
    enum retro_pixel_format format = RETRO_PIXEL_FORMAT_XRGB8888;
    if (!environment(RETRO_ENVIRONMENT_SET_PIXEL_FORMAT, &format)) return false;
    const char *timing = getenv("TEXEL_VITA_TIMING");
    time_first_frame = timing && !strcmp(timing, "1");
    measure_presents = time_first_frame;
    sample_ticks = 0;
    last_presents = 0;
    const char *touch_trace = getenv("TEXEL_VITA_TRACE_INPUT");
    trace_input = touch_trace && !strcmp(touch_trace, "1");
    last_contact = false;
    if (time_first_frame) {
        clock_gettime(CLOCK_MONOTONIC, &opened_at);
        sample_start = opened_at;
    }
    player = open_player(game->path);
    if (player) snprintf(game_path, sizeof(game_path), "%s", game->path);
    return player != NULL;
}
void retro_reset(void)
{
    if (!player) return;
    vita_player_close(player);
    error[0] = 0;
    player = open_player(game_path);
    sample_ticks = 0;
    last_presents = 0;
    if (measure_presents) clock_gettime(CLOCK_MONOTONIC, &sample_start);
}

static uint8_t axis(unsigned stick, unsigned direction)
{
    int32_t value = input(0, RETRO_DEVICE_ANALOG, stick, direction);
    return (uint8_t)((value + 32768) >> 8);
}
void retro_run(void)
{
    if (!player || error[0]) return;
    if (poll) poll();
    struct vita_pad pad = {.lx=128,.ly=128,.rx=128,.ry=128};
    if (input) {
        static const uint16_t buttons[16] = {
            0x4000,0x8000,0x0001,0x0008,0x0010,0x0040,0x0080,0x0020,
            0x2000,0x1000,0x0100,0x0200,0,0,0x0002,0x0004
        };
        for (unsigned i = 0; i < 16; ++i) if (input(0, RETRO_DEVICE_JOYPAD, 0, i)) pad.buttons |= buttons[i];
        int16_t x = input(0, RETRO_DEVICE_POINTER, 0, RETRO_DEVICE_ID_POINTER_X);
        int16_t y = input(0, RETRO_DEVICE_POINTER, 0, RETRO_DEVICE_ID_POINTER_Y);
        bool contact = input(0, RETRO_DEVICE_POINTER, 0, RETRO_DEVICE_ID_POINTER_PRESSED) != 0;
        if (trace_input && contact != last_contact)
            fprintf(stderr, "texel-vita front touch %s x=%d y=%d\n", contact ? "down" : "up", x, y);
        last_contact = contact;
        vita_player_touch(player, x, y, contact);
        vita_player_panel_touch(player, 1,
            input(0, RETRO_DEVICE_POINTER, 1, RETRO_DEVICE_ID_POINTER_X),
            input(0, RETRO_DEVICE_POINTER, 1, RETRO_DEVICE_ID_POINTER_Y),
            input(0, RETRO_DEVICE_POINTER, 1, RETRO_DEVICE_ID_POINTER_PRESSED));
        pad.lx = axis(0,0); pad.ly = axis(0,1); pad.rx = axis(1,0); pad.ry = axis(1,1);
    }
    struct vita_frame frame;
    if (vita_player_step(player, pad, &frame, error, sizeof(error)) && frame.pixels && video) {
        video(frame.pixels, frame.width, frame.height, (size_t)frame.width * 4);
        if (time_first_frame) {
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            double elapsed = (now.tv_sec - opened_at.tv_sec) + (now.tv_nsec - opened_at.tv_nsec) / 1e9;
            fprintf(stderr, "texel-vita first guest frame %ux%u in %.3f s\n", frame.width, frame.height, elapsed);
            time_first_frame = false;
        }
    }
    const int16_t *samples;
    size_t frames=vita_player_audio(player,&samples);
    if (frames && audio_batch) audio_batch(samples,frames);
    else if (audio_sample) for (size_t i=0;i<frames;++i) audio_sample(samples[2*i],samples[2*i+1]);
    if (measure_presents && ++sample_ticks == 240) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        uint64_t total = vita_player_presentations(player);
        double elapsed = now.tv_sec - sample_start.tv_sec + (now.tv_nsec - sample_start.tv_nsec) / 1e9;
        if (total && elapsed > 0)
            fprintf(stderr, "texel-vita guest displays %llu in %.3f s (%.2f/s)\n",
                    (unsigned long long)(total - last_presents), elapsed, (total - last_presents) / elapsed);
        sample_start = now;
        last_presents = total;
        sample_ticks = 0;
    }
}
size_t retro_serialize_size(void) { return 0; }
bool retro_serialize(void *data, size_t size) { (void)data; (void)size; return false; }
bool retro_unserialize(const void *data, size_t size) { (void)data; (void)size; return false; }
void *retro_get_memory_data(unsigned id) { (void)id; return NULL; }
size_t retro_get_memory_size(unsigned id) { (void)id; return 0; }
unsigned retro_get_region(void) { return RETRO_REGION_NTSC; }
bool retro_load_game_special(unsigned id, const struct retro_game_info *game, size_t count) { (void)id; (void)game; (void)count; return false; }
void retro_cheat_reset(void) {}
void retro_cheat_set(unsigned id, bool enabled, const char *code) { (void)id; (void)enabled; (void)code; }
