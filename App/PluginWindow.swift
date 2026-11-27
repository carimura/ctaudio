import SwiftUI
import CoreAudioKit
import CTSoundsKit

/// The windows that show plugins' own controls, one per plugin track.
final class PluginWindows {
    static let shared = PluginWindows()
    private var open: [UUID: PluginWindow] = [:]
    /// Tracks whose window was asked for before their plugin had finished loading.
    private var wanted: Set<UUID> = []

    func show(_ trackID: UUID, session: Session) {
        if let existing = open[trackID] { return existing.window.makeKeyAndOrderFront(nil) }
        guard let unit = session.plugin(for: trackID) else { wanted.insert(trackID); return }
        wanted.remove(trackID)
        unit.requestViewController { controller in
            DispatchQueue.main.async { [self] in
                guard open[trackID] == nil, session.plugin(for: trackID) === unit else { return }
                open[trackID] = PluginWindow(trackID: trackID, unit: unit, controller: controller, session: session) { [self] in open[trackID] = nil }
            }
        }
    }

    /// Call when plugins have loaded or gone away: closes the windows of plugins that no longer play their track,
    /// and opens the ones that were waiting for a plugin to load.
    func sync(_ session: Session) {
        for (id, plugin) in open where session.plugin(for: id) !== plugin.unit { plugin.window.close() }
        for id in wanted where session.plugin(for: id) != nil { show(id, session: session) }
        wanted.formIntersection(session.pluginStatus.keys)
    }

    /// Closes every plugin window, asking first about sounds that are not saved if `asking`. False if that was
    /// cancelled. This has to happen before the app exits: a plugin whose controls are still open can crash on the way out.
    func closeAll(asking: Bool) -> Bool {
        autoreleasepool {
            for plugin in open.values {
                if asking, !plugin.windowShouldClose(plugin.window) { return false }
                plugin.window.close()
            }
            return true
        }
    }
}

/// What the bar above a plugin's controls shows and edits. It knows nothing of the window or the plugin, so that
/// nothing SwiftUI keeps hold of can keep a plugin loaded: a plugin still loaded when the app exits crashes it.
@Observable
final class PatchDraft {
    var name = ""
    var kind = Patch.Kind.melodic
    var justSaved = false
    /// Keeps the plugin's present sound: in the track's own patch, or as a new one.
    @ObservationIgnored var save: (_ asNew: Bool) -> Void = { _ in }
}

/// One plugin's window: the plugin's own controls, under a bar for naming the sound and keeping it as a patch.
final class PluginWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let unit: AUAudioUnit
    private let trackID: UUID
    private let session: Session
    private let onClose: () -> Void
    private let draft = PatchDraft()
    /// The plugin's controls and the thing that owns them, until the window closes.
    private var controller: NSViewController?
    private var controls: NSView?
    private let strip: NSView
    private var resizing: NSObjectProtocol?

    init(trackID: UUID, unit: AUAudioUnit, controller: NSViewController?, session: Session, onClose: @escaping () -> Void) {
        self.trackID = trackID
        self.unit = unit
        self.session = session
        self.onClose = onClose
        self.controller = controller
        let controls = controller?.view ?? NSHostingView(rootView: Text("This plugin has no controls of its own.").padding(40))
        if controls.frame.isEmpty { controls.setFrameSize(controls.fittingSize) }
        self.controls = controls
        strip = NSHostingView(rootView: PluginBar(draft: draft))
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        draft.save = { [weak self] in self?.save(asNew: $0) }
        readPatch()
        window.contentView?.addSubview(controls)
        window.contentView?.addSubview(strip)
        layout()
        // A plugin sizes its own controls, and can change that size later (Analog Lab has a menu for it).
        resizing = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: controls, queue: .main) { [weak self] _ in
            self?.layout()
        }
        window.title = unit.audioUnitName ?? "Plugin"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// Fits the window to the plugin's controls with our bar above them, keeping the window's top left corner in place.
    /// The bar must never lie over the plugin: the top of Analog Lab's controls is its own menu and sound browser.
    private func layout() {
        guard let controls else { return }
        let bar = strip.fittingSize.height, width = max(controls.frame.width, 640)
        let size = NSSize(width: width, height: controls.frame.height + bar)
        if window.contentView?.frame.size != size {
            let top = window.frame.maxY
            window.setContentSize(size)
            window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        }
        controls.setFrameOrigin(.zero)
        strip.frame = NSRect(x: 0, y: controls.frame.height, width: width, height: bar)
    }

    /// The patch the track is on.
    private var patch: Patch? { session.project.tracks.first { $0.id == trackID }.flatMap { session.library[$0.patchID] } }

    private func readPatch() {
        draft.name = patch?.name ?? ""
        draft.kind = patch?.kind ?? .melodic
    }

    /// Keeps the plugin's present sound, under the name and kind in the bar.
    private func save(asNew: Bool) {
        let typed = draft.name.trimmingCharacters(in: .whitespaces)
        session.savePluginPatch(trackID, name: typed.isEmpty ? patch?.name ?? "Plugin" : typed, kind: draft.kind, asNew: asNew)
        readPatch()
        draft.justSaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [draft] in draft.justSaved = false }
    }

    /// Whether the plugin's sound differs from what its patch has saved.
    private var unsaved: Bool {
        guard let patch else { return false }
        return (unit.fullState as NSDictionary?) != (session.library.pluginState(of: patch.id) as NSDictionary?)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard unsaved else { return true }
        let alert = NSAlert()
        alert.messageText = "Keep this sound?"
        alert.informativeText = "It is not saved in the patch “\(patch?.name ?? "")”. Without saving, the track plays it only until the project is next opened."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: save(asNew: false); return true
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        // Let go of the plugin's controls here and now: a plugin with its controls still open crashes when the app
        // exits. The window keeps hold of whichever view has the keyboard, usually one of the plugin's, so that goes first.
        resizing.map(NotificationCenter.default.removeObserver)
        window.makeFirstResponder(nil)
        controls?.removeFromSuperview()
        controls = nil
        controller = nil
        onClose()
    }
}

struct PluginBar: View {
    @Bindable var draft: PatchDraft

    var body: some View {
        HStack(spacing: 10) {
            Text("Patch").foregroundStyle(.secondary)
            TextField("Name", text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
            Picker("Kind", selection: $draft.kind) {
                Text("Melodic").tag(Patch.Kind.melodic)
                Text("Drums").tag(Patch.Kind.drums)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Drums: every key is a different drum")
            Spacer(minLength: 20)
            Text("Saved").foregroundStyle(.green).opacity(draft.justSaved ? 1 : 0)
            Button("Save as New Patch") { draft.save(true) }
                .help("Add this sound to the library as a new patch, and use it on this track")
            Button("Save") { draft.save(false) }
                .help("Keep this sound in this track's patch")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
