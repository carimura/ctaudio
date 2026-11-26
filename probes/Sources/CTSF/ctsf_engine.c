#include "ctsf_engine.h"
#include "tsf.h"
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdlib.h>

#define QUEUE 1024
#define CHUNK 1024
#define VOICES 256

typedef struct { uint64_t host; uint8_t status, d1, d2; } event;

struct ctsf_engine {
    tsf* f;
    double rate, seconds_per_tick;
    os_unfair_lock lock;
    event incoming[QUEUE]; int incoming_count;   // guarded by lock
    event pending[QUEUE]; int pending_count;     // audio thread only
    int offsets[QUEUE];
    float scratch[CHUNK * 2];
    uint64_t worst_ticks;
};

ctsf_engine* ctsf_create(const char* path, double sample_rate, float gain_db) {
    tsf* f = tsf_load_filename(path);
    if (!f) return NULL;
    ctsf_engine* e = calloc(1, sizeof(ctsf_engine));
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    e->f = f;
    e->rate = sample_rate;
    e->seconds_per_tick = (double)tb.numer / (double)tb.denom / 1e9;
    e->lock = OS_UNFAIR_LOCK_INIT;
    tsf_set_output(f, TSF_STEREO_INTERLEAVED, (int)sample_rate, gain_db);
    // Everything that allocates happens here, so the audio thread never has to.
    tsf_set_max_voices(f, VOICES);
    tsf_channel_set_presetnumber(f, 15, 0, 1);   // creates channels 0 to 15; 15 is a drum kit for the click
    tsf_channel_set_presetnumber(f, 9, 0, 1);
    return e;
}

void ctsf_destroy(ctsf_engine* e) {
    if (!e) return;
    tsf_close(e->f);
    free(e);
}

void ctsf_send(ctsf_engine* e, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2) {
    os_unfair_lock_lock(&e->lock);
    if (e->incoming_count < QUEUE) e->incoming[e->incoming_count++] = (event){host_time, status, d1, d2};
    os_unfair_lock_unlock(&e->lock);
}

static void apply(ctsf_engine* e, event ev) {
    int ch = ev.status & 0x0F;
    switch (ev.status & 0xF0) {
        case 0x90:
            if (ev.d2) { tsf_channel_note_on(e->f, ch, ev.d1, ev.d2 / 127.0f); break; }
            // velocity 0 is a note-off
        case 0x80: tsf_channel_note_off(e->f, ch, ev.d1); break;
        case 0xB0: tsf_channel_midi_control(e->f, ch, ev.d1, ev.d2); break;
        case 0xC0: tsf_channel_set_presetnumber(e->f, ch, ev.d1, ev.d2); break;
        case 0xE0: tsf_channel_set_pitchwheel(e->f, ch, (ev.d2 << 7) | ev.d1); break;
    }
}

// Leaves everything below 0.8 untouched and bends louder peaks so they never pass 1.0 (no harsh digital clipping).
static inline float soft(float x) {
    float a = fabsf(x);
    if (a <= 0.8f) return x;
    float y = 0.8f + 0.2f * tanhf((a - 0.8f) / 0.2f);
    return x < 0 ? -y : y;
}

void ctsf_render(ctsf_engine* e, uint64_t host, int frames, float* left, float* right) {
    uint64_t t0 = mach_absolute_time();
    // Never wait on the audio thread: if a sender holds the lock right now, its messages are picked up next buffer.
    if (os_unfair_lock_trylock(&e->lock)) {
        for (int i = 0; i < e->incoming_count && e->pending_count < QUEUE; i++) e->pending[e->pending_count++] = e->incoming[i];
        e->incoming_count = 0;
        os_unfair_lock_unlock(&e->lock);
    }
    // Which sample of this buffer does each waiting message belong on?
    for (int i = 0; i < e->pending_count; i++) {
        uint64_t h = e->pending[i].host;
        e->offsets[i] = (h == 0 || host == 0 || h <= host) ? 0 : (int)fmin((double)(h - host) * e->seconds_per_tick * e->rate, 1e9);
    }
    int position = 0;
    while (position < frames) {
        // Apply what is due at this sample, in arrival order, and find where the next message falls.
        int end = frames, kept = 0;
        for (int i = 0; i < e->pending_count; i++) {
            if (e->offsets[i] <= position) apply(e, e->pending[i]);
            else {
                if (e->offsets[i] < end) end = e->offsets[i];
                e->pending[kept] = e->pending[i];
                e->offsets[kept] = e->offsets[i];
                kept++;
            }
        }
        e->pending_count = kept;
        while (position < end) {
            int n = end - position < CHUNK ? end - position : CHUNK;
            tsf_render_float(e->f, e->scratch, n, 0);
            for (int i = 0; i < n; i++) {
                left[position + i] = soft(e->scratch[2 * i]);
                right[position + i] = soft(e->scratch[2 * i + 1]);
            }
            position += n;
        }
    }
    uint64_t d = mach_absolute_time() - t0;
    if (d > e->worst_ticks) e->worst_ticks = d;
}

const char* ctsf_preset_name(ctsf_engine* e, int drums, int program) {
    return tsf_bank_get_presetname(e->f, drums ? 128 : 0, program);
}

double ctsf_worst_render_ms(ctsf_engine* e) {
    uint64_t t = e->worst_ticks;
    e->worst_ticks = 0;
    return (double)t * e->seconds_per_tick * 1000.0;
}
