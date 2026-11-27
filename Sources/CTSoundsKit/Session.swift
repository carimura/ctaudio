import AudioToolbox
import Foundation
import Observation

/// Reading and writing a project: a `.ctsounds` folder holding `project.json`.
public enum ProjectFile {
    public static let folder = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("CTSounds")
    public static let fileExtension = "ctsounds"

    public static func load(_ url: URL) throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(contentsOf: url.appendingPathComponent("project.json")))
    }

    public static func save(_ project: Project, to url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: url.appendingPathComponent("project.json"), options: .atomic)
    }
}

/// The running app: the open project, the patch library, the audio engine, the transport and the keyboard.
/// The UI reads from here and changes the project only through `apply`.
@Observable
public final class Session {
    public private(set) var project = Project()
    /// The track the keyboard plays, and the one a recording lands on.
    public private(set) var armedTrackID: UUID?
    public var selectedClipID: UUID?
    /// Where the project is saved. Every change is written there shortly after it is made.
    public private(set) var projectURL: URL

    public let library: PatchLibrary
    public let midi = MIDIInput()
    @ObservationIgnored public let engine: AudioEngine
    @ObservationIgnored public let transport: Transport

    public private(set) var isPlaying = false
    public private(set) var isRecording = false
    public private(set) var metronomeOn = true
    /// Goes up whenever the playhead is moved while stopped, so views that draw it know to look again.
    public private(set) var playheadMoves = 0
    public private(set) var canUndo = false
    public private(set) var canRedo = false

    /// Level of each track after its fader, 0 to 1, falling back smoothly. For meters.
    public private(set) var meters: [UUID: Float] = [:]
    public private(set) var lastNote = ""
    /// Goes up by one with every key press, so the UI can flash.
    public private(set) var notesPlayed = 0
    public private(set) var bufferFrames: Int
    public private(set) var latencyDescription = ""
    public private(set) var engineProblem: String?
    /// Set when the project could not be saved or opened.
    public var fileProblem: String?
    /// For tracks whose plugin is not ready: what they are waiting on, in words.
    public private(set) var pluginStatus: [UUID: String] = [:]
    /// Goes up whenever a plugin has loaded or gone away, so that plugin windows can be opened or closed.
    public private(set) var pluginChanges = 0

    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var undoStack: [Project] = []
    @ObservationIgnored private var redoStack: [Project] = []
    @ObservationIgnored private var lastEdit: (key: String, time: Date)?
    @ObservationIgnored private var pendingSave: DispatchWorkItem?
    @ObservationIgnored private var recordingTrack: UUID?
    /// False for test runs, which must not touch the user's settings or last-project memory.
    @ObservationIgnored private let remembers: Bool

    /// - Parameter projectURL: the project to open or create. If nil, the last one used, or a new "Untitled".
    public init(library: PatchLibrary = PatchLibrary(), muted: Bool = false, projectURL: URL? = nil) {
        self.library = library
        remembers = projectURL == nil
        let saved = projectURL == nil ? UserDefaults.standard.integer(forKey: "bufferFrames") : 0
        let frames = saved == 0 ? 128 : saved
        bufferFrames = frames
        let url = projectURL
            ?? UserDefaults.standard.string(forKey: "lastProject").map { URL(fileURLWithPath: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? ProjectFile.folder.appendingPathComponent("Untitled.\(ProjectFile.fileExtension)")
        self.projectURL = url
        engine = AudioEngine(library: library, bufferFrames: frames, muted: muted)
        transport = Transport(engine: engine)
        engine.onRestart = { [weak self] finished in
            if finished { self?.readEngineState() } else { self?.stop() }
        }
        engine.onPluginsChanged = { [weak self] in
            guard let self else { return }
            self.pluginStatus = self.engine.pluginStatus
            self.pluginChanges += 1
        }
        readEngineState()
        // A test run plays its own notes through `receive`; a real keyboard being played meanwhile must not join in.
        if remembers { midi.onMessage = { [weak self] status, d1, d2, stamp in self?.receive(status, d1, d2, at: stamp) } }
        load(url)
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.updateMeters() }
        NotificationCenter.default.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: .main) { [weak self] _ in
            self?.stop()
            self?.saveNow()
            self?.engine.shutDown()
        }
    }

    // MARK: Changing the project

    public func apply(_ edit: Edit) { apply([edit], mergeKey: edit.mergeKey) }

    /// Applies several edits as one step: one undo takes them all back.
    public func apply(_ edits: [Edit], mergeKey key: String? = nil) {
        let before = project
        edits.forEach { project.apply($0) }
        guard project != before else { return }
        // Dragging a fader is many small edits; they undo as one.
        if key == nil || key != lastEdit?.key || Date().timeIntervalSince(lastEdit!.time) > 1 { undoStack.append(before) }
        lastEdit = key.map { ($0, Date()) }
        redoStack = []
        changed()
    }

    public func undo() {
        guard !isRecording, let previous = undoStack.popLast() else { return }
        redoStack.append(project)
        project = previous
        lastEdit = nil
        changed()
    }

    public func redo() {
        guard !isRecording, let next = redoStack.popLast() else { return }
        undoStack.append(project)
        project = next
        lastEdit = nil
        changed()
    }

    /// Everything that has to follow a change to the project.
    private func changed() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        if let armed = armedTrackID, !project.tracks.contains(where: { $0.id == armed }) { armedTrackID = project.tracks.last?.id }
        if let clip = selectedClipID, !project.tracks.contains(where: { $0.clips.contains { $0.id == clip } }) { selectedClipID = nil }
        engine.update(project, armed: armedTrackID)
        transport.update(project)
        pendingSave?.cancel()
        let save = DispatchWorkItem { [weak self] in self?.saveNow() }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: save)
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
        let rename = track.name == library[track.patchID]?.name ? [Edit.renameTrack(trackID, patch.name)] : []
        apply(rename + [.setPatch(trackID, patchID: patchID)])
    }

    public func arm(_ trackID: UUID?) {
        guard !isRecording else { return }   // the take belongs to the track it started on
        armedTrackID = trackID
        engine.update(project, armed: trackID)
    }

    public func deleteSelectedClip() {
        if let id = selectedClipID { apply(.removeClip(id)) }
    }

    public func patchInUse(_ patchID: String) -> Bool { project.tracks.contains { $0.patchID == patchID } }

    // MARK: Plugin patches

    /// Adds a patch played by a plugin, on a new armed track. Its sound is chosen in the plugin's own window and
    /// kept with `savePluginPatch`.
    @discardableResult
    public func newPluginPatch(_ plugin: PatchLibrary.Plugin) -> UUID? {
        let patch = library.addPatch(name: plugin.name, kind: .melodic, source: .plugin(subType: plugin.subType, manufacturer: plugin.manufacturer))
        return addTrack(patchID: patch.id)
    }

    /// The loaded plugin behind a track, for showing its window. Nil while it loads, and for sound-bank tracks.
    public func plugin(for trackID: UUID) -> AUAudioUnit? { engine.plugin(for: trackID) }

    /// Keeps the sound a track's plugin is making now: in the track's own patch, or as a new patch the track then uses.
    public func savePluginPatch(_ trackID: UUID, name: String, kind: Patch.Kind, asNew: Bool) {
        guard let track = project.tracks.first(where: { $0.id == trackID }), var patch = library[track.patchID],
              let state = engine.plugin(for: trackID)?.fullState else { return }
        // A track still carrying its patch's name follows the patch's new name.
        var edits = track.name == patch.name ? [Edit.renameTrack(trackID, name)] : []
        if asNew {
            patch = library.addPatch(name: name, kind: kind, source: patch.source)
            engine.retag(trackID, patchID: patch.id)   // the same plugin carries on playing; nothing is reloaded
            edits.append(.setPatch(trackID, patchID: patch.id))
        } else {
            library.update(patch.id, name: name, kind: kind)
        }
        library.savePluginState(state, of: patch.id)
        apply(edits)
    }

    // MARK: Transport

    public func togglePlay() {
        if isPlaying { stop() } else { play() }
    }

    public func play() {
        guard !isPlaying else { return }
        transport.play()
        isPlaying = true
    }

    /// Records onto the armed track, after one bar of count-in.
    public func record() {
        guard !isPlaying, let track = armedTrackID else { return }
        recordingTrack = track
        transport.record()
        isPlaying = true
        isRecording = true
    }

    /// Stops. A finished recording becomes a clip on the track it was played on, selected.
    public func stop() {
        guard isPlaying else { return }
        let clip = transport.stop()
        isPlaying = false
        isRecording = false
        if let clip, let track = recordingTrack {
            apply(.addClip(trackID: track, clip))
            selectedClipID = clip.id
        }
        recordingTrack = nil
        playheadMoves += 1
    }

    public func seek(to tick: Double) {
        guard !isRecording else { return }
        transport.seek(to: max(tick, 0))
        playheadMoves += 1
    }

    /// Back to the start of the cycle region if it is on, otherwise to the beginning.
    public func goToStart() { seek(to: project.cycleOn ? Double(project.cycleStart) : 0) }

    public func setMetronome(_ on: Bool) {
        metronomeOn = on
        transport.metronome = on
    }

    public func setTempo(_ tempo: Double) {
        guard !isRecording else { return }   // the take's timing is measured against the tempo it started at
        apply(.setTempo(tempo))
    }

    // MARK: Files

    public var projectName: String { projectURL.deletingPathExtension().lastPathComponent }

    /// Starts an empty project at `url` (replacing anything there).
    public func newProject(at url: URL) {
        stop()
        saveNow()
        try? FileManager.default.removeItem(at: url)
        open(url)
    }

    /// Opens the project at `url`, or starts a new one there if nothing readable is found.
    public func open(_ url: URL) {
        stop()
        saveNow()
        load(url)
    }

    /// Saves a copy at `url` and carries on working in the copy.
    public func saveCopy(to url: URL) {
        stop()
        saveNow()
        setURL(url)
        saveNow()
    }

    private func load(_ url: URL) {
        setURL(url)
        undoStack = []
        redoStack = []
        lastEdit = nil
        selectedClipID = nil
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path) {
            do { project = try ProjectFile.load(url) } catch {
                // Do not save over a project that could not be read: work in a fresh one beside it instead.
                fileProblem = "\(url.lastPathComponent) could not be read (\(error.localizedDescription)). It has been left untouched."
                project = Project()
                setURL(url.deletingLastPathComponent().appendingPathComponent("\(projectName) (recovered).\(ProjectFile.fileExtension)"))
            }
            armedTrackID = project.tracks.first?.id
        } else {
            project = Project()
            armedTrackID = nil
            if let first = library.patches.first {
                let track = Track(name: first.name, patchID: first.id)
                project.tracks = [track]
                armedTrackID = track.id
            }
        }
        changed()
        canUndo = false
        transport.seek(to: 0)
        playheadMoves += 1
    }

    private func setURL(_ url: URL) {
        projectURL = url
        if remembers { UserDefaults.standard.set(url.path, forKey: "lastProject") }
    }

    public func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        do { try ProjectFile.save(project, to: projectURL) } catch { fileProblem = "Could not save \(projectURL.lastPathComponent): \(error.localizedDescription)" }
    }

    // MARK: Audio settings

    public func setBufferFrames(_ frames: Int) {
        if remembers { UserDefaults.standard.set(frames, forKey: "bufferFrames") }
        engine.setBufferFrames(frames)
    }

    private func readEngineState() {
        bufferFrames = engine.bufferFrames
        latencyDescription = engine.latencyDescription
        engineProblem = engine.problem
    }

    // MARK: Keyboard

    /// Runs on the MIDI thread. The note goes straight to the engine; only the display update visits the main thread.
    func receive(_ status: UInt8, _ d1: UInt8, _ d2: UInt8, at stamp: UInt64 = HostClock.now()) {
        engine.play(status, d1, d2)
        transport.capture(status, d1, d2, at: stamp)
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

extension Edit {
    /// Edits with the same key, made in quick succession, undo as one step.
    var mergeKey: String? {
        switch self {
        case .setVolume(let id, _): return "volume \(id)"
        case .setPan(let id, _): return "pan \(id)"
        case .renameTrack(let id, _): return "rename \(id)"
        case .setTempo: return "tempo"
        case .setCycle: return "cycle"
        default: return nil
        }
    }
}
