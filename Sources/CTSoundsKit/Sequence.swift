import Foundation

/// A MIDI message due at a tick on the timeline, for one track.
public struct TimedMessage: Equatable {
    public var tick: Int
    public var trackID: UUID
    public var status: UInt8, d1: UInt8, d2: UInt8
}

extension Project {
    /// Everything that starts in `from ..< to`: each note-on together with its note-off (which may fall after `to`),
    /// and each pedal or wheel movement. A note ends where its clip ends, and at `cut` if it starts before `cut`
    /// (the end of the cycle region, so nothing rings on over the jump back).
    public func messages(from: Int, to: Int, cutAt cut: Int? = nil) -> [TimedMessage] {
        var out: [TimedMessage] = []
        for track in tracks {
            for clip in track.clips where clip.start < to && clip.end > from {
                let shift = clip.start - clip.offset   // content tick + shift = timeline tick
                func inClip(_ tick: Int) -> Bool { tick >= from && tick < to && tick >= clip.start && tick < clip.end }
                for note in clip.notes {
                    let on = note.start + shift
                    guard inClip(on) else { continue }
                    var off = min(on + max(note.length, 1), clip.end)
                    if let cut, on < cut { off = min(off, cut) }
                    let pitch = UInt8(clamping: note.pitch)
                    out.append(TimedMessage(tick: on, trackID: track.id, status: 0x90, d1: pitch, d2: UInt8(min(max(note.velocity, 1), 127))))
                    out.append(TimedMessage(tick: off, trackID: track.id, status: 0x80, d1: pitch, d2: 0))
                }
                for control in clip.controls {
                    let tick = control.tick + shift
                    guard inClip(tick) else { continue }
                    if control.controller == ControlEvent.pitchBend {
                        out.append(TimedMessage(tick: tick, trackID: track.id, status: 0xE0, d1: UInt8(control.value & 0x7F), d2: UInt8((control.value >> 7) & 0x7F)))
                    } else {
                        out.append(TimedMessage(tick: tick, trackID: track.id, status: 0xB0, d1: UInt8(clamping: control.controller), d2: UInt8(clamping: control.value)))
                    }
                }
                // A clip never leaves the pedal down or the pitch bent behind it.
                if !clip.controls.isEmpty, clip.end >= from, clip.end < to {
                    out.append(TimedMessage(tick: clip.end, trackID: track.id, status: 0xB0, d1: 64, d2: 0))
                    out.append(TimedMessage(tick: clip.end, trackID: track.id, status: 0xE0, d1: 0, d2: 64))
                }
            }
        }
        return out
    }
}

/// A key, pedal or wheel event caught while recording, already placed on the timeline.
public struct CapturedEvent: Equatable {
    public var tick: Int
    public var status: UInt8, d1: UInt8, d2: UInt8

    public init(tick: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        self.tick = tick; self.status = status; self.d1 = d1; self.d2 = d2
    }
}

extension Clip {
    /// Turns what was played into a clip, or nil if no note was played.
    /// - A note begun during the count-in is dropped, unless it is within a sixteenth of `recordStart`: that is someone
    ///   landing a touch early on the downbeat, and it is moved onto it.
    /// - Keys still held at `stop` end there.
    /// - The clip covers whole bars. A last note ringing less than an eighth past a bar line does not add a bar.
    public static func recorded(_ events: [CapturedEvent], recordStart: Int, stop: Int, ticksPerBar: Int) -> Clip? {
        var held: [UInt8: (start: Int, velocity: Int)] = [:]
        var notes: [Note] = []
        var controls: [ControlEvent] = []
        func close(_ pitch: UInt8, at tick: Int) {
            guard let key = held.removeValue(forKey: pitch) else { return }
            notes.append(Note(start: key.start, length: max(tick - key.start, 30), pitch: Int(pitch), velocity: key.velocity))
        }
        for event in events {
            let tick = max(event.tick, recordStart)
            switch event.status & 0xF0 {
            case 0x90 where event.d2 > 0:
                close(event.d1, at: tick)   // the same key struck again
                if event.tick >= recordStart - ticksPerBeat / 4 { held[event.d1] = (tick, Int(event.d2)) }
            case 0x80, 0x90: close(event.d1, at: tick)
            case 0xB0: controls.append(ControlEvent(tick: tick, controller: Int(event.d1), value: Int(event.d2)))
            case 0xE0: controls.append(ControlEvent(tick: tick, controller: ControlEvent.pitchBend, value: Int(event.d2) << 7 | Int(event.d1)))
            default: break
            }
        }
        for pitch in Array(held.keys) { close(pitch, at: max(stop, recordStart)) }
        guard let first = notes.map(\.start).min(), let last = notes.map({ $0.start + $0.length }).max() else { return nil }

        let start = first / ticksPerBar * ticksPerBar
        let bars = max(1, (last - ticksPerBeat / 2 - start + ticksPerBar - 1) / ticksPerBar)
        notes.sort { ($0.start, $0.pitch) < ($1.start, $1.pitch) }
        return Clip(start: start, length: bars * ticksPerBar,
                    notes: notes.map { Note(start: $0.start - start, length: $0.length, pitch: $0.pitch, velocity: $0.velocity) },
                    controls: controls.map { ControlEvent(tick: max($0.tick - start, 0), controller: $0.controller, value: $0.value) })
    }
}
