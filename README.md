# CTSounds

A small native Mac music workstation built around one loop: play a part on a MIDI keyboard, record it as MIDI, then ask AI to change it or add layers. The plan, the decisions behind it and every measurement are in [PLAN.md](PLAN.md). Read that first.

Status: milestone M1 (play). Tracks with a patch picker, fader, pan, mute and solo. The keyboard plays the armed track. SoundFonts can be imported into the patch library. Recording, arranging, AI and export come in M3 to M7; nothing is saved between launches yet.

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
swift test -c release                      # model, patch library, synth timing, mixer
APP=build/Build/Products/Release/CTSounds.app/Contents/MacOS/CTSounds
CTSOUNDS_SELFTEST=1 $APP                   # the real app, muted, driven by a script; prints ok/FAIL lines
CTSOUNDS_SNAPSHOT=/tmp/ctsounds.png $APP   # the app saves a picture of its own window and exits
```

## Layout

- `Sources/CTSF`: TinySoundFont (`tsf.h`, MIT) and the audio-thread code around it, in C.
- `Sources/CTSoundsKit`: model and edits, patch library, audio engine, MIDI input, the session that ties them together.
- `App`: the SwiftUI app. No logic of its own.
- `Tests`: unit tests for the kit.
- `probes`: throwaway M0 code and its results (play window, offline renderer, headless-Claude harness).
