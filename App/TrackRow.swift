import SwiftUI
import CTSoundsKit

/// One track: its controls on the left, its (still empty) lane of the arrangement on the right.
struct TrackRow: View {
    @Environment(Session.self) private var session
    let track: Track
    let number: Int

    var body: some View {
        let armed = session.armedTrackID == track.id
        HStack(spacing: 0) {
            TrackHeader(track: track, number: number, armed: armed)
            Lane(track: track).background(armed ? Theme.laneArmed : Theme.lane)
        }
        .frame(height: Theme.rowHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { session.arm(track.id) }
        .contextMenu {
            Button("Delete Track", role: .destructive) { session.apply(.removeTrack(track.id)) }
        }
    }
}

struct TrackHeader: View {
    @Environment(Session.self) private var session
    let track: Track
    let number: Int
    let armed: Bool
    @State private var draftName: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Theme.colour(track.colour)).frame(width: 5)
            Text("\(number)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    name
                    Spacer(minLength: 4)
                    if case .plugin = session.library[track.patchID]?.source {
                        Button { PluginWindows.shared.show(track.id, session: session) } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.75))
                                .frame(width: 20, height: 18)
                                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                        .disabled(session.pluginStatus[track.id] != nil)
                        .help("Open the plugin's window to change this sound")
                    }
                    LetterButton(letter: "R", on: armed, colour: .red, help: "Arm: the keyboard plays this track") {
                        session.arm(armed ? nil : track.id)
                    }
                    LetterButton(letter: "M", on: track.mute, colour: .cyan, help: "Mute") {
                        session.apply(.setMute(track.id, !track.mute))
                    }
                    LetterButton(letter: "S", on: track.solo, colour: .yellow, help: "Solo") {
                        session.apply(.setSolo(track.id, !track.solo))
                    }
                }
                HStack(spacing: 8) {
                    patchMenu
                    Slider(value: Binding(get: { track.volume }, set: { session.apply(.setVolume(track.id, $0)) }), in: 0...1)
                        .controlSize(.mini)
                        .help("Volume")
                    Knob(value: Binding(get: { track.pan }, set: { session.apply(.setPan(track.id, $0)) }))
                        .help("Pan. Double-click to centre.")
                }
            }
            Meter(level: session.meters[track.id] ?? 0).frame(width: 5).padding(.vertical, 8)
        }
        .padding(.trailing, 10)
        .frame(width: Theme.headerWidth, height: Theme.rowHeight)
        .background(armed ? Theme.headerArmed : Theme.header)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
    }

    /// The track name. Double-click to rename.
    @ViewBuilder private var name: some View {
        if let draft = draftName {
            TextField("Name", text: Binding(get: { draft }, set: { draftName = $0 }))
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .focused($nameFocused)
                .onSubmit { commitName() }
                .onExitCommand { draftName = nil }
                .onChange(of: nameFocused) { if !nameFocused { commitName() } }
        } else {
            Text(track.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .onTapGesture(count: 2) {
                    draftName = track.name
                    nameFocused = true
                }
                // Arm on the first click without waiting to see if a second follows.
                .simultaneousGesture(TapGesture().onEnded { session.arm(track.id) })
        }
    }

    private func commitName() {
        if let draft = draftName?.trimmingCharacters(in: .whitespaces), !draft.isEmpty { session.apply(.renameTrack(track.id, draft)) }
        draftName = nil
    }

    private var patchMenu: some View {
        Menu {
            ForEach(session.library.patches) { patch in
                Button {
                    session.setPatch(track.id, patchID: patch.id)
                } label: {
                    if patch.id == track.patchID { Label(patch.name, systemImage: "checkmark") } else { Text(patch.name) }
                }
            }
        } label: {
            Text(session.pluginStatus[track.id] ?? session.library[track.patchID]?.name ?? "Missing patch")
                .font(.system(size: 11))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 128, alignment: .leading)
        .help("Patch")
    }
}

/// The small R, M and S buttons.
struct LetterButton: View {
    let letter: String
    let on: Bool
    let colour: Color
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(letter)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(on ? Color.black : Color.white.opacity(0.75))
                .frame(width: 20, height: 18)
                .background(on ? colour : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A pan knob: drag up or down to turn it, double-click to centre.
struct Knob: View {
    @Binding var value: Double   // -1 to 1
    @State private var dragStart: Double?

    var body: some View {
        ZStack {
            Circle().fill(Color.white.opacity(0.12))
            Circle().stroke(Color.white.opacity(0.25), lineWidth: 1)
            Rectangle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 1.5, height: 6)
                .offset(y: -5)
                .rotationEffect(.degrees(value * 135))
        }
        .frame(width: 20, height: 20)
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { drag in
                    let start = dragStart ?? value
                    dragStart = start
                    value = min(max(start - drag.translation.height / 60, -1), 1)
                }
                .onEnded { _ in dragStart = nil }
        )
        .onTapGesture(count: 2) { value = 0 }
    }
}

/// A vertical level meter. `level` is 0 to 1.
struct Meter: View {
    let level: Float

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.45))
                RoundedRectangle(cornerRadius: 2)
                    .fill(level > 0.9 ? Color.red : level > 0.6 ? Color.yellow : Color.green)
                    // Square root, so quiet playing still shows.
                    .frame(height: geometry.size.height * CGFloat(min(level, 1).squareRoot()))
            }
        }
    }
}
