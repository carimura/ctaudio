# CTSounds

A small native Mac music workstation built around one loop: play a part on a MIDI keyboard, record it as MIDI, then ask AI to change it or add layers. The plan, the decisions behind it and every measurement are in [PLAN.md](PLAN.md). Read that first.

Status: milestones M1 (play), M3 (record and play back) and M2 (plugin instruments) are built; M4 (arranging clips) is next.

- Tracks with a patch picker, fader, pan, mute and solo. The keyboard plays the armed track.
- Record onto the armed track after a one-bar count-in, play it back, loop a cycle region, undo and redo.
- SoundFonts can be imported into the patch library. Installed Audio Unit instrument plugins can be turned into patches: pick a sound in the plugin's own window, name it, save.
- Projects are `.ctsounds` packages, by default in `~/Music/CTSounds/`. They save themselves on every change and the last one reopens at launch.

Keys: Space play/stop, R record, Return go to start, C cycle, K metronome, Delete removes the selected clip, Cmd-Z undo. Click the ruler to move the playhead, drag in it to set the cycle region. Two-finger scroll moves the timeline; pinch or Cmd-scroll zooms.

## Build and run

```sh
xcodegen generate
xcodebuild -project CTSounds.xcodeproj -scheme CTSounds -configuration Release -derivedDataPath build build
open build/Build/Products/Release/CTSounds.app
```

Build Release. The synth is C code, and an unoptimized Debug build may not keep up at small buffer sizes.

The starter sounds come from `GeneralUser-GS.sf2`, which lives outside this repo in `~/Library/Application Support/CTSounds/Patches/`, next to `patches.json` (the patch list).

## Test

```sh
swift test -c release                      # edits, patch library, note timing, mixer, recording, playback, files, plugins
APP=build/Build/Products/Release/CTSounds.app/Contents/MacOS/CTSounds
CTSOUNDS_SELFTEST=1 $APP                   # the real app, muted, driven by a script; prints ok/FAIL lines
CTSOUNDS_SNAPSHOT=/tmp/ctsounds.png $APP   # the app saves a picture of its own window and exits
```

The last two work in a throwaway project and patch library. With `CTSOUNDS_SNAPSHOT_PLUGIN=1` as well, the picture run adds a plugin patch and opens its window. Check the exit code of both: a crash on the way out prints nothing.

## Layout

- `Sources/CTSF`: TinySoundFont (`tsf.h`, MIT) and the audio-thread code around it, in C, including the queue that carries time-stamped MIDI to every instrument.
- `Sources/CTSoundsKit`: model and edits, patch library, audio engine, transport (playback and recording), MIDI input, the session that ties them together.
- `App`: the SwiftUI app. No logic of its own.
- `Tests`: unit tests for the kit.
- `probes`: throwaway M0 code and its results (play window, offline renderer, headless-Claude harness).
