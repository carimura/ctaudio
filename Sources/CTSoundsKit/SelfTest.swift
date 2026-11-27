import Foundation

extension Session {
    /// Drives the running app the way a person would (add tracks, switch patches, play keys, change the buffer)
    /// and prints what the engine did. Used with the output muted (`CTSOUNDS_SELFTEST=1`). Exits when done.
    public func runSelfTest() {
        setvbuf(stdout, nil, _IONBF, 0)
        DispatchQueue.global().async { [self] in
            var failures = 0
            func onMain<T>(_ body: () -> T) -> T { DispatchQueue.main.sync(execute: body) }
            func check(_ ok: Bool, _ text: String) {
                print((ok ? "ok    " : "FAIL  ") + text)
                if !ok { failures += 1 }
            }
            /// Presses keys through the same call the MIDI thread makes, and returns the armed track's meter reading.
            func strike(_ keys: [UInt8]) -> Float {
                Thread.sleep(forTimeInterval: 1.0)   // let the previous sound and its meter reading fall away
                for key in keys { receive(0x90, key, 100) }
                var loudest: Float = 0
                for _ in 0..<12 {
                    Thread.sleep(forTimeInterval: 0.03)
                    loudest = max(loudest, onMain { self.armedTrackID.flatMap { self.meters[$0] } ?? 0 })
                }
                for key in keys { receive(0x80, key, 0) }
                return loudest
            }
            func keys(for patchID: String) -> [UInt8] {
                switch onMain({ self.library[patchID]?.kind }) {
                case .drums: return [38]
                default: return patchID == "bass" ? [36] : [60, 64, 67]
                }
            }

            print("keyboards: \(onMain { self.midi.sources })")
            print("latency: \(onMain { self.latencyDescription })")
            check(engine.isRunning && onMain { self.engineProblem } == nil, "engine is running")
            check(onMain { self.library.patches.count } >= 6, "library has the starter patches")
            check(onMain { self.project.tracks.count == 1 && self.armedTrackID == self.project.tracks[0].id }, "starts with one armed track")

            for patch in onMain({ self.library.patches }) {
                onMain { _ = self.addTrack(patchID: patch.id) }
                let level = strike(keys(for: patch.id))
                check(level > 0.01, "\(patch.name) on a new track sounds (meter \(String(format: "%.2f", level)))")
            }

            let id = onMain { self.armedTrackID! }
            onMain { self.setPatch(id, patchID: "strings") }
            check(strike([60, 64, 67]) > 0.01 && onMain { self.project.tracks.last?.name } == "String Ensemble", "changing a track's patch changes its sound and name")
            onMain { self.apply(.setMute(id, true)) }
            check(strike([60]) < 0.005, "a muted track shows no level")
            onMain { self.apply(.setMute(id, false)); self.apply(.setSolo(self.project.tracks[0].id, true)) }
            check(strike([60]) < 0.005, "a track is silent while another is soloed")
            onMain { self.apply(.setSolo(self.project.tracks[0].id, false)) }

            for frames in [64, 256, 128] {
                onMain { self.setBufferFrames(frames) }
                check(strike([60, 64, 67]) > 0.01 && engine.isRunning, "still plays after switching the buffer to \(frames)")
            }

            onMain { self.arm(self.project.tracks[0].id) }
            _ = engine.takeWorstRenderMs()
            receive(0xB0, 64, 127)
            for strike in 0..<24 {   // fast ten-note chords with the pedal down
                let base = UInt8(36 + (strike * 5) % 36)
                for i in 0..<10 { receive(0x90, base + UInt8(i * 3), 127) }
                Thread.sleep(forTimeInterval: 0.06)
                for i in 0..<10 { receive(0x80, base + UInt8(i * 3), 0) }
                Thread.sleep(forTimeInterval: 0.03)
            }
            receive(0xB0, 64, 0)
            let worst = engine.takeWorstRenderMs()
            check(worst < 128.0 / 48, "piano pile-up at buffer 128: slowest buffer \(String(format: "%.3f", worst)) ms of 2.67 allowed")

            onMain { self.engine.audition(file: "GeneralUser-GS.sf2", bank: 128, program: 40) }
            receive(0x90, 38, 100)
            Thread.sleep(forTimeInterval: 0.3)
            onMain { self.engine.stopAudition() }
            check(strike([60, 64, 67]) > 0.01, "the armed track plays again after auditioning a preset")

            // Record on the piano track: a bar of count-in, then a key on each beat of bar 1.
            func waitUntil(tick: Double) { while transport.position < tick { Thread.sleep(forTimeInterval: 0.001) } }
            onMain { self.setTempo(120); self.seek(to: 0); self.record() }
            check(onMain { self.isRecording } && transport.position < 0, "recording starts with a count-in before bar 1")
            for (beat, key) in [UInt8(60), 62, 64, 65].enumerated() {
                waitUntil(tick: Double(beat * ticksPerBeat))
                receive(0x90, key, 100)
                Thread.sleep(forTimeInterval: 0.2)
                receive(0x80, key, 0)
            }
            waitUntil(tick: Double(3 * ticksPerBeat + 700))
            onMain { self.stop() }
            let take = onMain { self.project.tracks[0].clips.first }
            let starts = take?.notes.map(\.start) ?? []
            let onTheBeats = starts.count == 4 && zip(starts, [0, 960, 1920, 2880]).allSatisfy { abs($0 - $1) <= 15 }
            check(take?.start == 0 && take?.length == 4 * ticksPerBeat && onTheBeats && take?.notes.map(\.pitch) == [60, 62, 64, 65],
                  "the take is a one-bar clip with the four notes on the beats (starts \(starts), 960 ticks to a beat)")
            check(onMain { self.selectedClipID == take?.id } && transport.position == 0, "the new clip is selected and the playhead is back where recording began")

            // Play it back with nothing touching the keys.
            Thread.sleep(forTimeInterval: 1.5)
            onMain { self.setMetronome(false); self.play() }
            var loudest: Float = 0
            while transport.position < Double(3 * ticksPerBeat) {
                Thread.sleep(forTimeInterval: 0.03)
                loudest = max(loudest, onMain { self.meters[self.project.tracks[0].id] ?? 0 })
            }
            onMain { self.stop() }
            check(loudest > 0.01, "playing the take back makes sound (meter \(String(format: "%.2f", loudest)))")

            onMain { self.undo() }
            let gone = onMain { self.project.tracks[0].clips.isEmpty }
            onMain { self.redo() }
            check(gone && onMain { self.project.tracks[0].clips.first } == take, "undo removes the take and redo brings it back")

            let before = onMain { self.project }
            onMain { self.open(self.projectURL) }
            check(onMain { self.project } == before, "the project comes back the same from its file")

            // A two-beat cycle: the playhead must keep coming back instead of running on.
            onMain { self.apply(.setCycle(on: true, start: 0, end: 2 * ticksPerBeat)); self.goToStart(); self.play() }
            var furthest = 0.0, cameBack = false, last = 0.0
            for _ in 0..<120 {
                Thread.sleep(forTimeInterval: 0.02)
                let now = transport.position
                furthest = max(furthest, now)
                if now < last - 100 { cameBack = true }
                last = now
            }
            onMain { self.stop(); self.apply(.setCycle(on: false, start: 0, end: 2 * ticksPerBeat)) }
            check(cameBack && furthest < Double(2 * ticksPerBeat) + 10, "with the cycle on, playback loops (furthest tick \(Int(furthest)) of \(2 * ticksPerBeat))")

            // A plugin patch, if a plugin is installed: the real thing, loaded into the running engine.
            if let plugin = PatchLibrary.installedPlugins().first {
                func loaded() -> Bool {
                    for _ in 0..<600 where onMain({ self.pluginStatus.values.contains("Loading…") }) { Thread.sleep(forTimeInterval: 0.05) }
                    return onMain { self.pluginStatus.isEmpty }
                }
                let began = Date()
                let first = onMain { self.newPluginPatch(plugin)! }
                check(loaded() && onMain { self.plugin(for: first) } != nil,
                      "\(plugin.name) loads on a new track (\(String(format: "%.1f", Date().timeIntervalSince(began))) s)")
                let level = strike([60, 64, 67])
                check(level > 0.01, "\(plugin.name) sounds (meter \(String(format: "%.2f", level)))")
                _ = engine.takeWorstRenderMs()
                for strike in 0..<12 {   // fast ten-note chords
                    let base = UInt8(36 + (strike * 5) % 36)
                    for i in 0..<10 { receive(0x90, base + UInt8(i * 3), 127) }
                    Thread.sleep(forTimeInterval: 0.06)
                    for i in 0..<10 { receive(0x80, base + UInt8(i * 3), 0) }
                    Thread.sleep(forTimeInterval: 0.03)
                }
                let slowest = engine.takeWorstRenderMs()
                check(slowest < 128.0 / 48, "\(plugin.name) pile-up at buffer 128: slowest buffer \(String(format: "%.3f", slowest)) ms of 2.67 allowed")

                onMain { self.savePluginPatch(first, name: "Self-test sound", kind: .melodic, asNew: true) }
                let saved = onMain { self.library.patches.last! }
                check(saved.name == "Self-test sound" && onMain { self.library.pluginState(of: saved.id) != nil && self.plugin(for: first) != nil }
                      && onMain { self.project.tracks.last.map { $0.patchID == saved.id && $0.name == saved.name } == true },
                      "saving the sound as a new patch moves the track onto it, with the plugin still loaded")
                let second = onMain { self.addTrack(patchID: saved.id)! }
                check(loaded() && strike([60, 64, 67]) > 0.01, "a second track on the saved patch loads and sounds")
                let same = onMain { (self.plugin(for: second)?.fullState as NSDictionary?) == (self.library.pluginState(of: saved.id) as NSDictionary?) }
                print("info  the reloaded plugin reports exactly the state it was saved with: \(same)")
                onMain { self.setBufferFrames(256) }
                check(strike([60, 64, 67]) > 0.01 && onMain { self.plugin(for: second) } != nil, "the plugin still plays after a buffer change, without reloading")
                onMain { self.setBufferFrames(128) }
            } else {
                print("skip  no instrument plugin is installed")
            }

            let extra = onMain { self.project.tracks.dropFirst().map(\.id) }
            onMain { extra.forEach { self.apply(.removeTrack($0)) } }
            check(onMain { self.project.tracks.count == 1 && self.armedTrackID == self.project.tracks[0].id } && strike([60]) > 0.01,
                  "after deleting the other tracks the first one is armed and plays")

            try? FileManager.default.removeItem(at: onMain { self.projectURL })
            print(failures == 0 ? "self-test passed" : "self-test FAILED (\(failures))")
            onMain { self.engine.shutDown() }
            exit(failures == 0 ? 0 : 1)
        }
    }
}
