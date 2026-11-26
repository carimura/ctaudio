import Foundation
import Observation

/// The running app: the open project, the patch library, the audio engine and the keyboard.
/// The UI reads from here and changes the project only through `apply`.
@Observable
public final class Session {
    public private(set) var project = Project()
    /// The track the keyboard plays.
    public private(set) var armedTrackID: UUID?

    public let library: PatchLibrary
    public let midi = MIDIInput()
    @ObservationIgnored public let engine: AudioEngine

    /// Level of each track after its fader, 0 to 1, falling back smoothly. For meters.
    public private(set) var meters: [UUID: Float] = [:]
    public private(set) var lastNote = ""
    /// Goes up by one with every key press, so the UI can flash.
    public private(set) var notesPlayed = 0
    public private(set) var bufferFrames: Int
    public private(set) var latencyDescription = ""
    public private(set) var engineProblem: String?

    @ObservationIgnored private var meterTimer: Timer?

    public init(library: PatchLibrary = PatchLibrary(), muted: Bool = false) {
        self.library = library
        let saved = UserDefaults.standard.integer(forKey: "bufferFrames")
        let frames = saved == 0 ? 128 : saved
        bufferFrames = frames
        engine = AudioEngine(library: library, bufferFrames: frames, muted: muted)
        engine.onRestart = { [weak self] in self?.readEngineState() }
        readEngineState()
        midi.onMessage = { [weak self] status, d1, d2, _ in self?.receive(status, d1, d2) }
        if let first = library.patches.first { addTrack(patchID: first.id) }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.updateMeters() }
    }

    // MARK: Changing the project

    public func apply(_ edit: Edit) {
        project.apply(edit)
        if let armed = armedTrackID, !project.tracks.contains(where: { $0.id == armed }) { armedTrackID = project.tracks.last?.id }
        engine.update(project, armed: armedTrackID)
    }

    /// Adds a track playing the given patch and arms it.
    @discardableResult
    public func addTrack(patchID: String) -> UUID? {
        guard let patch = library[patchID] else { return nil }
        let track = Track(name: patch.name, patchID: patchID, colour: project.tracks.count)
        armedTrackID = track.id
        apply(.addTrack(track))
        return track.id
    }

    /// Changes a track's patch. A track still carrying its old patch's name takes the new patch's name.
    public func setPatch(_ trackID: UUID, patchID: String) {
        guard let track = project.tracks.first(where: { $0.id == trackID }), let patch = library[patchID] else { return }
        if track.name == library[track.patchID]?.name { project.apply(.renameTrack(trackID, patch.name)) }
        apply(.setPatch(trackID, patchID: patchID))
    }

    public func arm(_ trackID: UUID?) {
        armedTrackID = trackID
        engine.update(project, armed: trackID)
    }

    public func patchInUse(_ patchID: String) -> Bool { project.tracks.contains { $0.patchID == patchID } }

    // MARK: Audio settings

    public func setBufferFrames(_ frames: Int) {
        UserDefaults.standard.set(frames, forKey: "bufferFrames")
        engine.setBufferFrames(frames)
    }

    private func readEngineState() {
        bufferFrames = engine.bufferFrames
        latencyDescription = engine.latencyDescription
        engineProblem = engine.problem
    }

    // MARK: Keyboard

    /// Runs on the MIDI thread. The note goes straight to the engine; only the display update visits the main thread.
    func receive(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        engine.play(status, d1, d2)
        guard status == 0x90, d2 > 0 else { return }
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let label = "\(names[Int(d1) % 12])\(Int(d1) / 12 - 1)"
        DispatchQueue.main.async {
            self.lastNote = label
            self.notesPlayed += 1
        }
    }

    private func updateMeters() {
        var next: [UUID: Float] = [:]
        for track in project.tracks {
            let level = max(engine.takePeak(for: track.id) * Float(project.audibleGain(of: track)), (meters[track.id] ?? 0) * 0.8)
            if level > 0.001 { next[track.id] = min(level, 1) }
        }
        if next != meters { meters = next }
    }
}
