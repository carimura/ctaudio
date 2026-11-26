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
