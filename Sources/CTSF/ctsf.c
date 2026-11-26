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

typedef struct { uint64_t host; uint8_t status, d1, d2; } event;

struct ctsf_synth {
    tsf* f;
    double rate, seconds_per_tick;
    os_unfair_lock lock;
    event incoming[QUEUE]; int incoming_count;   // guarded by lock
    event pending[QUEUE]; int pending_count;     // audio thread only
    int offsets[QUEUE];
    float scratch[CHUNK * 2];
    _Atomic float peak;
    _Atomic uint64_t worst_ticks;
};

int ctsf_preset_bank(const tsf* font, int i) { return i >= 0 && i < font->presetNum ? font->presets[i].bank : -1; }
int ctsf_preset_program(const tsf* font, int i) { return i >= 0 && i < font->presetNum ? font->presets[i].preset : -1; }

ctsf_synth* ctsf_synth_create(tsf* font, int preset_index, double sample_rate, float gain_db) {
    ctsf_synth* s = calloc(1, sizeof(ctsf_synth));
    tsf* f = tsf_copy(font);   // shares the samples, has its own voices
    if (!s || !f) { free(s); tsf_close(f); return NULL; }
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    s->f = f;
    s->rate = sample_rate;
    s->seconds_per_tick = (double)tb.numer / (double)tb.denom / 1e9;
    s->lock = OS_UNFAIR_LOCK_INIT;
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

void ctsf_synth_send(ctsf_synth* s, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2) {
    os_unfair_lock_lock(&s->lock);
    if (s->incoming_count < QUEUE) s->incoming[s->incoming_count++] = (event){host_time, status, d1, d2};
    os_unfair_lock_unlock(&s->lock);
}

static void apply(ctsf_synth* s, event ev) {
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
    // Never wait on the audio thread: if a sender holds the lock right now, its messages are picked up next buffer.
    if (os_unfair_lock_trylock(&s->lock)) {
        for (int i = 0; i < s->incoming_count && s->pending_count < QUEUE; i++) s->pending[s->pending_count++] = s->incoming[i];
        s->incoming_count = 0;
        os_unfair_lock_unlock(&s->lock);
    }
    // Which sample of this buffer does each waiting message belong on?
    for (int i = 0; i < s->pending_count; i++) {
        uint64_t h = s->pending[i].host;
        s->offsets[i] = (h == 0 || host == 0 || h <= host) ? 0 : (int)fmin(round((double)(h - host) * s->seconds_per_tick * s->rate), 1e9);
    }
    float peak = 0;
    int position = 0;
    while (position < frames) {
        // Apply what is due at this sample, in arrival order, and find where the next message falls.
        int end = frames, kept = 0;
        for (int i = 0; i < s->pending_count; i++) {
            if (s->offsets[i] <= position) apply(s, s->pending[i]);
            else {
                if (s->offsets[i] < end) end = s->offsets[i];
                s->pending[kept] = s->pending[i];
                s->offsets[kept] = s->offsets[i];
                kept++;
            }
        }
        s->pending_count = kept;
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
    if (peak > atomic_load_explicit(&s->peak, memory_order_relaxed)) atomic_store_explicit(&s->peak, peak, memory_order_relaxed);
    uint64_t d = mach_absolute_time() - t0;
    if (d > atomic_load_explicit(&s->worst_ticks, memory_order_relaxed)) atomic_store_explicit(&s->worst_ticks, d, memory_order_relaxed);
}

float ctsf_synth_take_peak(ctsf_synth* s) { return atomic_exchange(&s->peak, 0); }

double ctsf_synth_take_worst_render_ms(ctsf_synth* s) {
    return (double)atomic_exchange(&s->worst_ticks, 0) * s->seconds_per_tick * 1000.0;
}
