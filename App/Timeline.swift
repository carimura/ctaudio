import SwiftUI
import CTSoundsKit

/// A snapshot of the zoom and scroll, for drawing code. Views read it in `body`, so they redraw when either changes.
struct Viewport {
    var pixelsPerBeat: CGFloat
    var scrollX: CGFloat

    var pixelsPerTick: CGFloat { pixelsPerBeat / CGFloat(ticksPerBeat) }
    func x(_ tick: Double) -> CGFloat { CGFloat(tick) * pixelsPerTick - scrollX }
    func tick(atX x: CGFloat) -> Double { Double((x + scrollX) / pixelsPerTick) }
}

/// How the timeline is zoomed and scrolled. Shared by the ruler, the lanes and the playhead so they always line up.
@Observable
final class TimelineLayout {
    var pixelsPerBeat: CGFloat = 24
    /// How many pixels are scrolled off the left edge.
    var scrollX: CGFloat = 0
    var viewport: Viewport { Viewport(pixelsPerBeat: pixelsPerBeat, scrollX: scrollX) }
    /// Where the lanes sit in the window, for telling whether the pointer is over them.
    var lanesMinX: CGFloat = 0
    var lanesWidth: CGFloat = 800

    var pixelsPerTick: CGFloat { pixelsPerBeat / CGFloat(ticksPerBeat) }

    /// A tick's x position inside a lane.
    func x(_ tick: Double) -> CGFloat { CGFloat(tick) * pixelsPerTick - scrollX }
    func tick(atX x: CGFloat) -> Double { Double((x + scrollX) / pixelsPerTick) }

    func scroll(by dx: CGFloat) { scrollX = max(0, scrollX + dx) }

    /// Zooms, keeping whatever is under `x` where it is.
    func zoom(by factor: CGFloat, around x: CGFloat) {
        let anchor = tick(atX: x)
        pixelsPerBeat = min(max(pixelsPerBeat * factor, 3), 240)
        scrollX = max(0, CGFloat(anchor) * pixelsPerTick - x)
    }

    /// Turns the page when the playhead runs off the right edge (or is somewhere off to the left).
    func follow(_ tick: Double) {
        let position = x(tick)
        if position > lanesWidth - 24 || position < 0 { scrollX = max(0, CGFloat(tick) * pixelsPerTick - lanesWidth * 0.1) }
    }
}

/// Draws bar and beat lines across a lane, or (with `numbered`) the ruler's ticks and bar numbers.
private func drawGrid(_ context: GraphicsContext, size: CGSize, layout: Viewport, beatsPerBar: Int, numbered: Bool) {
    let beat = layout.pixelsPerBeat, bar = beat * CGFloat(beatsPerBar)
    // When zoomed out, draw only every second, fourth, eighth... bar so lines and numbers stay apart.
    var every = 1
    while bar * CGFloat(every) < (numbered ? 44 : 10) { every *= 2 }
    var index = Int(layout.scrollX / beat)
    while true {
        let x = CGFloat(index) * beat - layout.scrollX
        if x > size.width { break }
        let isBar = index % beatsPerBar == 0, barNumber = index / beatsPerBar
        if isBar ? barNumber % every == 0 : (beat >= 9 && !numbered) {
            let height: CGFloat = numbered ? 7 : size.height
            context.fill(Path(CGRect(x: x, y: size.height - height, width: 1, height: height)), with: .color(.white.opacity(isBar ? 0.14 : 0.05)))
            if numbered {
                context.draw(Text("\(barNumber + 1)").font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.6)), at: CGPoint(x: x + 5, y: 9), anchor: .leading)
            }
        }
        index += 1
    }
}

/// The strip above the lanes: bar numbers and the cycle region. Click to move the playhead; drag to set the cycle.
struct Ruler: View {
    @Environment(Session.self) private var session
    @Environment(TimelineLayout.self) private var layout
    @State private var dragging = false

    var body: some View {
        let project = session.project
        let view = layout.viewport
        Canvas { context, size in
            if project.cycleOn || dragging {
                let x0 = view.x(Double(project.cycleStart)), x1 = view.x(Double(project.cycleEnd))
                context.fill(Path(roundedRect: CGRect(x: x0, y: 2, width: max(x1 - x0, 2), height: size.height - 4), cornerRadius: 3),
                             with: .color(Color.yellow.opacity(0.35)))
            }
            drawGrid(context, size: size, layout: view, beatsPerBar: project.beatsPerBar, numbered: true)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard dragging || abs(drag.translation.width) > 4 else { return }
                    dragging = true
                    // The cycle region covers whole bars, from the bar the drag started in to the bar it is in now.
                    let bar = Double(project.ticksPerBar)
                    let a = layout.tick(atX: drag.startLocation.x), b = layout.tick(atX: drag.location.x)
                    let start = Int((max(min(a, b), 0) / bar).rounded(.down) * bar), end = Int((max(a, b, 0) / bar).rounded(.up) * bar)
                    session.apply(.setCycle(on: true, start: start, end: max(end, start + Int(bar))))
                }
                .onEnded { drag in
                    if !dragging {
                        // A plain click moves the playhead to the nearest beat.
                        let beat = Double(ticksPerBeat)
                        session.seek(to: (layout.tick(atX: drag.location.x) / beat).rounded() * beat)
                    }
                    dragging = false
                }
        )
        .help("Click to move the playhead. Drag to set the cycle region.")
    }
}

/// One track's stretch of the arrangement: the grid, its clips, and a red band while it is being recorded.
struct Lane: View {
    @Environment(Session.self) private var session
    @Environment(TimelineLayout.self) private var layout
    let track: Track

    var body: some View {
        let selected = session.selectedClipID
        let colour = Theme.colour(track.colour)
        let beatsPerBar = session.project.beatsPerBar
        let view = layout.viewport
        Canvas { context, size in
            drawGrid(context, size: size, layout: view, beatsPerBar: beatsPerBar, numbered: false)
            let perTick = view.pixelsPerTick
            for clip in track.clips {
                let x0 = view.x(Double(clip.start)), width = CGFloat(clip.length) * perTick
                guard x0 + width > 0, x0 < size.width else { continue }
                let rect = CGRect(x: x0, y: 3, width: max(width - 1, 2), height: size.height - 7)
                let shape = Path(roundedRect: rect, cornerRadius: 4)
                context.fill(shape, with: .color(colour.opacity(clip.id == selected ? 0.95 : 0.6)))
                if clip.id == selected { context.stroke(shape, with: .color(.white), lineWidth: 1.5) }
                // A miniature of the notes, the lowest at the bottom.
                let notes = clip.notes.filter { $0.start >= clip.offset && $0.start < clip.offset + clip.length }
                guard let low = notes.map(\.pitch).min(), let high = notes.map(\.pitch).max() else { continue }
                let span = CGFloat(max(high - low, 12))
                for note in notes {
                    let x = x0 + CGFloat(note.start - clip.offset) * perTick
                    let y = rect.maxY - 5 - CGFloat(note.pitch - low) / span * (rect.height - 10)
                    let length = min(max(CGFloat(note.length) * perTick, 2), rect.maxX - x)
                    context.fill(Path(CGRect(x: x, y: y - 1, width: length, height: 2)), with: .color(.black.opacity(0.7)))
                }
            }
        }
        .overlay(alignment: .leading) {
            if session.isRecording, session.armedTrackID == track.id {
                TimelineView(.animation) { _ in
                    let start = layout.x(Double(session.transport.recordingStart)), now = layout.x(session.transport.position)
                    Rectangle()
                        .fill(Color.red.opacity(0.35))
                        .frame(width: max(now - start, 0))
                        .padding(.vertical, 3)
                        .offset(x: start)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { location in
            // Clicking a clip selects it; clicking empty lane clears the selection. Either way the track is armed.
            let tick = Int(layout.tick(atX: location.x))
            session.selectedClipID = track.clips.last { $0.start <= tick && tick < $0.end }?.id
            session.arm(track.id)
        }
    }
}

/// The playhead: a line across the ruler and every lane.
struct Playhead: View {
    @Environment(Session.self) private var session
    @Environment(TimelineLayout.self) private var layout

    var body: some View {
        // Redrawn every frame while playing; when stopped, only when the playhead is moved or the view is scrolled.
        TimelineView(.animation(paused: !session.isPlaying)) { _ in
            let _ = session.playheadMoves
            let x = layout.x(session.transport.position)
            Rectangle()
                .fill(session.isRecording ? Color.red : Color.white)
                .frame(width: 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .offset(x: x)
                .opacity(x >= 0 ? 1 : 0)
        }
        .allowsHitTesting(false)
    }
}
