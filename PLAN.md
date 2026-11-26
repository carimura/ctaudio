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
- The KeyLab Essential 61 mk3 is class-compliant USB MIDI with no onboard sounds, keys 36 to 96, sustain pedal on CC64. It shows up as four MIDI ports: `MIDI` (the keys), `DINTHRU`, `MCU/HUI` (its transport buttons, as DAW-control messages) and `ALV` (Analog Lab control). Only `MIDI` is for playing.
- Apple's built-in synths render offline, so audio behaviour can be tested without speakers or a person listening.
- `AVAudioUnitSampler` is not safe for SoundFonts. It loads GeneralUser GS, but playing that bank's piano or string ensemble crashes the process inside Apple's code, live and offline. Guitar, bass and the drum kits play. Apple's other built-in synth, `AUMIDISynth`, plays all of them without crashing but cannot keep up with dense live playing (see M0 results), so sound banks play through TinySoundFont instead.
- The Logic, GarageBand and Sunday Keys sampler instruments on disk are a dead end. Of 1,967 `.exs` files, 5 are in the older format the sampler reads (individual WAV samples). The rest use a newer format with consolidated `.caf` samples and fail to load, including all 819 Sunday Keys instruments. Those sounds only play inside Logic and MainStage.
- Hosting plugins works. Probe: Analog Lab V (an Audio Unit instrument) instantiated in 0.9 s, played in an offline render, and exposes its own window and a saveable state. It does not expose a preset list to the host, so a sound is chosen in its own browser and then captured.
- Analog Lab V is the only third-party instrument plugin installed today.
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
| Audio | `AVAudioEngine`, one instrument node per track into a mixer, limiter on the master | Built in, low latency, offline rendering for export and tests |
| Patches | Two kinds: SoundFonts (`.sf2`) in TinySoundFont, a small MIT-licensed C synth built into the app, and hosted Audio Unit instrument plugins | Sound banks are instant and free; plugins are where the great sounds are. Both are an engine node that takes MIDI |
| MIDI in | CoreMIDI directly | A few dozen lines; no dependency |
| Playback | Our own lookahead scheduler handing each instrument time-stamped events: our SoundFont node splits its buffer at the event's sample, plugins get `scheduleMIDIEventBlock` | See below |
| AI | The installed `claude` CLI run headless as a subprocess on Chad's Claude Code login; the app exposes its tools to it as a local MCP server | Uses the subscription, no API key in the app. See below |
| Project build | Swift package for model, engine and AI (testable with `swift test`), thin app target generated by `xcodegen` | Fast command-line build and test loop |

### Why our own scheduler instead of `AVAudioSequencer`

`AVAudioSequencer` keeps its own copy of the tracks, so every edit would have to be mirrored into it, and its looping is per track. A scheduler that reads our model directly is roughly 200 lines and gives: edits that take effect while playing, one cycle region for all tracks, metronome and count-in, and the same code path for offline export. It wakes every few milliseconds and schedules the next ~50 ms of events at exact sample positions, so timer jitter does not reach the audio. M0 measured this: see below.

Rules that came out of M0:

- The transport counts samples, not wall-clock time.
- Every instrument runs at the hardware sample rate.
- A buffer change is a full stop and restart. A paused engine goes silent if the buffer grows.
- The SoundFont synth's audio code never allocates and never waits. Voices and channels are allocated up front, and MIDI reaches the audio thread through a queue that thread only try-locks.
- Sound banks play at -12 dB into a soft limiter. Loudness comes from the speaker volume, not from running the synth hot.
- Do not put `AUMIDISynth` back in the live path. Besides the stalls above, it forgets its SoundFont after any engine stop and plays sine tones until replaced with a new instance.

### Live playing and recording

- KeyLab events go from the CoreMIDI callback straight to the armed track's instrument. The UI thread is not in that path.
- I/O buffer set to 128 frames. Target: under 10 ms from key to sound, measured in M0.
- Recording stores each event with its CoreMIDI timestamp converted to a transport position, minus output latency, so notes land where they were heard.
- Recorded: notes, sustain (CC64), pitch bend, mod wheel (CC1).

## Data model

Value types, times in ticks at 960 per quarter note.

- **Project**: tempo, time signature, tracks. One tempo per project in the MVP.
- **Track**: name, patch reference, volume, pan, mute, solo, colour, clips.
- **Clip**: start, length, content offset, notes, controller events, origin (recorded, AI with its prompt, imported). Trimming changes start/length/offset only; notes outside the window are kept, so a trim can be undone by dragging the edge back.
- **Note**: start, length, pitch, velocity.
- **Patch**: id, display name, kind (melodic or drums), playable range, drum map for drum kits (General MIDI layout unless changed), and a source: either sound-bank file + bank + program, or plugin id + saved plugin state.

All changes go through one command layer (`apply(edit)`), used by the UI, the AI tools and tests alike. Undo is a stack of project snapshots, cheap at MIDI sizes. One AI request is one undo step.

Saved as a `.ctsounds` package containing `project.json`. Readable, diffable, and editable by an agent outside the app.

## Patches

One patch list, two kinds of patch. Projects refer to patches by id.

**Sound-bank patches** get the app playing on day one.

- Library folder under Application Support. Importing an `.sf2` copies it in, lists the presets inside it, and adds the chosen ones to the patch list.
- The six starter patches are just pre-imported SoundFonts, so import is built in M1, not bolted on later.
- Starter bank: GeneralUser GS 2.0.3 (32 MB), already in `~/Library/Application Support/CTSounds/Patches/` with its licence. The licence allows private and commercial music; its author notes he cannot vouch for the origin of every sample.
- A better piano (Salamander Grand Piano is the candidate) can be imported later if the GeneralUser one is not good enough.
- TinySoundFont ignores a SoundFont's reverb and chorus sends and its modulators, so patches sound drier than in other players. A reverb on the master covers most of that; it is on the after-MVP list and moves into M1 if the dryness bothers Chad.

**Plugin patches** are the route to great sounds.

- Any installed Audio Unit instrument can back a patch. "New patch from plugin" opens the plugin's own window; pick or shape a sound there, then save. The patch stores the plugin's state, so recalling it later needs no window.
- The same plugin can back many patches (a piano, a string pad, a bass, all from Analog Lab V), each loaded as its own instance on its own track.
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
- **M1 Play**. App shell, patch library with six starter SoundFont patches and import, tracks with patch picker and mixer controls, KeyLab plays the armed track. Built 2026-11-26, waiting for Chad's hands-on check. What is there:
  - Tracks with name (double-click to rename), patch menu, arm, mute, solo, fader, pan knob and level meter. One track is armed at a time and the keyboard plays it. The arrange lanes are drawn but empty until M3.
  - Patch library panel: double-click a patch for a new track. "Import SoundFont…" copies the file in and lists its presets; clicking a preset plays it from the keyboard before anything is added.
  - Settings: buffer size, with the key-to-speaker delay it gives.
  - Checked by 8 unit tests (`swift test`: edits, patch library, a note landing on its stamped sample, the limiter, and mute, solo, pan and fader through the real engine rendering offline) and by the app's own muted self-test (`CTSOUNDS_SELFTEST=1`: every starter patch sounds on a new track, patch change, mute, solo, three buffer changes, a ten-note pile-up at 0.18 ms for the slowest buffer, preset audition, deleting tracks).
  - Not in M1: tracks are not remembered between launches (save and open is M3), and there is no undo yet (M4). The limiter is per instrument for now; a limiter on the whole mix comes with playback in M3, when several tracks first sound at once.
- **M2 Plugin patches**. Host Audio Unit instruments, show the plugin window, save and recall state as patches. Build a first set of great-sounding patches from Analog Lab V and pick a drum and guitar plugin.
- **M3 Record and play back**. Transport, metronome, count-in, record to a clip, scheduler playback, cycle region, save and open, limiter on the whole mix.
- **M4 Arrange**. Select, move, trim, split, copy, paste, duplicate, delete; snap to grid; zoom; undo and redo.
- **M5 Piano roll**. View notes; move, resize, draw, delete, set velocity; quantize. Drum clips label rows by drum name.
- **M6 AI**. Prompt bar, tool loop, proposals with audition and accept/reject, add-a-layer.
- **M7 Export**. Bounce full mix or cycle region to WAV and M4A, per-track stems, MIDI file export.

After the MVP, roughly in order of value:

1. Loop-safe export, where the tail of the last bar wraps into the first so game music loops without a click.
2. Audio tracks, and with them AI-generated sound effects.
3. Reverb send and per-track effects.
4. Controller lanes and tempo changes.

## Testing

- Model, commands, scheduler and AI tool handlers: unit tests in the Swift package.
- Audio: offline renders asserted on (a note at beat 2 produces sound at the right sample; a muted track is silent; an export has the expected length).
- UI: built and driven by hand at each milestone, with screenshots. The app can save a picture of its own windows (`CTSOUNDS_SNAPSHOT=<file.png>`), which works where screen capture is not permitted.
- The whole app: `CTSOUNDS_SELFTEST=1` runs it muted through a script that uses the same calls as the UI and the MIDI thread, and prints ok or FAIL for each step.

## Risks

- **Sound-bank engine.** Settled in M0: both Apple synths failed (`AVAudioUnitSampler` crashed on two presets, `AUMIDISynth` stalls under dense playing), so sound banks play through TinySoundFont, 2,000 lines of C we can read and fix. What is left: it caps at 256 voices (when full, a new note takes over the voice furthest into its release, and is dropped if none is releasing); and it has no reverb, chorus or modulators. The app's engine already renders offline through the same synth (the tests use it), so a bounce in M7 will sound like playing; only the throwaway renderer in `probes` still uses `AUMIDISynth`.
- **Plugin behaviour.** A hosted plugin can be slow to load, crash, or behave differently in offline export. Load plugins out of process where they allow it, and test export with Analog Lab V in M2.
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

## Open questions

1. Which plugin for acoustic drums, and which for guitar? Decided in M2 by ear.
2. Default AI model and effort: faster and plainer, or slower and more musical? Decided in M0 by ear.
