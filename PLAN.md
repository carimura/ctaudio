# CTSounds: AI-native music and sound workstation for the Mac

Working name. A small native DAW (digital audio workstation) built around one loop: play a part on the KeyLab, record it as MIDI, then ask AI to change it or add layers. Output is music and sounds for Chad's games.

## Goal

MVP, in the order a session flows:

1. Pick a patch (grand piano, strings, guitar, bass, two drum kits) and play it from the KeyLab with no noticeable delay.
2. Record what is played as a MIDI clip on a track.
3. Arrange clips on a timeline: move, trim start/end, split, copy, paste, duplicate, delete.
4. Ask AI to change a clip ("tighten the timing, make the left hand walk") or add a layer ("add soft strings under bars 5 to 8", "add a bass line", "put a snare roll and a build into bar 8").
5. Export the result as an audio file a game can load.
6. Import new patches into the patch list.

Everything stays MIDI in the MVP: AI layers are notes played by patches, not generated audio. Drums are MIDI too: a drum part is notes on a drum-kit patch, so grooves, fills, rolls and builds are all things AI can write.

## Facts that shape the design

Checked on this Mac on 2026-11-26.

- macOS 27.0.1, Xcode 27.1, Swift 6.4. `xcodegen` and `ffmpeg` are installed.
- The KeyLab Essential 61 mk3 is class-compliant USB MIDI with no onboard sounds, keys 36 to 96, sustain pedal on CC64. It shows up as four MIDI ports: `MIDI` (the keys), `DINTHRU`, `MCU/HUI` (its transport buttons, as DAW-control messages) and `ALV` (Analog Lab control). Only `MIDI` is for playing. With Chad's Yamaha FC4A the sustain pedal arrives the wrong way round (down reads as up), and restarting the keyboard with the pedal plugged in did not change that. Settings has a "Sustain pedal is reversed" switch that turns the values over as they come in, so recordings are stored the right way round. Arturia's MIDI Control Center also has a pedal polarity option under Device Settings, which would fix it for every app; a forum report says it did not help with this pedal.
- Apple's built-in synths render offline, so audio behaviour can be tested without speakers or a person listening.
- `AVAudioUnitSampler` is not safe for SoundFonts. It loads GeneralUser GS, but playing that bank's piano or string ensemble crashes the process inside Apple's code, live and offline. Guitar, bass and the drum kits play. Apple's other built-in synth, `AUMIDISynth`, plays all of them without crashing but cannot keep up with dense live playing (see M0 results), so sound banks play through TinySoundFont instead.
- The Logic, GarageBand and Sunday Keys sampler instruments on disk are a dead end. Of 1,967 `.exs` files, 5 are in the older format the sampler reads (individual WAV samples). The rest use a newer format with consolidated `.caf` samples and fail to load, including all 819 Sunday Keys instruments. Those sounds only play inside Logic and MainStage.
- Hosting plugins works. Probe: Analog Lab V (an Audio Unit instrument) instantiated in 0.9 s, played in an offline render, and exposes its own window and a saveable state. It does not expose a preset list to the host, so a sound is chosen in its own browser and then captured.
- Analog Lab V is the only third-party instrument plugin installed today.
- Analog Lab V inside the app (M2, 2026-11-26): loads in 0.6 to 0.7 s; a note stamped for a sample sounds 179 samples later (its own attack; Apple's DLS synth through the same path is 4 samples late); saving its state twice gives identical data (43 KB), and a second copy loaded from that state reports the same state back. Under the ten-note pile-up at a 128-frame buffer its slowest buffer took 1.5 ms of the 2.67 available, against 0.17 ms for the SoundFont piano. It never asked the host for the tempo while playing its starting sound.
- A plugin left loaded when the process exits crashes it: Analog Lab aborts in its own shutdown code if its window is open, and the audio thread crashes inside it if it is still rendering. Both were seen and are fixed by the exit rule below.
- The AI path works on the Claude Code login with no API key. Probe: headless `claude` (v2.1.332, built-in tools off, one test MCP tool, API key variables removed) was asked for a one-bar snare roll that builds, with a kick on each beat and a crash on the next downbeat. It made one tool call with 30 correct notes: 16ths into 32nds, velocity rising from 50 to 127. About 9 s on Sonnet at low effort, nearly all of it model time.
- macOS 27 deprecates the non-throwing `AVAudioEngine.connect` calls in favour of `connectNode(_:to:format:)`, and adds `connectMIDI(...eventListProvider:)`. The second one is unevaluated and may simplify MIDI scheduling.

## M0 results

Measured on 2026-11-26 with the code in `probes/`. Audio to listen to is in `probes/out/`.

**Playing**

- Key-to-speaker latency on the MacBook speakers, computed from the device's own figures: 5.7 to 8.3 ms at a 128-frame buffer, 8.3 to 13.7 ms at 256. The window in `probes` (`swift run -c release playprobe`) switches buffer sizes and patches for feeling the difference. A Scarlett 8i6 is also connected and untested.
- All thirteen trial patches from GeneralUser GS load and play: piano, strings, two guitars, two basses, seven drum kits.
- The kits differ less than their names suggest. Only keys 35 to 52 (kicks, snares, toms, hats) change between kits; from 53 up every kit plays the same samples, apart from three congas in the 808 kit. Jazz differs from Standard on 3 keys, Brush on 10, Room on 13, Electronic on 15, Power on 16, 808 on 23 (`render kitmap`). Real kit variety needs a drum plugin or a dedicated drum SoundFont.
- First hands-on test (Chad): changing the buffer left every patch on a thin sine tone with no way back. Cause and fix are in the scheduler rules below. The play probe now has a muted self-test (`PROBE_SELFTEST=1`) that drives its own controls and fingerprints the sound after each step; it passes for five buffer changes, kit switches and a simulated device change.
- Second hands-on test (Chad): fast ten-note piano chords broke up unless the buffer was 512. Measured with 24 strikes of ten notes about 90 ms apart (`render stress`): `AUMIDISynth` averages 0.2 ms a buffer but takes 5 to 9 ms for one buffer every third strike, longer than a whole buffer at 64, 128 and 256 frames, and the audio device reported 32 overloads at 64 and at 128. It does this with or without the pedal, and from 3 notes a strike up. TinySoundFont on the same script (`render tsfstress`): 0.14 ms at worst with 253 voices sounding.
- The play probe now plays sound banks through TinySoundFont (`probes/Sources/CTSF`). Its self-test on the real window code: slowest buffer 0.16 ms under the pile-up at 64 and 128 frames, no device overloads, kits switch, and the piano survives buffer and device changes with no workaround.
- GeneralUser GS is loud: the pile-up peaks at 4.7 times full scale at unity gain. The synth runs at -12 dB (fast, hard ten-note chords then peak near 0.85) and bends anything above 0.8 so it never passes 1.0.

**Scheduling**

- Offline: a note stamped with a sample time lands 3 samples after it, every time. Those 3 samples are the drum sample's own attack.
- Live: 16 hits scheduled about 150 ms ahead from a deliberately sloppy polling loop all landed the same 10 samples after their stamp, exactly 19,200 samples apart (0.4 s at 48 kHz). No jitter.
- With the synth left at 44.1 kHz on 48 kHz hardware, the same test drifted by 0.13%. Hence the rule to run instruments at the hardware rate.
- The three results above were measured on `AUMIDISynth`. On TinySoundFont our own code places events: eight clicks stamped ahead of time landed exactly 12,000 samples apart (0.25 s), live.

**AI** (headless `claude` on the Claude Code login, tools from a test MCP server editing a song file)

Task: "add a drum track and a bass track that fit this piano part", with a fill in bar 4 and a snare-roll build in bar 8, over an 8-bar piano clip.

| Model, effort | Note format | Time | Output tokens | Result |
|---|---|---|---|---|
| Sonnet, low | JSON objects | 44 s | 7,036 | 111 drum notes, 43 bass notes, all valid |
| Sonnet, low | rows | 26 s | 3,640 | 113 drum notes, 44 bass notes, all valid |
| Opus, low | rows | 31 s | 3,114 | 112 drum notes, 40 bass notes, all valid; moved to the ride cymbal for the second half |

- Every run read the song, checked the patch list, and wrote parts that sit on the grid, stay in the bass's range, and use the right drum numbers. Whether they sound good is for ears: `probes/out/ai/layers-*.wav` against `base.wav`.
- One process kept alive took three prompts in a row over stdin. "Make the piano's left hand walk" took 20 s, "now add a bass track that follows that new left hand" 8 s, "make it busier in bars 7 and 8" 5 s. Context carried between them. First sign of activity came 1.4 to 1.9 s after each prompt.
- Each session carries about 22,000 tokens of input beyond our own prompt and tools, from Claude Code's own setup. Worth trimming in M6.
- Two cheap speed-ups not yet tried: put the song and patch list in the prompt so the model skips two reading turns, and let it write several tracks in one turn.
- On Chad's own recorded take (43 piano notes at 96 bpm: C major arpeggios, then C minor, hand timing, starting in bar 2), Sonnet at low effort took 23 s to add 70 drum notes and 23 bass notes, all on the grid, and followed the move to C minor. To hear: `probes/out/ai/take.wav` against `take-layers-sonnet.wav`.

## Approach

Native Swift app, this Mac only, not sandboxed (it reads patch files from anywhere, hosts plugins, and launches the `claude` CLI).

| Area | Choice | Why |
|---|---|---|
| UI shell | SwiftUI (toolbar, sidebars, inspectors, document handling) | Least code for standard Mac chrome |
| Timeline and piano roll | Custom AppKit views with Core Animation layers | Direct mouse tracking, scroll and zoom; the playhead is its own layer so it moves without redrawing notes |
| Audio | `AVAudioEngine`: one instrument node per track into a mixer, then Apple's peak limiter at its shortest attack, then the output | Built in, low latency, offline rendering for export and tests. The limiter delays everything by 0.5 ms, which is the price of protecting the mix when several tracks sound at once |
| Patches | Two kinds: SoundFonts (`.sf2`) in TinySoundFont, a small MIT-licensed C synth built into the app, and hosted Audio Unit instrument plugins | Sound banks are instant and free; plugins are where the great sounds are. Both are an engine node that takes MIDI |
| MIDI in | CoreMIDI directly | A few dozen lines; no dependency |
| Playback | Our own lookahead scheduler handing each instrument time-stamped events through one queue type (the "port" in `ctsf.h`). Each buffer takes out the events that fall inside it: the SoundFont synth splits its buffer at each event's sample, and a plugin is given each event with its sample offset just before it is asked for the buffer | See below |
| AI | The installed `claude` CLI run headless as a subprocess on Chad's Claude Code login; the app exposes its tools to it as a local MCP server | Uses the subscription, no API key in the app. See below |
| Project build | Swift package for model, engine and AI (testable with `swift test`), thin app target generated by `xcodegen` | Fast command-line build and test loop |

### Why our own scheduler instead of `AVAudioSequencer`

`AVAudioSequencer` keeps its own copy of the tracks, so every edit would have to be mirrored into it, and its looping is per track. A scheduler that reads our model directly gives: edits that take effect while playing, one cycle region for all tracks, metronome and count-in, and the same code path for offline export. Built in M3 (`Transport.swift`, about 200 lines): every 5 ms it hands the engine the next 100 ms of notes, each stamped with the host time it should sound at, so the timer's jitter never reaches the audio.

Rules that came out of M0:

- Nothing is timed by waking up at the right moment. Every scheduled message carries a time stamp, and each audio buffer places it on a sample using the buffer's own time stamp. Live, the clock is the host clock; offline, sample counts stand in for it, so a bounce is exact. Measured through the real engine offline: notes a beat apart land exactly 24,000 samples apart, and a two-beat cycle repeats exactly every 48,000.
- Every instrument runs at the hardware sample rate.
- A buffer change is a full stop and restart. A paused engine goes silent if the buffer grows.
- The SoundFont synth's audio code never allocates and never waits. Voices and channels are allocated up front, and MIDI reaches the audio thread through a queue that thread only try-locks.
- Sound banks play at -12 dB into a soft limiter. Loudness comes from the speaker volume, not from running the synth hot.
- Do not put `AUMIDISynth` back in the live path. Besides the stalls above, it forgets its SoundFont after any engine stop and plays sine tones until replaced with a new instance.
- Plugins are driven from our own audio callback (an `AVAudioSourceNode` that calls the plugin's render block), not attached to the engine as nodes. That gives plugins the same queue, the same sample-exact timing live and offline, and the same stop behaviour as sound banks. Stopping releases held keys one by one as well as sending "all notes off", which not every plugin obeys.
- Plugins survive a buffer or device change: they are kept and set up again at the new sample rate, not reloaded.
- Before the app exits, in this order: close plugin windows (letting go of the plugin's view), stop the engine, let go of every plugin. Quitting does this; so do the self-test and the picture run. Two things were found holding a plugin past that point, each enough to crash the quit: the window keeps the view that has the keyboard (usually the plugin's) until told to drop it, and SwiftUI can keep a hosting view, and whatever its views refer to, alive after it leaves the window. So the bar above the plugin gets a model of its own that refers to nothing else.
- Our bar sits above the plugin's controls in the window, never over them. A title-bar accessory looked right but covered the top 36 points of Analog Lab, which is where its menu and sound browser buttons are. The window is sized to the plugin's view plus the bar and follows the plugin when it resizes itself.

### Live playing and recording

- KeyLab events go from the CoreMIDI callback straight to the armed track's instrument. The UI thread is not in that path.
- I/O buffer set to 128 frames. Key to speaker is 6.2 to 8.8 ms on the MacBook speakers (5.7 to 8.3 before the limiter's 0.5 ms).
- Recording stores each event with its CoreMIDI time stamp converted to a transport position, minus the output's own delay (the device's reported latency plus the limiter), so notes land where they were heard. That delay figure is the device's claim, not a measurement; a loopback test through the Scarlett would check it.
- Recorded: notes, sustain (CC64), pitch bend, mod wheel (CC1).

## Data model

Value types, times in ticks at 960 per quarter note.

- **Project**: tempo, time signature, tracks. One tempo per project in the MVP.
- **Track**: name, patch reference, volume, pan, mute, solo, colour, clips.
- **Clip**: start, length, content offset, notes, controller events, origin (recorded, AI with its prompt, imported). Trimming changes start/length/offset only; notes outside the window are kept, so a trim can be undone by dragging the edge back.
- **Note**: start, length, pitch, velocity.
- **Patch**: id, display name, kind (melodic or drums), playable range, drum map for drum kits (General MIDI layout unless changed), and a source: either sound-bank file + bank + program, or plugin id + saved plugin state.

All changes go through one command layer (`apply(edit)`), used by the UI, the AI tools and tests alike. Undo is a stack of project snapshots, cheap at MIDI sizes; a fader drag counts as one step. One AI request is one undo step.

Saved as a `.ctsounds` package containing `project.json`. Readable, diffable, and editable by an agent outside the app. There is no Save command: every change is written within a third of a second, and the app reopens the last project. New projects go in `~/Music/CTSounds/` unless another place is chosen.

## Patches

One patch list, two kinds of patch. Projects refer to patches by id.

**Sound-bank patches** get the app playing on day one.

- Library folder under Application Support. Importing an `.sf2` copies it in, lists the presets inside it, and adds the chosen ones to the patch list.
- The six starter patches are just pre-imported SoundFonts, so import is built in M1, not bolted on later.
- Starter bank: GeneralUser GS 2.0.3 (32 MB), already in `~/Library/Application Support/CTSounds/Patches/` with its licence. The licence allows private and commercial music; its author notes he cannot vouch for the origin of every sample.
- A better piano (Salamander Grand Piano is the candidate) can be imported later if the GeneralUser one is not good enough.
- TinySoundFont ignores a SoundFont's reverb and chorus sends and its modulators, so patches sound drier than in other players. A reverb on the master covers most of that; it is on the after-MVP list and moves into M1 if the dryness bothers Chad.

**Plugin patches** are the route to great sounds.

- Any installed Audio Unit instrument can back a patch. "Add Patch" in the library lists the installed plugins; choosing one adds a patch and a track playing it and opens the plugin's own window. Pick or shape a sound there, name it in the bar above the plugin, and press Save. The patch stores the plugin's state, so recalling it later needs no window.
- "Save as New Patch" in the same bar adds the current sound as another patch and moves the track onto it, so one session in the plugin's browser can fill the library. The slider button on a plugin track reopens the window.
- The state is the plugin's own (what an `.aupreset` file holds), kept as `<patch id>.aupreset` beside `patches.json`. The sound belongs to the patch, not to the track: Save changes it for every track and project that uses the patch, from the next time they load. Closing the window, or quitting, with a sound that differs from the saved one asks whether to keep it.
- The same plugin can back many patches (a piano, a string pad, a bass, all from Analog Lab V), each loaded as its own instance on its own track. Plugins load in the background (the track says "Loading…") and run inside the app's own process, at -6 dB to sit with the sound banks.
- Analog Lab V covers keys, strings, basses and synths today. It is weak on acoustic drums and guitar; those need a sample-based plugin installed alongside it. Which one is chosen in M2 by ear.
- Each plugin patch needs its kind, range and drum map filled in once, since AI reads them. Drum plugins default to the General MIDI layout.

Not pursued: reading Logic's or Sunday Keys' sampler instruments (see probe results), and writing our own sampler engine.

## Window layout

- Top: transport (play, stop, record, cycle, metronome), tempo, position.
- Left: track headers (name, patch picker, arm, mute, solo, volume).
- Centre: arrange timeline with ruler, grid, clips showing a miniature of their notes.
- Bottom: piano roll for the selected clip.
- Right: patch library and AI panel. `Cmd-K` opens a prompt bar scoped to the current selection.

Dark, dense, Logic-like. Space to play/stop, R to record, standard cut/copy/paste/duplicate/undo keys.

## AI

AI runs on Chad's Claude subscription through the Claude Code already installed on this Mac. The app holds no API key and never reads Claude's stored credentials.

How it is wired:

- The app runs a local MCP server that exposes the project tools listed below. The tools act on the open project in the running app, so the server lives inside the app: either served over local HTTP, or reached through a tiny stdio helper that relays to the app. Chosen in M0.
- For AI work the app launches the installed `claude` CLI headless (`claude -p`) with built-in tools off (`--tools ""`), only our server loaded (`--strict-mcp-config`, `--mcp-config`), our tools pre-approved (`--allowedTools "mcp__ctsounds__*"`), our own system prompt (`--system-prompt`) and streamed JSON output for progress.
- One process stays alive per open project and takes follow-up prompts on stdin, so "busier" or "not that last bit" continue the same conversation and skip the startup cost. The stdin message format is documented only for the SDK; confirm it in M0.
- API key variables are removed from the child's environment. Headless mode uses a key whenever one is present and would bill the API without saying so.
- `claude auth status` (exit code 0 or 1) tells the app whether Claude Code is logged in. If not, the AI panel says how to fix it.
- Not `--bare`: that mode skips the stored login.
- Model and effort are app settings passed as `--model` and `--effort`. Defaults are picked in M0 by ear and stopwatch.

Because the tools are an MCP server, any other Claude Code session can use them too. A session building a game can ask this app for a sound.

Sharing the app later: Claude Code's legal page (https://code.claude.com/docs/en/legal-and-compliance) says developers may not offer Claude.ai login in their own apps or route requests through other people's plan credentials, and should use API keys. A personal app driving your own unmodified Claude Code is the low-risk case, though the page does not address it in so many words. A shared build should therefore default to API keys, which is one environment variable on the same subprocess and needs no second code path. Re-read the terms before sharing.

Tools map onto the command layer:

- Read: project summary (tracks, patches, tempo, clip positions), notes of a clip or bar range, patch list with ranges and drum maps.
- Write notes: create a clip with notes, replace the notes in a bar range.
- Transform without rewriting notes: quantize, transpose, humanize, scale velocity, shift, halve or double time. These run as local code so they are exact and instant.
- Arrange: add track with a patch, move, trim, split, duplicate, delete clips, set tempo.

How results reach the user:

- An AI result is a **proposal**: a ghost take on the clip, or a ghost track for a new layer. Changed notes are highlighted in the piano roll.
- Audition it in context, then accept (Return), reject (Esc) or regenerate. Nothing enters the undo history until accepted.
- The request runs in the background with streamed progress. Playback and editing keep working meanwhile.

Notes go to and from the model as plain rows, one note per line: bar, beat, pitch, length, velocity. Pitch is a note name for melodic parts and a drum number for kits. M0 compared this with JSON objects: same musical result, half the output and 1.7 times faster.

## Milestones

Each ends with something to try at the keyboard.

- **M0 Probes** (throwaway code in `probes/`). Done 2026-11-26. Measured results are in "M0 results" above. Chad's verdict on playing, after the switch to TinySoundFont: "it worked great". He recorded a take and said to move on. He has not said whether the AI parts sound musical; that stays open until M6 and does not block the milestones before it.
- **M1 Play**. App shell, patch library with six starter SoundFont patches and import, tracks with patch picker and mixer controls, KeyLab plays the armed track. Done 2026-11-26; Chad: "all looks good". What is there:
  - Tracks with name (double-click to rename), patch menu, arm, mute, solo, fader, pan knob and level meter. One track is armed at a time and the keyboard plays it. The arrange lanes are drawn but empty until M3.
  - Patch library panel: double-click a patch for a new track. "Import SoundFont…" copies the file in and lists its presets; clicking a preset plays it from the keyboard before anything is added.
  - Settings: buffer size, with the key-to-speaker delay it gives.
  - Checked by 8 unit tests (`swift test`: edits, patch library, a note landing on its stamped sample, the limiter, and mute, solo, pan and fader through the real engine rendering offline) and by the app's own muted self-test (`CTSOUNDS_SELFTEST=1`: every starter patch sounds on a new track, patch change, mute, solo, three buffer changes, a ten-note pile-up at 0.18 ms for the slowest buffer, preset audition, deleting tracks).
  - Not in M1: tracks are not remembered between launches (save and open is M3), and there is no undo yet (M4). The limiter is per instrument for now; a limiter on the whole mix comes with playback in M3, when several tracks first sound at once.
- **M3 Record and play back**. Built 2026-11-26, ahead of M2 because Chad asked to record. Chad after trying it: "so far works great". What is there:
  - Transport in the toolbar: go to start, play/stop, record, a bar.beat display, tempo (click to edit), cycle and metronome switches. Keys: Space play/stop, R record, Return go to start, C cycle, K metronome, Delete removes the selected clip.
  - Record puts a clip on the armed track after a one-bar count-in, starting at the bar the playhead is in. Stopping returns the playhead to where recording began. A key struck up to a sixteenth early on the downbeat is moved onto it; other count-in notes are dropped. Clips cover whole bars.
  - Clips are drawn in the lanes with a miniature of their notes; a red band grows while recording. Click a clip to select it. Click the ruler to move the playhead, drag in it to set the cycle region. Two-finger scroll moves the timeline, pinch or Cmd-scroll zooms, and the view follows the playhead.
  - Projects save themselves and reopen at launch; File has New Project, Open and Save As. Undo and redo (pulled forward from M4, since a take can now be lost). Limiter on the whole mix.
  - Checked by 14 unit tests (adding: which notes play when, clip trimming, recording into a clip, save and open, and playback and cycling through the real engine offline, exact to the sample) and by the app's muted self-test, which now records a take with a key on each beat (they land within 4 ticks, about 2 ms), plays it back, undoes and redoes it, reloads the project from its file, and loops a cycle.
  - Not yet: recording while the cycle is on (it records straight through), punching in during playback, and moving or trimming clips (M4).
- **M2 Plugin patches**. Built 2026-11-26; waiting for Chad's hands-on check, which is also where the first set of Analog Lab patches gets made. What is there: everything under "Plugin patches" above.
  - Checked by 17 unit tests (adding: a plugin patch through the real engine offline, with Apple's DLS synth standing in, lands its note on the stamped sample, lets go of a held key when playback stops, comes back with its saved state on a second track, and a missing plugin says so; an unreadable patch list is set aside instead of written over) and by the app's muted self-test, which now loads Analog Lab V into the running engine, plays it, saves its sound as a new patch, loads that on a second track, and changes the buffer under it. The picture run opens the plugin window and then quits the way a person does; that is how the exit crashes were found.
  - Not checked: how the plugin's own controls look and behave in our window (the picture comes out black where the plugin draws), and anything by ear.
  - Not yet: the plugin is not told the tempo or where the playhead is, so tempo-synced arpeggios and delays run at the plugin's own tempo. The usual host hook was tried and Analog Lab's starting sound never called it, so this needs an arpeggiated sound and ears to get right. A sound changed and left unsaved after its window is closed is not asked about again at quit.
  - Still to pick, by ear: a drum plugin and a guitar plugin (see open question 1).
- **M4 Arrange**. Move, trim, split, copy, paste, duplicate; snap to grid. (Selecting and deleting a clip, zoom, and undo and redo arrived with M3.)
- **M5 Piano roll**. View notes; move, resize, draw, delete, set velocity; quantize. Drum clips label rows by drum name.
- **M6 AI**. Prompt bar, tool loop, proposals with audition and accept/reject, add-a-layer.
- **M7 Export**. Bounce full mix or cycle region to WAV and M4A, per-track stems, MIDI file export.

After the MVP, roughly in order of value:

1. Loop-safe export, where the tail of the last bar wraps into the first so game music loops without a click.
2. Audio tracks, and with them AI-generated sound effects.
3. Reverb send and per-track effects.
4. Controller lanes and tempo changes.

## Testing

- Model, commands, scheduler and AI tool handlers: unit tests in the Swift package (17 as of M2).
- Audio: offline renders asserted on (a note at beat 2 produces sound at the right sample; a muted track is silent; an export has the expected length).
- UI: built and driven by hand at each milestone, with screenshots. The app can save a picture of its own windows (`CTSOUNDS_SNAPSHOT=<file.png>`), which works where screen capture is not permitted.
- The whole app: `CTSOUNDS_SELFTEST=1` runs it muted through a script that uses the same calls as the UI and the MIDI thread, and prints ok or FAIL for each step.
- Both of those runs work in a throwaway project and a throwaway patch library (holding a link to the starter SoundFont), removed on exit. Check the exit code as well as the output: a crash on the way out prints nothing.

## Risks

- **Sound-bank engine.** Settled in M0: both Apple synths failed (`AVAudioUnitSampler` crashed on two presets, `AUMIDISynth` stalls under dense playing), so sound banks play through TinySoundFont, 2,000 lines of C we can read and fix. What is left: it caps at 256 voices (when full, a new note takes over the voice furthest into its release, and is dropped if none is releasing); and it has no reverb, chorus or modulators. The app's engine already renders offline through the same synth (the tests use it), so a bounce in M7 will sound like playing; only the throwaway renderer in `probes` still uses `AUMIDISynth`.
- **Plugin behaviour.** Plugins run inside the app's process, so a plugin that crashes takes the app with it; the project is saved within a third of a second of every change, so little is lost. Out-of-process loading was not tried: it costs time on every buffer and puts the plugin's window in another process. Analog Lab V plays through the offline engine, which is the path export will use. It is heavy next to a sound bank (see the facts above): several busy plugin tracks at once may need a 256-frame buffer.
- **Scheduler timing.** Measured sample-accurate in M0. Kept honest by sample-position assertions in offline renders.
- **AI wait time.** Measured in M0: about 9 s for a one-bar roll, 26 to 31 s for drums plus bass over 8 bars, 5 to 8 s for a follow-up tweak. AI is the one part of the app that is not instant, so it never blocks: it runs in the background, and each layer appears as soon as it is written.
- **AI musical quality.** The roll was correct; taste on longer parts is untested. M0 tests it, and proposals make a miss cost one keypress.
- **Dependence on the Claude Code CLI.** Its flags and output format can change between versions. Keep everything that touches the CLI in one small file and check `claude -v` at launch.
- **Timeline smoothness with many notes.** Layer-backed drawing, redraw only what changed; revisit only if it measures slow.

## Repository

The workspace repo ignores `projects/`, so this project has its own git repo, public on GitHub at https://github.com/carimura/ctaudio since 2026-11-26. It is public, so nothing personal goes in: recordings (`probes/takes/`), build output and sound files stay out through `.gitignore`. Build and test commands and the folder layout are in `README.md`. The Xcode project is generated from `project.yml` and is not checked in.

## Decisions

Made with Chad on 2026-11-26.

- AI layers are MIDI only in the MVP. That includes drum grooves, rolls and builds, and bass lines.
- AI uses Chad's Claude subscription through the local Claude Code CLI. No API key in the app. API-key mode is added if the app is ever shared.
- Start on SoundFonts, with plugin hosting inside the MVP (M2) as the route to great sounds.
- Plugin sounds are saved in patches, as planned, not in each track. A track's plugin can therefore sound different from its patch until the project is next opened; the window asks before that is lost.
- Recording (M3) was built before plugin hosting (M2). Chad asked on 2026-11-26 whether he could record yet, then said to move on to the next phase; recording was taken to be the phase he meant. Plugins follow.

## Open questions

1. Which plugin for acoustic drums, and which for guitar? By ear. Candidates from a quick search on 2026-11-26 (prices from round-up articles, not checked with the makers): drums, MT Power DrumKit 2 (free, Audio Unit) to start, then EZdrummer 3 or Addictive Drums 2 (about $179) if it falls short; guitar, Spitfire LABS (free; Audio Unit support not confirmed) to start, then Native Instruments Session Guitarist (about $99, runs inside Kontakt) or MusicLab RealGuitar (about $199, acoustic). Any Audio Unit instrument he installs shows up under Add Patch.
2. Default AI model and effort: faster and plainer, or slower and more musical? Decided in M0 by ear.
