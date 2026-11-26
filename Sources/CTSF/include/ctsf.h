// SoundFont instruments on top of TinySoundFont (tsf.h, MIT, https://github.com/schellingb/TinySoundFont).
// A font is a `tsf*` from tsf_load_filename; it is only read after loading, so many synths can share one.
#ifndef CTSF_H
#define CTSF_H

#include <stdint.h>
#include "tsf.h"

// Where a preset lives in its SoundFont. Bank 128 holds the drum kits.
int ctsf_preset_bank(const tsf* font, int preset_index);
int ctsf_preset_program(const tsf* font, int preset_index);

// One instrument playing one preset: its own voices and its own MIDI queue.
typedef struct ctsf_synth ctsf_synth;

// Create and free on the main thread. The font must outlive the synth. Returns NULL if out of memory.
ctsf_synth* ctsf_synth_create(tsf* font, int preset_index, double sample_rate, float gain_db);
void ctsf_synth_free(ctsf_synth* s);

// Queue a MIDI message from any thread. The channel in `status` is ignored.
// host_time is the mach host time it should sound at, or 0 for as soon as possible.
void ctsf_synth_send(ctsf_synth* s, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2);

// Fill one buffer. Audio thread only. It never allocates and never waits.
// buffer_host_time is the host time of the buffer's first sample, or 0 if unknown.
void ctsf_synth_render(ctsf_synth* s, uint64_t buffer_host_time, int frames, float* left, float* right);

// Since the last call: the loudest output sample, and the longest render call in milliseconds.
float ctsf_synth_take_peak(ctsf_synth* s);
double ctsf_synth_take_worst_render_ms(ctsf_synth* s);

#endif
