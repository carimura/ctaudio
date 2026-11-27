import SwiftUI
import UniformTypeIdentifiers
import CTSoundsKit

/// The patch list, and the way in for new SoundFonts.
struct LibraryView: View {
    @Environment(Session.self) private var session
    @State private var selection: String?
    @State private var choosingFile = false
    /// `CTSOUNDS_SNAPSHOT_IMPORT=<file in the library>` opens the import sheet at launch, for layout pictures.
    @State private var importing = ProcessInfo.processInfo.environment["CTSOUNDS_SNAPSHOT_IMPORT"].map(ImportedFile.init)
    @State private var problem: String?
    @State private var plugins = PatchLibrary.installedPlugins()

    struct ImportedFile: Identifiable {
        let name: String
        var id: String { name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("PATCHES")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.55))
                .padding(.horizontal, 12)
                .frame(height: 24)
            Rectangle().fill(Theme.line).frame(height: 1)
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(session.library.patches) { patch in
                        HStack(spacing: 8) {
                            Image(systemName: patch.kind == .drums ? "circle.grid.2x2.fill" : "pianokeys")
                                .foregroundStyle(Color.white.opacity(0.55))
                                .frame(width: 18)
                            Text(patch.name).foregroundStyle(Color.white.opacity(0.92)).lineLimit(1)
                            Spacer()
                            if case .plugin = patch.source {
                                Image(systemName: "powerplug").foregroundStyle(Color.white.opacity(0.4)).help("Played by a plugin")
                            }
                        }
                        .font(.system(size: 12))
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background(selection == patch.id ? Color.accentColor.opacity(0.55) : Color.clear)
                        .contentShape(Rectangle())
                        // Double-click adds a track. Selecting is simultaneous, so a single click does not wait to see if a second follows.
                        .onTapGesture(count: 2) { session.addTrack(patchID: patch.id) }
                        .simultaneousGesture(TapGesture().onEnded { selection = patch.id })
                        .contextMenu {
                            Button("New Track with This Patch") { session.addTrack(patchID: patch.id) }
                            if let armed = session.armedTrackID {
                                Button("Use on the Armed Track") { session.setPatch(armed, patchID: patch.id) }
                            }
                            Divider()
                            Button("Remove from Library", role: .destructive) { session.library.remove(patch.id) }
                                .disabled(session.patchInUse(patch.id))
                        }
                    }
                }
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            Menu {
                Button("Import SoundFont…") { choosingFile = true }
                // A plugin patch starts on a new track with the plugin's window open, where its sound is chosen and saved.
                Section("New patch from a plugin") {
                    ForEach(plugins) { plugin in
                        Button(plugin.name) {
                            if let track = session.newPluginPatch(plugin) { PluginWindows.shared.show(track, session: session) }
                        }
                    }
                    if plugins.isEmpty { Text("No instrument plugins are installed") }
                }
            } label: {
                Text("Add Patch")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .padding(10)
        }
        .background(Theme.header)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [UTType(filenameExtension: "sf2") ?? .data]) { result in
            do {
                importing = ImportedFile(name: try session.library.importFile(try result.get()))
            } catch {
                problem = error.localizedDescription
            }
        }
        .sheet(item: $importing) { ImportSheet(file: $0.name, presets: session.library.presets(inFile: $0.name)) }
        .alert("Could not import the SoundFont", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
    }
}

/// Lists the presets inside a SoundFont. Click one to play it from the keyboard; tick the ones to add as patches.
struct ImportSheet: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let file: String
    let presets: [PatchLibrary.Preset]
    @State private var chosen: Set<Int> = []
    @State private var auditioned: Int?
    @State private var search = ""

    private var shown: [PatchLibrary.Preset] {
        search.isEmpty ? presets : presets.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(file).font(.headline)
            if presets.isEmpty {
                Text("This file could not be read as a SoundFont.").foregroundStyle(.secondary)
                Spacer()
            } else {
                Text("\(presets.count) sounds. Click one to play it from the keyboard. Tick the ones to add to the library.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("Search", text: $search).textFieldStyle(.roundedBorder)
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { preset in
                            let added = session.library.contains(preset, fromFile: file)
                            HStack {
                                Toggle("", isOn: Binding(
                                    get: { added || chosen.contains(preset.id) },
                                    set: { if $0 { chosen.insert(preset.id) } else { chosen.remove(preset.id) } }))
                                    .labelsHidden()
                                    .disabled(added)
                                Text(preset.name)
                                Spacer()
                                Text(added ? "In library" : preset.kind == .drums ? "Drum kit" : "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(auditioned == preset.id ? Color.accentColor.opacity(0.55) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture { auditioned = preset.id }
                        }
                    }
                }
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.line))
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(chosen.isEmpty ? "Add Patches" : chosen.count == 1 ? "Add 1 Patch" : "Add \(chosen.count) Patches") {
                    session.library.add(presets.filter { chosen.contains($0.id) }, fromFile: file)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460, height: 540)
        .onChange(of: auditioned) {
            if let preset = presets.first(where: { $0.id == auditioned }) {
                session.engine.audition(file: file, bank: preset.bank, program: preset.program)
            }
        }
        .onDisappear { session.engine.stopAudition() }
    }
}

struct SettingsView: View {
    @Environment(Session.self) private var session

    var body: some View {
        Form {
            Section("Audio") {
                Picker("Buffer", selection: Binding(get: { session.bufferFrames }, set: { session.setBufferFrames($0) })) {
                    ForEach([64, 128, 256, 512], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Text(session.latencyDescription + ". Smaller buffers respond faster; go larger only if the sound breaks up.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let problem = session.engineProblem {
                    Text(problem).foregroundStyle(.red)
                }
            }
            Section("Keyboard") {
                Text(session.midi.sources.isEmpty ? "No MIDI keyboard connected" : session.midi.sources.joined(separator: ", "))
                Toggle("Sustain pedal is reversed", isOn: Binding(get: { session.midi.pedalReversed }, set: { session.midi.pedalReversed = $0 }))
                Text("Turn this on if notes ring with your foot off the pedal and stop when you press it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
    }
}
