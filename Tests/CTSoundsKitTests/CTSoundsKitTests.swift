import XCTest
import CTSF
@testable import CTSoundsKit

final class ModelTests: XCTestCase {
    func testEditsChangeTheProject() {
        var project = Project()
        let piano = Track(name: "Piano", patchID: "piano"), drums = Track(name: "Drums", patchID: "drums", colour: 1)
        project.apply(.addTrack(piano))
        project.apply(.addTrack(drums))
        project.apply(.renameTrack(piano.id, "Keys"))
        project.apply(.setPatch(piano.id, patchID: "strings"))
        project.apply(.setVolume(piano.id, 2))      // out of range: held at the top of the fader
        project.apply(.setPan(piano.id, -0.5))
        XCTAssertEqual(project.tracks.map(\.name), ["Keys", "Drums"])
        XCTAssertEqual(project.tracks[0].patchID, "strings")
        XCTAssertEqual(project.tracks[0].volume, 1)
        XCTAssertEqual(project.tracks[0].pan, -0.5)
        project.apply(.removeTrack(piano.id))
        XCTAssertEqual(project.tracks.map(\.id), [drums.id])
    }

    func testFaderIsUnityByDefaultAndSilentAtTheBottom() {
        var track = Track(name: "Piano", patchID: "piano")
        XCTAssertEqual(track.gain, 1, accuracy: 1e-9)
        track.volume = 0
        XCTAssertEqual(track.gain, 0)
    }

    func testSoloSilencesTheOthersAndMuteWins() {
        var project = Project()
        let a = Track(name: "A", patchID: "piano"), b = Track(name: "B", patchID: "bass")
        project.apply(.addTrack(a))
        project.apply(.addTrack(b))
        project.apply(.setSolo(a.id, true))
        XCTAssertEqual(project.audibleGain(of: project.tracks[0]), 1, accuracy: 1e-9)
        XCTAssertEqual(project.audibleGain(of: project.tracks[1]), 0)
        project.apply(.setMute(a.id, true))
        XCTAssertEqual(project.audibleGain(of: project.tracks[0]), 0)
    }
}

/// These need the starter SoundFont, which lives outside the repo. They are skipped where it is not installed.
final class SoundTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        let source = PatchLibrary.defaultFolder.appendingPathComponent(PatchLibrary.starterFile)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "the starter SoundFont is not installed")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ctsounds-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(PatchLibrary.starterFile), withDestinationURL: source)
    }

    override func tearDown() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testNewLibraryStartsWithSixPatchesAndRemembersChanges() throws {
        let library = PatchLibrary(folder: folder)
        XCTAssertEqual(library.patches.map(\.id), ["piano", "strings", "guitar", "bass", "drums", "drums-808"])
        XCTAssertEqual(library["drums"]?.kind, .drums)

        let presets = library.presets(inFile: PatchLibrary.starterFile)
        XCTAssertGreaterThan(presets.count, 100)
        let harp = try XCTUnwrap(presets.first { $0.bank == 0 && $0.program == 46 })
        let brushes = try XCTUnwrap(presets.first { $0.bank == 128 && $0.program == 40 })
        XCTAssertEqual(brushes.kind, .drums)
        library.add([harp, brushes], fromFile: PatchLibrary.starterFile)
        library.add([harp], fromFile: PatchLibrary.starterFile)   // already there: no duplicate
        XCTAssertEqual(library.patches.count, 8)
        library.remove("guitar")

        let reopened = PatchLibrary(folder: folder)
        XCTAssertEqual(reopened.patches.count, 7)
        XCTAssertEqual(reopened["generaluser-gs-0-46"]?.name, harp.name)
        XCTAssertNil(reopened["guitar"])
    }

    func testAnUnreadablePatchListIsSetAsideNotWrittenOver() throws {
        let list = folder.appendingPathComponent("patches.json")
        try Data("not a patch list".utf8).write(to: list)
        XCTAssertEqual(PatchLibrary(folder: folder).patches.count, 6)   // carries on with the starter patches
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("patches (unreadable") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(kept[0]), encoding: .utf8), "not a patch list")
    }

    func testImportCopiesTheFileInOnce() throws {
        let library = PatchLibrary(folder: folder)
        let outside = folder.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = outside.appendingPathComponent("Tiny.sf2")
        try Data(repeating: 1, count: 100).write(to: file)
        XCTAssertEqual(try library.importFile(file), "Tiny.sf2")
        XCTAssertEqual(try library.importFile(file), "Tiny.sf2")          // same file again: reused
        try Data(repeating: 2, count: 200).write(to: file)
        XCTAssertEqual(try library.importFile(file), "Tiny 2.sf2")        // same name, different file: both kept
        XCTAssertEqual(library.presets(inFile: "Tiny.sf2"), [])           // not a real SoundFont: nothing to offer
    }

    private func instrument(_ library: PatchLibrary, bank: Int, program: Int) throws -> SoundFontInstrument {
        let font = try XCTUnwrap(library.font(PatchLibrary.starterFile))
        let index = try XCTUnwrap(library.presetIndex(in: font, bank: bank, program: program))
        return try XCTUnwrap(SoundFontInstrument(font: font, presetIndex: index, sampleRate: 48000))
    }

    func testNoteLandsOnTheSampleItWasStampedFor() throws {
        let snare = try instrument(PatchLibrary(folder: folder), bank: 128, program: 0)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerSample = 1e9 / 48000 * Double(timebase.denom) / Double(timebase.numer)
        func host(_ sample: Int) -> UInt64 { 1_000_000 + UInt64((Double(sample) * ticksPerSample).rounded()) }

        snare.send(0x90, 38, 127, at: host(10_000))
        var output: [Float] = []
        var left = [Float](repeating: 0, count: 512), right = left
        for block in 0..<40 {
            snare.render(hostTime: host(block * 512), frames: 512, left: &left, right: &right)
            output += left
        }
        let first = try XCTUnwrap(output.firstIndex { abs($0) > 1e-4 })
        // The drum sample itself starts with a few near-silent samples.
        XCTAssertTrue((10_000...10_008).contains(first), "first sound at sample \(first)")
    }

    func testLoudPlayingNeverPassesFullScale() throws {
        let piano = try instrument(PatchLibrary(folder: folder), bank: 0, program: 0)
        for key in 36..<76 { piano.send(0x90, UInt8(key), 127) }
        var left = [Float](repeating: 0, count: 24_000), right = left
        piano.render(hostTime: 0, frames: 24_000, left: &left, right: &right)
        let peak = (left + right).map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.8, "forty hard notes at once should reach the limiter")
        XCTAssertLessThanOrEqual(peak, 1)
        XCTAssertEqual(piano.takePeak(), peak, accuracy: 1e-6)
        XCTAssertEqual(piano.takePeak(), 0)   // taking the peak resets it
    }

    func testMuteSoloPanAndFaderReachTheOutput() throws {
        let engine = AudioEngine(library: PatchLibrary(folder: folder), offlineSampleRate: 48000)
        var project = Project()
        let piano = Track(name: "Piano", patchID: "piano"), bass = Track(name: "Bass", patchID: "bass")
        project.apply(.addTrack(piano))
        project.apply(.addTrack(bass))

        /// Applies edits, plays a note on the piano track, and returns the loudest sample on each side.
        func peaks(_ edits: [Edit]) throws -> (left: Float, right: Float) {
            edits.forEach { project.apply($0) }
            engine.update(project, armed: piano.id)
            _ = try engine.renderOffline(frames: 9_600)      // let the last note and any level change settle
            engine.play(0x90, 60, 100)
            let (left, right) = try engine.renderOffline(frames: 12_000)
            engine.play(0x80, 60, 0)
            return (left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
        }

        let normal = try peaks([])
        XCTAssertGreaterThan(normal.left, 0.01)
        XCTAssertGreaterThan(normal.right, 0.01)

        let quiet = try peaks([.setVolume(piano.id, Track.unityVolume / 2)])
        XCTAssertEqual(quiet.left / normal.left, 0.25, accuracy: 0.05)   // half the fader is a quarter of the gain

        let muted = try peaks([.setVolume(piano.id, Track.unityVolume), .setMute(piano.id, true)])
        XCTAssertLessThan(max(muted.left, muted.right), 1e-4)

        let otherSoloed = try peaks([.setMute(piano.id, false), .setSolo(bass.id, true)])
        XCTAssertLessThan(max(otherSoloed.left, otherSoloed.right), 1e-4)

        let hardLeft = try peaks([.setSolo(bass.id, false), .setPan(piano.id, -1)])
        XCTAssertGreaterThan(hardLeft.left, 0.01)
        XCTAssertLessThan(hardLeft.right, hardLeft.left * 0.01)
    }
}

final class SequenceTests: XCTestCase {
    private let bar = 4 * ticksPerBeat

    func testNotesPlayAtTheirPlaceOnTheTimelineAndStopWithTheirClip() {
        var project = Project()
        let track = Track(name: "Piano", patchID: "piano")
        project.apply(.addTrack(track))
        // A clip in bar 2, one bar long, trimmed so it begins one beat into its content.
        var clip = Clip(start: bar, length: bar, notes: [
            Note(start: 0, length: 480, pitch: 60, velocity: 100),            // before the trimmed start: silent
            Note(start: 960, length: 480, pitch: 62, velocity: 90),           // first thing heard, at the clip's start
            Note(start: 4320, length: 4000, pitch: 64, velocity: 80),         // rings past the clip's end: cut there
            Note(start: 6000, length: 100, pitch: 65, velocity: 70),          // after the clip's end: silent
        ])
        clip.offset = 960
        project.apply(.addClip(trackID: track.id, clip))

        let heard = project.messages(from: 0, to: 100_000)
        XCTAssertEqual(heard.map(\.tick), [bar, bar + 480, bar + 3360, 2 * bar])
        XCTAssertEqual(heard.map(\.d1), [62, 62, 64, 64])
        XCTAssertEqual(heard.map(\.status), [0x90, 0x80, 0x90, 0x80])

        // Only what starts inside the asked-for range, but always with its note-off.
        XCTAssertEqual(project.messages(from: bar + 1, to: bar + 3361).map(\.tick), [bar + 3360, 2 * bar])
        // With the cycle ending mid-note, the note ends there.
        XCTAssertEqual(project.messages(from: bar + 3000, to: 2 * bar, cutAt: bar + 3500).map(\.tick), [bar + 3360, bar + 3500])
    }

    func testAPedalledClipLetsGoOfThePedalWhereItEnds() {
        var project = Project()
        let track = Track(name: "Piano", patchID: "piano")
        project.apply(.addTrack(track))
        project.apply(.addClip(trackID: track.id, Clip(start: 0, length: bar, notes: [], controls: [ControlEvent(tick: 100, controller: 64, value: 127)])))
        let pedal = project.messages(from: 0, to: 2 * bar).filter { $0.status == 0xB0 }
        XCTAssertEqual(pedal.map(\.tick), [100, bar])
        XCTAssertEqual(pedal.map(\.d2), [127, 0])
    }

    func testARecordingBecomesAClipOfWholeBars() throws {
        let start = 2 * bar   // recording began at bar 3, after a count-in through bar 2
        let events = [
            CapturedEvent(tick: start - 1000, status: 0x90, d1: 40, d2: 90),   // noodling in the count-in: dropped
            CapturedEvent(tick: start - 800, status: 0x80, d1: 40, d2: 0),
            CapturedEvent(tick: start - 100, status: 0x90, d1: 60, d2: 100),   // a touch early on the downbeat: moved onto it
            CapturedEvent(tick: start + 400, status: 0x80, d1: 60, d2: 0),
            CapturedEvent(tick: start + 500, status: 0xB0, d1: 64, d2: 127),
            CapturedEvent(tick: start + bar + 960, status: 0x90, d1: 64, d2: 80),   // still held when recording stops
        ]
        let clip = try XCTUnwrap(Clip.recorded(events, recordStart: start, stop: start + 2 * bar + 200, ticksPerBar: bar))
        XCTAssertEqual(clip.start, start)
        XCTAssertEqual(clip.length, 2 * bar)   // the last note runs 200 ticks past the bar line: not enough to add a bar
        XCTAssertEqual(clip.notes, [
            Note(start: 0, length: 400, pitch: 60, velocity: 100),
            Note(start: bar + 960, length: bar - 960 + 200, pitch: 64, velocity: 80),
        ])
        XCTAssertEqual(clip.controls, [ControlEvent(tick: 500, controller: 64, value: 127)])
        XCTAssertNil(Clip.recorded([], recordStart: 0, stop: 5000, ticksPerBar: bar))
    }

    func testProjectsSurviveSavingAndOpening() throws {
        var project = Project()
        var track = Track(name: "Keys", patchID: "piano", colour: 3)
        track.clips = [Clip(start: 0, length: bar, notes: [Note(start: 10, length: 20, pitch: 60, velocity: 99)], controls: [ControlEvent(tick: 5, controller: 64, value: 127)])]
        project.tracks = [track]
        project.apply(.setTempo(96))
        project.apply(.setCycle(on: true, start: bar, end: 3 * bar))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ctsounds-\(UUID().uuidString).ctsounds")
        defer { try? FileManager.default.removeItem(at: url) }
        try ProjectFile.save(project, to: url)
        XCTAssertEqual(try ProjectFile.load(url), project)
    }
}

extension SoundTests {
    /// Plays a project through the real engine offline and returns where each drum hit begins, in samples.
    private func onsets(of project: Project, seconds: Double) throws -> [Int] {
        let engine = AudioEngine(library: PatchLibrary(folder: folder), offlineSampleRate: 48000)
        engine.update(project, armed: nil)
        let transport = Transport(engine: engine)
        transport.metronome = false
        transport.update(project)
        transport.playOffline()
        var audio: [Float] = []
        while audio.count < Int(seconds * 48000) {
            transport.schedule(upTo: HostClock.offline(sample: Double(audio.count + 4096), sampleRate: 48000))
            audio += try engine.renderOffline(frames: 4096).left
        }
        var found: [Int] = []
        for (i, sample) in audio.enumerated() where abs(sample) > 0.01 && i > (found.last ?? -20_000) + 12_000 { found.append(i) }   // a snare rings for a while: do not count its tail
        return found
    }

    func testPlaybackPutsEveryNoteOnItsSample() throws {
        var project = Project()   // 120 bpm: a beat is 24,000 samples at 48 kHz
        let drums = Track(name: "Drums", patchID: "drums")
        project.apply(.addTrack(drums))
        let hits = [0, 960, 1920, 3840 + 480].map { Note(start: $0, length: 100, pitch: 38, velocity: 127) }
        project.apply(.addClip(trackID: drums.id, Clip(start: 0, length: 8 * ticksPerBeat, notes: hits)))

        let found = try onsets(of: project, seconds: 3)
        XCTAssertEqual(found.count, 4)
        // Everything is late by the same few dozen samples (the limiter's delay plus the drum sample's own attack).
        XCTAssertLessThan(found[0], 80)
        XCTAssertEqual(found.map { $0 - found[0] }, [0, 24_000, 48_000, 108_000])
    }

    func testTheCycleRegionRepeatsWithoutLosingTime() throws {
        var project = Project()
        let drums = Track(name: "Drums", patchID: "drums")
        project.apply(.addTrack(drums))
        project.apply(.addClip(trackID: drums.id, Clip(start: 0, length: 8 * ticksPerBeat, notes: [Note(start: 0, length: 100, pitch: 38, velocity: 127)])))
        project.apply(.setCycle(on: true, start: 0, end: 2 * ticksPerBeat))   // a two-beat loop: one hit every 48,000 samples

        let found = try onsets(of: project, seconds: 3.5)
        XCTAssertEqual(found.map { $0 - found[0] }, [0, 48_000, 96_000, 144_000])
    }
}

/// Plugin patches through the real engine, offline. Apple's DLS synth stands in for a plugin: every Mac has it.
extension SoundTests {
    /// An engine with one track playing a new plugin patch, once the plugin has loaded.
    private func pluginTrack(_ library: PatchLibrary) throws -> (engine: AudioEngine, project: Project, patch: Patch) {
        let patch = library.addPatch(name: "Apple Synth", kind: .melodic, source: .plugin(subType: "dls ", manufacturer: "appl"))
        let engine = AudioEngine(library: library, offlineSampleRate: 48000)
        var project = Project()
        project.apply(.addTrack(Track(name: "Synth", patchID: patch.id)))
        engine.update(project, armed: nil)
        XCTAssertEqual(engine.pluginStatus, [project.tracks[0].id: "Loading…"])
        waitForPlugins(engine)
        XCTAssertNotNil(engine.plugin(for: project.tracks[0].id))
        return (engine, project, patch)
    }

    /// Plugins load in the background and report back on the main thread, which is this one.
    private func waitForPlugins(_ engine: AudioEngine) {
        let deadline = Date().addingTimeInterval(30)
        while engine.pluginStatus.values.contains("Loading…"), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testAPluginPatchPlaysOnItsStampedSampleAndLetsGoWhenFlushed() throws {
        let (engine, project, _) = try pluginTrack(PatchLibrary(folder: folder))
        let track = project.tracks[0].id
        engine.send(to: track, 0x90, 48, 127, at: HostClock.offline(sample: 24_000, sampleRate: 48000))
        var audio = try engine.renderOffline(frames: 48_000).left
        let first = try XCTUnwrap(audio.firstIndex { abs($0) > 1e-4 })
        // A few dozen samples late: the synth's own attack and the limiter's delay.
        XCTAssertTrue((24_000...24_080).contains(first), "first sound at sample \(first)")
        let held = audio.suffix(4800).map(abs).max() ?? 0
        XCTAssertGreaterThan(held, 0.01, "a held note should still be sounding")

        engine.flushAll()   // the key is never let go; stopping playback has to do it
        audio = try engine.renderOffline(frames: 96_000).left
        XCTAssertLessThan(audio.suffix(4800).map(abs).max() ?? 1, held / 20)
    }

    func testAPluginPatchComesBackWithItsSavedSound() throws {
        let library = PatchLibrary(folder: folder)
        let (engine, project, patch) = try pluginTrack(library)
        XCTAssertEqual(patch.id, "apple-synth")
        XCTAssertNil(library.pluginState(of: patch.id))

        var state = try XCTUnwrap(engine.plugin(for: project.tracks[0].id)?.fullState)
        XCTAssertNotEqual(state["name"] as? String, "Saved Sound")
        state["name"] = "Saved Sound"
        library.savePluginState(state, of: patch.id)
        library.update(patch.id, name: "Soft Pad", kind: .drums)

        // A second track on the same patch gets a plugin of its own, set up from the saved state.
        var changed = project
        changed.apply(.addTrack(Track(name: "Second", patchID: patch.id)))
        engine.update(changed, armed: nil)
        waitForPlugins(engine)
        XCTAssertEqual(engine.plugin(for: changed.tracks[1].id)?.fullState?["name"] as? String, "Saved Sound")
        XCTAssertFalse(engine.plugin(for: changed.tracks[0].id) === engine.plugin(for: changed.tracks[1].id))

        let reopened = PatchLibrary(folder: folder)
        XCTAssertEqual(reopened[patch.id], Patch(id: "apple-synth", name: "Soft Pad", kind: .drums, source: .plugin(subType: "dls ", manufacturer: "appl")))
        XCTAssertEqual(reopened.addPatch(name: "Apple Synth", kind: .melodic, source: patch.source).id, "apple-synth-2")
        reopened.remove(patch.id)
        XCTAssertNil(reopened.pluginState(of: patch.id))

        // A plugin that is not installed leaves its track silent and says so.
        let missing = library.addPatch(name: "Gone", kind: .melodic, source: .plugin(subType: "zzzz", manufacturer: "zzzz"))
        changed.apply(.addTrack(Track(name: "Third", patchID: missing.id)))
        engine.update(changed, armed: nil)
        waitForPlugins(engine)
        XCTAssertEqual(engine.pluginStatus, [changed.tracks[2].id: "Plugin not available"])
    }
}
