// A SoundFont instrument built on TinySoundFont: MIDI in from any thread, audio out on the audio thread.
#ifndef CTSF_ENGINE_H
#define CTSF_ENGINE_H

#include <stdint.h>

typedef struct ctsf_engine ctsf_engine;

// Loads the SoundFont. Returns NULL if it cannot be read. gain_db is applied to everything it plays.
ctsf_engine* ctsf_create(const char* soundfont_path, double sample_rate, float gain_db);
void ctsf_destroy(ctsf_engine* e);

// Queue a MIDI message. Any thread. host_time is the mach host time it should sound at, or 0 for as soon as possible.
// Program change (0xCn): d1 is the program, d2 is 1 to pick a drum kit.
void ctsf_send(ctsf_engine* e, uint64_t host_time, uint8_t status, uint8_t d1, uint8_t d2);

// Fill one buffer. Audio thread only. buffer_host_time is the host time of the buffer's first sample (0 if unknown).
void ctsf_render(ctsf_engine* e, uint64_t buffer_host_time, int frames, float* left, float* right);

// The SoundFont's own name for a program, or NULL if it has none.
const char* ctsf_preset_name(ctsf_engine* e, int drums, int program);

// The longest ctsf_render call since the last time this was asked, in milliseconds.
double ctsf_worst_render_ms(ctsf_engine* e);

#endif
