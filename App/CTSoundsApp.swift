import SwiftUI
import UniformTypeIdentifiers
import CTSoundsKit

/// The folder a test run works in. It is removed when the app exits.
private var scratchFolder: URL?

@main
struct CTSoundsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var session: Session
    @State private var layout = TimelineLayout()
    @State private var input = InputMonitor()

    /// `CTSOUNDS_SELFTEST=1` runs the app muted through a scripted check and exits.
    static let selfTesting = ProcessInfo.processInfo.environment["CTSOUNDS_SELFTEST"] != nil
    /// `CTSOUNDS_SNAPSHOT=<file.png>` opens the app muted with a demo project, saves a picture of its window, and exits.
    static let snapshotPath = ProcessInfo.processInfo.environment["CTSOUNDS_SNAPSHOT"]

    init() {
        guard Self.selfTesting || Self.snapshotPath != nil else {
            _session = State(initialValue: Session())
            return
        }
        // Test runs are muted and work in a throwaway project and patch library (holding only a link to the starter
        // SoundFont), so they never touch real work or settings.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ctsounds-test-\(UUID().uuidString)")
        let patches = scratch.appendingPathComponent("Patches"), starter = "GeneralUser-GS.sf2"
        try? FileManager.default.createDirectory(at: patches, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: patches.appendingPathComponent(starter),
                                                    withDestinationURL: PatchLibrary.defaultFolder.appendingPathComponent(starter))
        scratchFolder = scratch
        atexit { if let scratchFolder { try? FileManager.default.removeItem(at: scratchFolder) } }
        _session = State(initialValue: Session(library: PatchLibrary(folder: patches), muted: true,
                                               projectURL: scratch.appendingPathComponent("Test.\(ProjectFile.fileExtension)")))
    }

    var body: some Scene {
        Window("CTSounds", id: "main") {
            MainView()
                .environment(session)
                .environment(layout)
                .task {
                    input.install(session: session, layout: layout)
                    AppDelegate.open = { session.open($0) }
                    if Self.selfTesting { session.runSelfTest() }
                    if let path = Self.snapshotPath { await snapshot(to: path) }
                }
        }
        .defaultSize(width: 1240, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project…") { ProjectPanels.new(session) }.keyboardShortcut("n")
                Button("Open…") { ProjectPanels.open(session) }.keyboardShortcut("o")
                Divider()
                Button("Save As…") { ProjectPanels.saveAs(session) }.keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { session.undo() }.keyboardShortcut("z").disabled(!session.canUndo)
                Button("Redo") { session.redo() }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!session.canRedo)
            }
            CommandMenu("Track") {
                Menu("New Track") {
                    ForEach(session.library.patches) { patch in
                        Button(patch.name) { session.addTrack(patchID: patch.id) }
                    }
                }
                Button("Delete Track") {
                    if let id = session.armedTrackID { session.apply(.removeTrack(id)) }
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(session.armedTrackID == nil)
            }
        }

        Settings {
            SettingsView()
                .environment(session)
        }
    }
}

/// The New, Open and Save As dialogs. Projects are `.ctsounds` packages and are saved continuously, so there is no
/// plain Save.
enum ProjectPanels {
    static let type = UTType(filenameExtension: ProjectFile.fileExtension, conformingTo: .package) ?? .package

    static func new(_ session: Session) {
        let panel = NSSavePanel()
        panel.title = "New Project"
        panel.prompt = "Create"
        panel.allowedContentTypes = [type]
        panel.directoryURL = ProjectFile.folder
        panel.nameFieldStringValue = "Untitled"
        if panel.runModal() == .OK, let url = panel.url { session.newProject(at: url) }
    }

    static func open(_ session: Session) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        panel.directoryURL = ProjectFile.folder
        if panel.runModal() == .OK, let url = panel.url { session.open(url) }
    }

    static func saveAs(_ session: Session) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.directoryURL = session.projectURL.deletingLastPathComponent()
        panel.nameFieldStringValue = session.projectName + " copy"
        if panel.runModal() == .OK, let url = panel.url { session.saveCopy(to: url) }
    }
}

/// Single-key shortcuts, and scrolling and zooming the timeline. These are caught before the window's controls see
/// them, and left alone whenever a text field is being typed in.
final class InputMonitor {
    private var installed = false

    func install(session: Session, layout: TimelineLayout) {
        guard !installed else { return }
        installed = true
        func isMain(_ window: NSWindow?) -> Bool {
            window?.identifier?.rawValue.contains("main") == true && window?.attachedSheet == nil
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isMain(event.window), !(event.window?.firstResponder is NSTextView),
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
            switch event.keyCode {
            case 49: session.togglePlay()                                                    // space
            case 36, 76: session.goToStart()                                                 // return, enter
            case 51, 117: session.deleteSelectedClip()                                       // delete, forward delete
            case 15: if session.isRecording { session.stop() } else { session.record() }     // R
            case 8:                                                                          // C
                session.apply(.setCycle(on: !session.project.cycleOn, start: session.project.cycleStart, end: session.project.cycleEnd))
            case 40: session.setMetronome(!session.metronomeOn)                              // K
            default: return event
            }
            return nil
        }
        NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            let x = event.locationInWindow.x - layout.lanesMinX
            guard isMain(event.window), x >= 0, x <= layout.lanesWidth else { return event }
            if event.type == .magnify {
                layout.zoom(by: 1 + event.magnification, around: x)
            } else if event.modifierFlags.contains(.command) {
                layout.zoom(by: 1 + event.scrollingDeltaY * 0.01, around: x)
            } else if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
                layout.scroll(by: -event.scrollingDeltaX)
            } else {
                return event   // vertical: the track list scrolls itself
            }
            return nil
        }
    }
}

extension CTSoundsApp {
    /// The app drawing its own windows into files, for checking the layout without anyone at the screen.
    @MainActor
    func snapshot(to path: String) async {
        // A small demo arrangement: four tracks with clips, a cycle region, the playhead in bar 3.
        let bar = session.project.ticksPerBar
        for id in ["strings", "bass", "drums"] { session.addTrack(patchID: id) }
        let tracks = session.project.tracks
        func run(_ pitches: [Int], step: Int, length: Int) -> [Note] {
            pitches.enumerated().map { Note(start: $0.offset * step, length: length, pitch: $0.element, velocity: 90) }
        }
        let arpeggio = [48, 52, 55, 60, 64, 67, 72, 76, 79, 76, 72, 67, 64, 60, 55, 52, 48, 51, 55, 60, 63, 67, 72, 75, 79, 75, 72, 67, 63, 60, 55, 51]
        session.apply([
            .addClip(trackID: tracks[0].id, Clip(start: 0, length: 4 * bar, notes: run(arpeggio, step: 480, length: 440))),
            .addClip(trackID: tracks[1].id, Clip(start: 2 * bar, length: 2 * bar, notes: run([60, 63], step: bar, length: bar))),
            .addClip(trackID: tracks[2].id, Clip(start: bar, length: 3 * bar, notes: run([36, 36, 43, 36, 36, 36, 43, 36, 36, 36, 43, 34], step: 960, length: 700))),
            .addClip(trackID: tracks[3].id, Clip(start: 0, length: 4 * bar, notes: (0..<32).map {
                Note(start: $0 * 480, length: 100, pitch: $0 % 4 == 0 ? 36 : $0 % 4 == 2 ? 38 : 42, velocity: 90)
            })),
            .setCycle(on: true, start: bar, end: 3 * bar),
            .setMute(tracks[2].id, true),
        ])
        session.selectedClipID = session.project.tracks[1].clips.first?.id
        session.seek(to: Double(2 * bar + ticksPerBeat))
        // `CTSOUNDS_SNAPSHOT_PLUGIN=1` adds a plugin patch as well, so its window is in the pictures.
        if ProcessInfo.processInfo.environment["CTSOUNDS_SNAPSHOT_PLUGIN"] != nil, let plugin = PatchLibrary.installedPlugins().first,
           let track = session.newPluginPatch(plugin) {
            PluginWindows.shared.show(track, session: session)
            try? await Task.sleep(for: .seconds(5))
        }
        try? await Task.sleep(for: .seconds(1.5))
        print("keyboard focus is on: \(NSApp.windows.first(where: \.isVisible)?.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        // One file per window: the main window, then any sheet as <name>-2.png.
        for (index, window) in NSApp.windows.filter(\.isVisible).enumerated() {
            guard let view = window.contentView?.superview, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: image) }
            let file = index == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(index + 1).png")
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        NSApp.terminate(nil)   // the way out a person takes, so that is checked too
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the session exists: opens a project double-clicked in the Finder.
    static var open: ((URL) -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)   // the whole app is dark: windows, sheets, menus, file dialogs
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PluginWindows.shared.closeAll(asking: CTSoundsApp.snapshotPath == nil) ? .terminateNow : .terminateCancel
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { Self.open?(url) }
    }
}

enum Theme {
    static let window = Color(red: 0.11, green: 0.11, blue: 0.12)
    static let header = Color(red: 0.17, green: 0.17, blue: 0.18)
    static let headerArmed = Color(red: 0.24, green: 0.24, blue: 0.26)
    static let lane = Color(red: 0.13, green: 0.13, blue: 0.14)
    static let laneArmed = Color(red: 0.16, green: 0.16, blue: 0.17)
    static let line = Color.white.opacity(0.08)
    static let rowHeight: CGFloat = 68
    static let headerWidth: CGFloat = 330

    static let trackColours: [Color] = [
        Color(red: 0.33, green: 0.72, blue: 0.45), Color(red: 0.30, green: 0.60, blue: 0.90), Color(red: 0.90, green: 0.62, blue: 0.26),
        Color(red: 0.72, green: 0.45, blue: 0.86), Color(red: 0.88, green: 0.42, blue: 0.44), Color(red: 0.32, green: 0.74, blue: 0.76),
        Color(red: 0.85, green: 0.78, blue: 0.34), Color(red: 0.60, green: 0.64, blue: 0.70),
    ]
    static func colour(_ index: Int) -> Color { trackColours[index % trackColours.count] }
}
