// SPDX-License-Identifier: GPL-3.0-or-later
#include "guest_touch.h"
#include "guest_memory.h"
#include <string.h>
_Static_assert(sizeof(struct vita_touch_sample)==144 && sizeof(struct vita_contact)==16, "SceTouch ABI");
static const uint32_t bad_arg=0x80350001;

void vita_touch_sample_frame(struct vita_touch *t,uint64_t frame)
{
    for (unsigned port=0;port<2;++port) {
        struct vita_touch_sample *s=&t->samples[port][frame%64];
        *s=(struct vita_touch_sample){.time=frame*1000000/60};
        if (t->down[port] && t->mode[port]) {
            s->count=1;
            s->contacts[0]=(struct vita_contact){.id=t->id[port],.x=t->x[port],.y=t->y[port]};
        }
    }
}
uint32_t vita_touch_service(struct vita_touch *t,uc_engine *cpu,uint64_t frame,uint32_t nid,
                            uint32_t port,uint32_t arg,uint32_t count,int *wait)
{
    *wait=0;
    if(port>1) return bad_arg;
    switch(nid) {
    case 0x1b9c5d14:
        if(arg>1) return bad_arg;
        t->mode[port]=(uint8_t)arg;
        return 0;
    case 0x26531526: {
        uint32_t mode=t->mode[port];
        return vita_guest_access(cpu,arg,4,UC_PROT_WRITE) && uc_mem_write(cpu,arg,&mode,4)==UC_ERR_OK ? 0 : bad_arg;
    }
    case 0xb18370c2: case 0x41194411:
        t->force[port]=nid==0xb18370c2;
        return 0;
    case 0x10a2ca25: {
        struct { int16_t area[4],display[4]; uint8_t min_force,max_force,padding[30]; } panel={
            .area={0,port?108:0,1919,port?889:1087},.display={0,0,1919,1087},.min_force=1,.max_force=128};
        return vita_guest_access(cpu,arg,sizeof(panel),UC_PROT_WRITE) &&
            uc_mem_write(cpu,arg,&panel,sizeof(panel))==UC_ERR_OK ? 0 : bad_arg;
    }
    }
    if (!arg || !count || count>64) return bad_arg;
    int peek=nid==0xff082df0 || nid==0x3ad3d0a1;
    if (!peek && t->last_read[port]==frame) { *wait=1; return 0; }
    uint64_t available=peek ? frame : frame-t->last_read[port];
    if (!t->mode[port]) available=1;
    if (count>available) count=(uint32_t)available;
    if (!vita_guest_access(cpu,arg,sizeof(struct vita_touch_sample)*count,UC_PROT_WRITE)) return bad_arg;
    for (uint32_t i=0;i<count;++i) {
        uint64_t at=peek ? frame-i : frame+1-count+i;
        struct vita_touch_sample s=t->samples[port][at%64];
        if (!t->mode[port]) s.count=0;
        if (s.count && t->force[port]) s.contacts[0].force=128;
        if (uc_mem_write(cpu,arg+i*sizeof(s),&s,sizeof(s))!=UC_ERR_OK) return bad_arg;
    }
    if (!peek) t->last_read[port]=frame;
    return count;
}

uint32_t vita_touch_primitive(struct vita_touch *t, uc_engine *cpu, uint32_t nid, uint32_t front, uint32_t back)
{
    if (nid == 0x6078a08b || nid == 0xb3875104 || nid == 0xfd5a6504) {
        if (nid == 0x6078a08b && front && !vita_guest_access(cpu,front,4,UC_PROT_READ)) return bad_arg;
        for (unsigned i=0;i<2;++i) t->previous[i]=t->current[i]=(struct vita_touch_sample){0};
        if (nid != 0xfd5a6504) memset(t->recognizers, 0, sizeof(t->recognizers));
        t->gestures_ready = nid != 0xb3875104;
        return 0;
    }
    if (!t->gestures_ready) return bad_arg;
    const uint32_t ptr[2]={front,back};
    struct vita_touch_sample samples[2] = {0};
    for (unsigned port=0;port<2;++port) {
        if (ptr[port] && (uc_mem_read(cpu,ptr[port],&samples[port],sizeof(samples[port])) != UC_ERR_OK ||
            samples[port].count > 8)) return bad_arg;
    }
    for (unsigned port=0;port<2;++port) {
        t->previous[port]=t->current[port];
        t->current[port]=samples[port];
    }
    return 0;
}

uint32_t vita_touch_create_recognizer(struct vita_touch *t, uc_engine *cpu, uint32_t address,
                                      uint32_t type, uint32_t port, uint32_t parameters)
{
    if (!t->gestures_ready || !type || port > 1 ||
        !vita_guest_access(cpu,address,4,UC_PROT_WRITE) ||
        (parameters && !vita_guest_access(cpu,parameters,8,UC_PROT_READ))) return bad_arg;
    struct vita_touch_recognizer *slot = NULL;
    for (size_t i = 0; i < sizeof(t->recognizers)/sizeof(*t->recognizers); ++i) {
        if (t->recognizers[i].address == address) { slot = &t->recognizers[i]; break; }
        if (!slot && !t->recognizers[i].address) slot = &t->recognizers[i];
    }
    if (!slot) return 0x8001000c;
    *slot = (struct vita_touch_recognizer){.address=address,.type=type,.port=port,.rectangle={0,0,1920,1088}};
    if (parameters && uc_mem_read(cpu,parameters,slot->rectangle,sizeof(slot->rectangle))!=UC_ERR_OK) return bad_arg;
    return 0;
}

static int in_rectangle(const struct vita_touch_recognizer *r, const struct vita_contact *c)
{
    return c->x >= r->rectangle[0] && c->y >= r->rectangle[1] &&
           c->x < (int)r->rectangle[0]+r->rectangle[2] && c->y < (int)r->rectangle[1]+r->rectangle[3];
}

uint32_t vita_touch_recognize(struct vita_touch *t,uc_engine *cpu,uint32_t nid,uint32_t handle,uint32_t index,uint32_t output)
{
    struct vita_touch_recognizer *r=NULL;
    for (unsigned i=0;handle && i<sizeof(t->recognizers)/sizeof(*t->recognizers);++i)
        if (t->recognizers[i].address==handle) { r=&t->recognizers[i]; break; }
    if (!r || !t->gestures_ready) return bad_arg;
    if (nid==0x13ad2218) return r->count;
    if (nid!=0x851fb144) {
        if (!r->count || (nid==0x74724147 ? index!=0 : r->event.id!=index)) return bad_arg;
        return vita_guest_access(cpu,output,sizeof(r->event),UC_PROT_WRITE) &&
               uc_mem_write(cpu,output,&r->event,sizeof(r->event))==UC_ERR_OK ? 0 : bad_arg;
    }
    const struct vita_touch_sample *s=&t->current[r->port], *prev=&t->previous[r->port];
    if (s->time == r->updated) return 0;
    r->updated=s->time; r->count=0;
    // A pinch requires two simultaneous contacts. The front pointer currently provides one.
    if (r->type!=1 && r->type!=2) return 0;
    const struct vita_contact *c=s->count ? &s->contacts[0] : &prev->contacts[0];
    int down = s->count && (r->active || in_rectangle(r,c));
    if (!down && !r->active) return 0;
    uint32_t phase = down ? (r->active ? 2 : 1) : 3;
    if (phase==1) { r->start_x=c->x; r->start_y=c->y; ++r->sequence; }
    r->active=down;
    if (r->type==1 && phase!=3) return 0;
    if (r->type==1) {
        int dx=c->x-r->start_x,dy=c->y-r->start_y;
        if (dx*dx+dy*dy>64*64) return 0;
        r->taps=r->tap_time && s->time-r->tap_time<=400000 ? r->taps+1 : 1;
        r->tap_time=s->time;
    }
    r->event=(struct vita_gesture_event){.id=r->sequence,.state=phase,.type=r->type,.time=s->time,
        .contact=c->id,.x=c->x,.y=c->y,.start_x=r->start_x,.start_y=r->start_y,
        .delta_x=c->x-r->start_x,.delta_y=c->y-r->start_y,.taps=r->taps};
    r->count=1;
    return 0;
}
