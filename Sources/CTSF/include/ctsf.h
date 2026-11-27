// SoundFont instruments on top of TinySoundFont (tsf.h, MIT, https://github.com/schellingb/TinySoundFont).
// A font is a `tsf*` from tsf_load_filename; it is only read after loading, so many synths can share one.
#ifndef CTSF_H
#define CTSF_H

#include <stdint.h>
#include "tsf.h"

// Where a preset lives in its SoundFont. Bank 128 holds the drum kits.
int ctsf_preset_bank(const tsf* font, int preset_index);
int ctsf_preset_program(const tsf* font, int preset_index);

// The way MIDI reaches an instrument's audio thread, and the way level and timing readings come back.
// A SoundFont synth has one built in. An instrument whose sound is made elsewhere (a plugin) uses one on its own.
typedef struct ctsf_port ctsf_port;

// A MIDI message and the sample of the current buffer it belongs on.
typedef struct { int32_t offset; uint8_t status, d1, d2; } ctsf_message;

// The most messages one ctsf_port_take can hand over.
enum { CTSF_MAX_DUE = 1024 + 130 };

ctsf_port* ctsf_port_create(void);
void ctsf_port_free(ctsf_port* p);

// Queue a MIDI message from any thread.
// host_time is the mach host time it should sound at, or 0 for as soon as possible.
void ctsf_port_send(ctsf_port* p, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2);

// Lets go of the pedal and of every key that is down. Any thread.
void ctsf_port_release(ctsf_port* p);

// The same, and drops every message still waiting (including ones stamped for the future).
// Any thread. Messages sent after this call are unaffected.
void ctsf_port_flush(ctsf_port* p);

// Audio thread only. It never allocates and never waits.
// Moves the messages due within one buffer into `out` (room for CTSF_MAX_DUE), in the order to apply them, and
// returns how many. buffer_host_time is the host time of the buffer's first sample, or 0 if unknown.
int ctsf_port_take(ctsf_port* p, uint64_t buffer_host_time, int frames, double sample_rate, ctsf_message* out);

// Audio thread only: a finished buffer's loudest sample, and how long it took to make in mach ticks.
void ctsf_port_report(ctsf_port* p, float peak, uint64_t render_ticks);

// Since the last call: the loudest output sample, and the longest a buffer took in milliseconds.
float ctsf_port_take_peak(ctsf_port* p);
double ctsf_port_take_worst_render_ms(ctsf_port* p);

// One SoundFont instrument playing one preset: its own voices and its own port. The channel of a message is ignored.
typedef struct ctsf_synth ctsf_synth;

// Create and free on the main thread. The font must outlive the synth. Returns NULL if out of memory.
ctsf_synth* ctsf_synth_create(tsf* font, int preset_index, double sample_rate, float gain_db);
void ctsf_synth_free(ctsf_synth* s);

// Where to send the synth its MIDI and read its levels. Lives as long as the synth.
ctsf_port* ctsf_synth_port(ctsf_synth* s);

// Fill one buffer. Audio thread only. It never allocates and never waits.
// buffer_host_time is the host time of the buffer's first sample, or 0 if unknown.
void ctsf_synth_render(ctsf_synth* s, uint64_t buffer_host_time, int frames, float* left, float* right);

#endif
