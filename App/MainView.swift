import SwiftUI
import CTSoundsKit

struct MainView: View {
    @Environment(Session.self) private var session
    @Environment(TimelineLayout.self) private var layout
    @State private var showLibrary = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("TRACKS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)
                    .frame(width: Theme.headerWidth, height: 24, alignment: .leading)
                    .background(Theme.header)
                Ruler()
                    .frame(height: 24)
                    .background(Theme.header)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        layout.lanesMinX = frame.minX
                        layout.lanesWidth = frame.width
                    }
            }
            Divider()
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(session.project.tracks.enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track, number: index + 1)
                    }
                }
            }
            .overlay {
                if session.project.tracks.isEmpty {
                    ContentUnavailableView("No tracks", systemImage: "pianokeys", description: Text("Add one with the + button, or double-click a patch in the library."))
                }
            }
        }
        .overlay(alignment: .leading) {
            Playhead().padding(.leading, Theme.headerWidth).clipped()
        }
        .background(Theme.window)
        .inspector(isPresented: $showLibrary) {
            LibraryView().inspectorColumnWidth(min: 230, ideal: 270, max: 380)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    ForEach(session.library.patches) { patch in
                        Button(patch.name) { session.addTrack(patchID: patch.id) }
                    }
                } label: {
                    Label("New Track", systemImage: "plus")
                }
                .help("Add a track")
            }
            ToolbarItem(placement: .principal) { TransportBar() }
            ToolbarItem(placement: .primaryAction) { KeyboardStatus() }
            ToolbarItem(placement: .primaryAction) {
                Button { showLibrary.toggle() } label: { Label("Library", systemImage: "sidebar.right") }
                    .help("Show or hide the patch library")
            }
        }
        .navigationTitle(session.projectName)
        .frame(minWidth: 980, minHeight: 420)
        .task {
            // Keep the playhead in view while playing.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                if session.isPlaying { layout.follow(session.transport.position) }
            }
        }
        .onChange(of: session.pluginChanges) { PluginWindows.shared.sync(session) }
        .alert("Project file", isPresented: Binding(get: { session.fileProblem != nil }, set: { if !$0 { session.fileProblem = nil } })) {
            Button("OK") {}
        } message: {
            Text(session.fileProblem ?? "")
        }
    }
}

/// Go to start, play or stop, record; the position and tempo display; cycle and metronome switches.
struct TransportBar: View {
    @Environment(Session.self) private var session

    var body: some View {
        HStack(spacing: 6) {
            TransportButton(symbol: "backward.end.fill", help: "Go to the start (Return)") { session.goToStart() }
            TransportButton(symbol: session.isPlaying ? "stop.fill" : "play.fill", help: "Play or stop (Space)") { session.togglePlay() }
            TransportButton(symbol: "record.circle", tint: session.isRecording ? .red : Color(red: 0.95, green: 0.35, blue: 0.35),
                            lit: session.isRecording, help: "Record onto the armed track, after a one-bar count-in (R)") {
                if session.isRecording { session.stop() } else { session.record() }
            }
            .disabled(session.armedTrackID == nil || (session.isPlaying && !session.isRecording))

            PositionDisplay().padding(.horizontal, 6)

            TransportButton(symbol: "repeat", tint: .yellow, lit: session.project.cycleOn, help: "Cycle: loop the region marked in the ruler (C)") {
                session.apply(.setCycle(on: !session.project.cycleOn, start: session.project.cycleStart, end: session.project.cycleEnd))
            }
            TransportButton(symbol: "metronome.fill", tint: .cyan, lit: session.metronomeOn, help: "Metronome (K). The count-in always clicks.") {
                session.setMetronome(!session.metronomeOn)
            }
        }
    }
}

struct TransportButton: View {
    let symbol: String
    var tint: Color = .white
    var lit = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(lit ? Color.black : tint.opacity(0.9))
                .frame(width: 32, height: 26)
                .background(lit ? tint : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Bar and beat under the playhead, the tempo (click to edit), and the time signature.
struct PositionDisplay: View {
    @Environment(Session.self) private var session
    @State private var tempo = 120.0
    @State private var editing = false
    @FocusState private var editingTempo: Bool

    var body: some View {
        HStack(spacing: 12) {
            TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !session.isPlaying)) { _ in
                let _ = session.playheadMoves
                Text(Self.barAndBeat(session.transport.position, beatsPerBar: session.project.beatsPerBar))
                    .font(.system(size: 17, weight: .medium, design: .monospaced))
                    .foregroundStyle(session.isRecording ? Color.red : Color.white)
            }
            .frame(width: 64, alignment: .trailing)
            Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1, height: 18)
            HStack(spacing: 4) {
                // A text field only while it is being edited, so it never holds the keyboard and swallows Space or R.
                if editing {
                    TextField("", value: $tempo, format: .number.precision(.fractionLength(0...1)))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .frame(width: 44)
                        .focused($editingTempo)
                        .onSubmit {
                            session.setTempo(tempo)
                            editing = false
                        }
                        .onExitCommand { editing = false }
                        .onChange(of: editingTempo) { if !editingTempo { editing = false } }
                } else {
                    Text(session.project.tempo.formatted(.number.precision(.fractionLength(0...1))))
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !session.isRecording else { return }
                            tempo = session.project.tempo
                            editing = true
                            editingTempo = true
                        }
                }
                Text("bpm").font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.55))
            }
            .help("Tempo. Click, type, press Return.")
            Text("\(session.project.beatsPerBar)/4").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }

    /// "3.2" for the second beat of bar 3. The count-in before bar 1 reads as bar 0.
    static func barAndBeat(_ tick: Double, beatsPerBar: Int) -> String {
        let beat = Int((tick / Double(ticksPerBeat)).rounded(.down))
        let bar = Int((Double(beat) / Double(beatsPerBar)).rounded(.down))
        return "\(bar + 1).\(beat - bar * beatsPerBar + 1)"
    }
}

/// A light that flashes on every key press, and the last note played. The keyboard's name is in the tooltip.
struct KeyboardStatus: View {
    @Environment(Session.self) private var session
    @State private var lit = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "pianokeys")
                .foregroundStyle(session.midi.sources.isEmpty ? Color.white.opacity(0.35) : Color.white.opacity(0.9))
            Circle()
                .fill(lit ? Color.green : Color.white.opacity(0.15))
                .frame(width: 8, height: 8)
            Text(session.midi.sources.isEmpty ? "none" : session.lastNote)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(session.midi.sources.isEmpty ? .secondary : .primary)
                .frame(width: 34, alignment: .leading)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        .help(session.engineProblem ?? ((session.midi.sources.isEmpty ? "No MIDI keyboard connected" : session.midi.sources.joined(separator: ", ")) + "\n" + session.latencyDescription))
        .onChange(of: session.notesPlayed) {
            lit = true
            withAnimation(.easeOut(duration: 0.35)) { lit = false }
        }
    }
}
