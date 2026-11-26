import SwiftUI
import CTSoundsKit

struct MainView: View {
    @Environment(Session.self) private var session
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
                BarGrid(numbered: true).frame(height: 24).background(Theme.header)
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
            ToolbarItem(placement: .principal) { KeyboardStatus() }
            ToolbarItem(placement: .primaryAction) {
                Button { showLibrary.toggle() } label: { Label("Library", systemImage: "sidebar.right") }
                    .help("Show or hide the patch library")
            }
        }
        .frame(minWidth: 900, minHeight: 420)
    }
}

/// The keyboard's name, a light that flashes on every key press, and the last note played.
struct KeyboardStatus: View {
    @Environment(Session.self) private var session
    @State private var lit = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pianokeys")
            Text(session.midi.sources.isEmpty ? "No keyboard connected" : session.midi.sources.joined(separator: " · "))
                .foregroundStyle(session.midi.sources.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .frame(maxWidth: 320)
            Circle()
                .fill(lit ? Color.green : Color.white.opacity(0.15))
                .frame(width: 8, height: 8)
            Text(session.lastNote)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 34, alignment: .leading)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        .help(session.engineProblem ?? session.latencyDescription)
        .onChange(of: session.notesPlayed) {
            lit = true
            withAnimation(.easeOut(duration: 0.35)) { lit = false }
        }
    }
}

/// Bar and beat lines for the arrange area, in 4/4. With `numbered`, it is the ruler.
struct BarGrid: View {
    var numbered = false

    var body: some View {
        Canvas { context, size in
            let beat = Theme.barWidth / 4
            var x: CGFloat = 0, index = 0
            while x < size.width {
                let isBar = index % 4 == 0
                if isBar || !numbered {
                    let line = Path(CGRect(x: x, y: numbered ? size.height - 7 : 0, width: 1, height: numbered ? 7 : size.height))
                    context.fill(line, with: .color(.white.opacity(isBar ? 0.14 : 0.05)))
                }
                if numbered && isBar {
                    context.draw(Text("\(index / 4 + 1)").font(.system(size: 10)).foregroundStyle(.secondary), at: CGPoint(x: x + 5, y: 9), anchor: .leading)
                }
                x += beat
                index += 1
            }
        }
    }
}
