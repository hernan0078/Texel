// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_audio.h"
#include "guest_memory.h"
#include <limits.h>
#include <stdlib.h>

uint32_t vita_audio_at9_section(uc_engine *cpu, uint32_t start, uint32_t count, uint32_t config, uint32_t output)
{
    struct { int32_t offset, bytes; int16_t skip_start, skip_end; int32_t super; } info;
    if (!vita_guest_access(cpu, output, sizeof(info), UC_PROT_WRITE)) return 0x804a0002u;
    unsigned rate = (config >> 12) & 15;
    if ((config & 255) != 0xfe || (rate != 1 && rate != 4 && rate != 7)) return 0x804a0001u;
    unsigned frame_samples = 64u << ((rate - 1) / 3);
    unsigned frame_bytes = ((((config >> 16) & 255) << 3) | (config >> 29)) + 1;
    info.super = ((config >> 27) & 3) != 0;
    unsigned per_packet = info.super ? 4 : 1;
    unsigned packet_samples = per_packet * frame_samples, packet_bytes = per_packet * frame_bytes;
    uint64_t sample = start & 0x7fffffffu;
    if (start >> 31) sample = sample > frame_samples ? sample - frame_samples : 0;
    if (info.super) sample += frame_samples;
    uint64_t first = sample / packet_samples;
    unsigned skip = sample % packet_samples;
    if (info.super && first && skip < frame_samples) { --first; skip += packet_samples; }
    uint64_t span = (uint64_t)skip + count;
    uint64_t packets = (span + packet_samples - 1) / packet_samples;
    if (first * packet_bytes > INT32_MAX || packets * packet_bytes > INT32_MAX) return 0x804a0002u;
    info.offset = (int32_t)(first * packet_bytes);
    info.bytes = (int32_t)(packets * packet_bytes);
    info.skip_start = (int16_t)skip;
    info.skip_end = (int16_t)(packets * packet_samples - span);
    return uc_mem_write(cpu, output, &info, sizeof(info)) == UC_ERR_OK ? 0 : 0x804a0002u;
}

uint32_t vita_audio_open(struct vita_audio *audio,uint32_t *next_uid,uint32_t type,uint32_t frames,uint32_t rate,uint32_t mode)
{
    if (type>2) return 0x8026000a;
    if (mode>1) return 0x80260007;
    if ((type==0 && rate!=48000) || rate<8000 || rate>192000) return 0x80260008;
    if (!frames || frames>32768) return 0x80260006;
    struct vita_audio_port *p=NULL;
    for (unsigned i=0;i<vita_audio_ports;++i) if (!audio->ports[i].uid) { p=&audio->ports[i]; break; }
    if (!p) return 0x80260005;
    uint32_t capacity=(uint32_t)(((uint64_t)frames*48000+rate-1)/rate)*2+vita_audio_interval;
    int16_t *queue=calloc((size_t)capacity*2,sizeof(*queue));
    if (!queue) return 0x8026000d;
    *p=(struct vita_audio_port){.uid=(*next_uid)++,.samples=queue,.capacity=capacity,.channels=mode+1,
                                .frames=frames,.rate=rate,.volume={32768,32768}};
    return p->uid;
}

uint32_t vita_audio_service(struct vita_audio *audio,uc_engine *cpu,uint32_t nid,uint32_t uid,uint32_t a,uint32_t b,int *retry)
{
    *retry=0;
    struct vita_audio_port *p=NULL;
    for (unsigned i=0;i<vita_audio_ports;++i) if (uid && audio->ports[i].uid==uid) { p=&audio->ports[i]; break; }
    if (!p) return 0x80260003;
    if (nid==0x69e2e6b5) { free(p->samples); *p=(struct vita_audio_port){0}; return 0; }
    if (nid==0x64167f11) {
        int32_t vol[2]={0};
        if (!a) return 0;
        if (a&~3u) return 0x80260009;
        if (uc_mem_read(cpu,b,vol,sizeof(vol))!=UC_ERR_OK) return 0x80260004;
        for (unsigned i=0;i<2;++i) if ((a&(1u<<i)) && (vol[i]<0 || vol[i]>32768)) return 0x80260009;
        for (unsigned i=0;i<2;++i) if (a&(1u<<i)) p->volume[i]=(uint32_t)vol[i];
        return 0;
    }
    // A null sample pointer drains the port before control returns to the guest.
    if (!a) { *retry=p->queued!=0; return 0; }
    unsigned output=(uint32_t)(((uint64_t)p->frames*48000+p->phase)/p->rate);
    if (output>p->capacity-p->queued) { *retry=1; return 0; }
    size_t bytes=(size_t)p->frames*p->channels*sizeof(int16_t);
    if (!vita_guest_access(cpu,a,bytes,UC_PROT_READ)) return 0x80260004;
    int16_t *data=malloc(bytes);
    if (!data) return 0x8026000d;
    if (uc_mem_read(cpu,a,data,bytes)!=UC_ERR_OK) { free(data); return 0x80260004; }
    uint32_t pos=(p->head+p->queued)%p->capacity;
    for (uint32_t i=0;i<p->frames;++i) {
        p->phase+=48000;
        while (p->phase>=p->rate) {
            p->phase-=p->rate;
            p->samples[2*pos]=data[i*p->channels];
            p->samples[2*pos+1]=data[i*p->channels+p->channels-1];
            pos=(pos+1)%p->capacity;
        }
    }
    free(data);
    p->queued+=output;
    return 0;
}

void vita_audio_mix(struct vita_audio *audio)
{
    int32_t sum[vita_audio_interval*2]={0};
    audio->mixed=0;
    for (unsigned i=0;i<vita_audio_ports;++i) {
        struct vita_audio_port *p=&audio->ports[i];
        unsigned frames=p->queued>vita_audio_interval ? vita_audio_interval : p->queued;
        for (unsigned j=0;j<frames;++j) {
            for (unsigned channel=0;channel<2;++channel)
                sum[j*2+channel]+=(int32_t)p->samples[p->head*2+channel]*(int32_t)p->volume[channel]/32768;
            p->head=(p->head+1)%p->capacity;
        }
        p->queued-=frames;
        if (frames>audio->mixed) audio->mixed=frames;
    }
    for (unsigned i=0;i<audio->mixed*2;++i)
        audio->mix[i]=sum[i]>INT16_MAX?INT16_MAX:sum[i]<INT16_MIN?INT16_MIN:(int16_t)sum[i];
}

void vita_audio_close(struct vita_audio *audio)
{
    for (unsigned i=0;i<vita_audio_ports;++i) free(audio->ports[i].samples);
}
