#define TSF_IMPLEMENTATION
#include "tsf.h"
#include "ctsf.h"

#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>

#define QUEUE 1024
#define CHUNK 1024
#define VOICES 256
// Not MIDI statuses: internal messages.
#define RELEASE 0xFE   // let go of the pedal and of every key that is down
#define FLUSH 0xFF     // the same, and forget what is queued

typedef struct { uint64_t host; uint8_t status, d1, d2; } event;

struct ctsf_port {
    double seconds_per_tick;
    os_unfair_lock lock;
    event incoming[QUEUE]; int incoming_count;   // guarded by lock
    event pending[QUEUE]; int pending_count;     // audio thread only
    uint8_t held[128];                           // audio thread only: the keys that are down
    _Atomic float peak;
    _Atomic uint64_t worst_ticks;
};

struct ctsf_synth {
    tsf* f;
    double rate;
    ctsf_port port;
    ctsf_message due[CTSF_MAX_DUE];
    float scratch[CHUNK * 2];
};

// MARK: Port

static void port_init(ctsf_port* p) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    p->seconds_per_tick = (double)tb.numer / (double)tb.denom / 1e9;
    p->lock = OS_UNFAIR_LOCK_INIT;
}

ctsf_port* ctsf_port_create(void) {
    ctsf_port* p = calloc(1, sizeof(ctsf_port));
    if (p) port_init(p);
    return p;
}

void ctsf_port_free(ctsf_port* p) { free(p); }

void ctsf_port_send(ctsf_port* p, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2) {
    os_unfair_lock_lock(&p->lock);
    if (p->incoming_count < QUEUE) p->incoming[p->incoming_count++] = (event){host_time, status, d1, d2};
    os_unfair_lock_unlock(&p->lock);
}

void ctsf_port_release(ctsf_port* p) { ctsf_port_send(p, 0, RELEASE, 0, 0); }
void ctsf_port_flush(ctsf_port* p) { ctsf_port_send(p, 0, FLUSH, 0, 0); }

int ctsf_port_take(ctsf_port* p, uint64_t host, int frames, double rate, ctsf_message* out) {
    int n = 0, release = 0;
    // Never wait on the audio thread: if a sender holds the lock right now, its messages are picked up next buffer.
    if (os_unfair_lock_trylock(&p->lock)) {
        for (int i = 0; i < p->incoming_count; i++) {
            event e = p->incoming[i];
            if (e.status == FLUSH) p->pending_count = 0;
            if (e.status == FLUSH || e.status == RELEASE) release = 1;
            else if (p->pending_count < QUEUE) p->pending[p->pending_count++] = e;
        }
        p->incoming_count = 0;
        os_unfair_lock_unlock(&p->lock);
    }
    if (release) {
        // Key by key as well as "all notes off", which not every plugin obeys.
        out[n++] = (ctsf_message){0, 0xB0, 64, 0};
        for (int key = 0; key < 128; key++) if (p->held[key]) out[n++] = (ctsf_message){0, 0x80, (uint8_t)key, 0};
        out[n++] = (ctsf_message){0, 0xB0, 123, 0};
    }
    int kept = 0;
    for (int i = 0; i < p->pending_count; i++) {
        event e = p->pending[i];
        // Which sample of this buffer does the message belong on?
        double offset = (e.host == 0 || host == 0 || e.host <= host) ? 0 : round((double)(e.host - host) * p->seconds_per_tick * rate);
        if (offset >= frames) { p->pending[kept++] = e; continue; }
        // Keep `out` in time order; messages for the same sample stay in the order they were sent.
        int at = n++;
        while (at > 0 && out[at - 1].offset > (int)offset) { out[at] = out[at - 1]; at--; }
        out[at] = (ctsf_message){(int)offset, e.status, e.d1, e.d2};
    }
    p->pending_count = kept;
    for (int i = 0; i < n; i++) {
        uint8_t kind = out[i].status & 0xF0;
        if (kind == 0x90 || kind == 0x80) p->held[out[i].d1 & 127] = kind == 0x90 && out[i].d2 > 0;
    }
    return n;
}

void ctsf_port_report(ctsf_port* p, float peak, uint64_t render_ticks) {
    if (peak > atomic_load_explicit(&p->peak, memory_order_relaxed)) atomic_store_explicit(&p->peak, peak, memory_order_relaxed);
    if (render_ticks > atomic_load_explicit(&p->worst_ticks, memory_order_relaxed)) atomic_store_explicit(&p->worst_ticks, render_ticks, memory_order_relaxed);
}

float ctsf_port_take_peak(ctsf_port* p) { return atomic_exchange(&p->peak, 0); }

double ctsf_port_take_worst_render_ms(ctsf_port* p) {
    return (double)atomic_exchange(&p->worst_ticks, 0) * p->seconds_per_tick * 1000.0;
}

// MARK: SoundFont synth

int ctsf_preset_bank(const tsf* font, int i) { return i >= 0 && i < font->presetNum ? font->presets[i].bank : -1; }
int ctsf_preset_program(const tsf* font, int i) { return i >= 0 && i < font->presetNum ? font->presets[i].preset : -1; }

ctsf_synth* ctsf_synth_create(tsf* font, int preset_index, double sample_rate, float gain_db) {
    ctsf_synth* s = calloc(1, sizeof(ctsf_synth));
    tsf* f = tsf_copy(font);   // shares the samples, has its own voices
    if (!s || !f) { free(s); tsf_close(f); return NULL; }
    s->f = f;
    s->rate = sample_rate;
    port_init(&s->port);
    tsf_set_output(f, TSF_STEREO_INTERLEAVED, (int)sample_rate, gain_db);
    // Everything that allocates happens here, so the audio thread never has to.
    tsf_set_max_voices(f, VOICES);
    tsf_channel_set_presetindex(f, 0, preset_index);
    return s;
}

void ctsf_synth_free(ctsf_synth* s) {
    if (!s) return;
    tsf_close(s->f);
    free(s);
}

ctsf_port* ctsf_synth_port(ctsf_synth* s) { return &s->port; }

static void apply(ctsf_synth* s, ctsf_message ev) {
    switch (ev.status & 0xF0) {
        case 0x90:
            if (ev.d2) { tsf_channel_note_on(s->f, 0, ev.d1, ev.d2 / 127.0f); break; }
            // velocity 0 is a note-off
        case 0x80: tsf_channel_note_off(s->f, 0, ev.d1); break;
        case 0xB0: tsf_channel_midi_control(s->f, 0, ev.d1, ev.d2); break;
        case 0xE0: tsf_channel_set_pitchwheel(s->f, 0, (ev.d2 << 7) | ev.d1); break;
    }
}

// Leaves everything below 0.8 untouched and bends louder peaks so they never pass 1.0 (no harsh digital clipping).
static inline float soft(float x) {
    float a = fabsf(x);
    if (a <= 0.8f) return x;
    float y = 0.8f + 0.2f * tanhf((a - 0.8f) / 0.2f);
    return x < 0 ? -y : y;
}

void ctsf_synth_render(ctsf_synth* s, uint64_t host, int frames, float* left, float* right) {
    uint64_t t0 = mach_absolute_time();
    int count = ctsf_port_take(&s->port, host, frames, s->rate, s->due), next = 0;
    float peak = 0;
    int position = 0;
    while (position < frames) {
        // Apply what is due at this sample, then render up to where the next message falls.
        while (next < count && s->due[next].offset <= position) apply(s, s->due[next++]);
        int end = next < count ? s->due[next].offset : frames;
        while (position < end) {
            int n = end - position < CHUNK ? end - position : CHUNK;
            tsf_render_float(s->f, s->scratch, n, 0);
            for (int i = 0; i < n; i++) {
                float l = soft(s->scratch[2 * i]), r = soft(s->scratch[2 * i + 1]);
                left[position + i] = l;
                right[position + i] = r;
                float m = fmaxf(fabsf(l), fabsf(r));
                if (m > peak) peak = m;
            }
            position += n;
        }
    }
    ctsf_port_report(&s->port, peak, mach_absolute_time() - t0);
}
