import SwiftUI
import CTSoundsKit

@main
struct CTSoundsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var session = Session(muted: CTSoundsApp.selfTesting || CTSoundsApp.snapshotPath != nil)

    /// `CTSOUNDS_SELFTEST=1` runs the app muted through a scripted check and exits.
    static let selfTesting = ProcessInfo.processInfo.environment["CTSOUNDS_SELFTEST"] != nil
    /// `CTSOUNDS_SNAPSHOT=<file.png>` opens the app muted with a few tracks, saves a picture of its window, and exits.
    static let snapshotPath = ProcessInfo.processInfo.environment["CTSOUNDS_SNAPSHOT"]

    var body: some Scene {
        Window("CTSounds", id: "main") {
            MainView()
                .environment(session)
                .task {
                    if Self.selfTesting { session.runSelfTest() }
                    if let path = Self.snapshotPath { await snapshot(to: path) }
                }
        }
        .defaultSize(width: 1180, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {}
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

extension CTSoundsApp {
    /// The app drawing its own window into a file, for checking the layout without anyone at the screen.
    @MainActor
    func snapshot(to path: String) async {
        for id in ["strings", "bass", "drums"] { session.addTrack(patchID: id) }
        if let bass = session.project.tracks.dropFirst(2).first { session.apply(.setMute(bass.id, true)); session.apply(.setPan(bass.id, -0.5)) }
        try? await Task.sleep(for: .seconds(1.5))
        // One file per window: the main window, then any sheet as <name>-2.png.
        for (index, window) in NSApp.windows.filter(\.isVisible).enumerated() {
            guard let view = window.contentView?.superview, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: image) }
            let file = index == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(index + 1).png")
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)   // the whole app is dark: windows, sheets, menus, file dialogs
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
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
    static let barWidth: CGFloat = 96

    static let trackColours: [Color] = [
        Color(red: 0.33, green: 0.72, blue: 0.45), Color(red: 0.30, green: 0.60, blue: 0.90), Color(red: 0.90, green: 0.62, blue: 0.26),
        Color(red: 0.72, green: 0.45, blue: 0.86), Color(red: 0.88, green: 0.42, blue: 0.44), Color(red: 0.32, green: 0.74, blue: 0.76),
        Color(red: 0.85, green: 0.78, blue: 0.34), Color(red: 0.60, green: 0.64, blue: 0.70),
    ]
    static func colour(_ index: Int) -> Color { trackColours[index % trackColours.count] }
}
