import Foundation

/// Musical time is counted in ticks, 960 to a quarter note.
public let ticksPerBeat = 960

/// A sound a track can play.
public struct Patch: Codable, Identifiable, Hashable {
    public enum Kind: String, Codable { case melodic, drums }
    public enum Source: Codable, Hashable {
        /// A preset in a SoundFont file kept in the patch library folder. Bank 128 holds drum kits.
        case soundFont(file: String, bank: Int, program: Int)
        /// An Audio Unit instrument plugin, named by its four-character codes ("Alav" by "Artu" is Analog Lab V).
        /// The sound it was saved with is in a file beside the patch list.
        case plugin(subType: String, manufacturer: String)
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var source: Source

    public init(id: String, name: String, kind: Kind, source: Source) {
        self.id = id; self.name = name; self.kind = kind; self.source = source
    }
}

/// One note in a clip. `start` counts from the beginning of the clip's content.
public struct Note: Codable, Equatable {
    public var start: Int
    public var length: Int
    public var pitch: Int
    public var velocity: Int

    public init(start: Int, length: Int, pitch: Int, velocity: Int) {
        self.start = start; self.length = length; self.pitch = pitch; self.velocity = velocity
    }
}

/// A pedal, wheel or pitch-bend movement in a clip.
public struct ControlEvent: Codable, Equatable {
    /// Controller number used for pitch bend, which is not a MIDI controller. Its value runs 0 to 16383, centre 8192.
    public static let pitchBend = 128

    public var tick: Int
    public var controller: Int   // 64 sustain pedal, 1 mod wheel, `pitchBend`
    public var value: Int

    public init(tick: Int, controller: Int, value: Int) {
        self.tick = tick; self.controller = controller; self.value = value
    }
}

/// A stretch of notes on a track's timeline.
public struct Clip: Codable, Identifiable, Equatable {
    public var id = UUID()
    /// Where the clip sits on the timeline, and how long it is.
    public var start: Int
    public var length: Int
    /// How far into its content the clip begins. Trimming the front raises this instead of deleting notes.
    public var offset = 0
    public var notes: [Note]
    public var controls: [ControlEvent] = []

    public init(start: Int, length: Int, notes: [Note], controls: [ControlEvent] = []) {
        self.start = start; self.length = length; self.notes = notes; self.controls = controls
    }

    public var end: Int { start + length }
}

public struct Track: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var name: String
    public var patchID: String
    /// Fader position, 0 to 1. `unityVolume` plays the patch at its own level.
    public var volume = Track.unityVolume
    /// -1 is hard left, 1 hard right.
    public var pan = 0.0
    public var mute = false
    public var solo = false
    /// Index into the app's track colours.
    public var colour = 0
    public var clips: [Clip] = []

    public static let unityVolume = 0.8

    public init(name: String, patchID: String, colour: Int = 0) {
        self.name = name; self.patchID = patchID; self.colour = colour
    }

    /// The fader as a gain factor: square-law, so the lower half of the travel is not all loudness.
    public var gain: Double { let v = volume / Track.unityVolume; return v * v }
}

public struct Project: Codable, Equatable {
    public var tempo = 120.0
    public var beatsPerBar = 4
    public var tracks: [Track] = []
    /// The cycle region: with `cycleOn`, playback loops from `cycleStart` to `cycleEnd`.
    public var cycleOn = false
    public var cycleStart = 0
    public var cycleEnd = 4 * 4 * ticksPerBeat

    public init() {}

    public var ticksPerBar: Int { beatsPerBar * ticksPerBeat }

    /// What a track actually sounds at once mute and solo are taken into account.
    public func audibleGain(of track: Track) -> Double {
        if track.mute || (tracks.contains(where: \.solo) && !track.solo) { return 0 }
        return track.gain
    }

    /// Where the last clip ends.
    public var end: Int { tracks.flatMap(\.clips).map(\.end).max() ?? 0 }
}

/// Every change to a project is one of these. The UI, tests, and later the AI tools all go through `Project.apply`.
public enum Edit {
    case addTrack(Track)
    case removeTrack(UUID)
    case renameTrack(UUID, String)
    case setPatch(UUID, patchID: String)
    case setVolume(UUID, Double)
    case setPan(UUID, Double)
    case setMute(UUID, Bool)
    case setSolo(UUID, Bool)
    case addClip(trackID: UUID, Clip)
    case removeClip(UUID)
    case setTempo(Double)
    case setCycle(on: Bool, start: Int, end: Int)
}

extension Project {
    public mutating func apply(_ edit: Edit) {
        func change(_ id: UUID, _ body: (inout Track) -> Void) {
            if let i = tracks.firstIndex(where: { $0.id == id }) { body(&tracks[i]) }
        }
        switch edit {
        case .addTrack(let track): tracks.append(track)
        case .removeTrack(let id): tracks.removeAll { $0.id == id }
        case .renameTrack(let id, let name): change(id) { $0.name = name }
        case .setPatch(let id, let patchID): change(id) { $0.patchID = patchID }
        case .setVolume(let id, let volume): change(id) { $0.volume = min(max(volume, 0), 1) }
        case .setPan(let id, let pan): change(id) { $0.pan = min(max(pan, -1), 1) }
        case .setMute(let id, let mute): change(id) { $0.mute = mute }
        case .setSolo(let id, let solo): change(id) { $0.solo = solo }
        case .addClip(let trackID, let clip): change(trackID) { $0.clips.append(clip) }
        case .removeClip(let id): for i in tracks.indices { tracks[i].clips.removeAll { $0.id == id } }
        case .setTempo(let tempo): self.tempo = min(max(tempo, 30), 300)
        case .setCycle(let on, let start, let end):
            cycleOn = on
            cycleStart = max(0, min(start, end))
            cycleEnd = max(cycleStart + ticksPerBeat, max(start, end))   // never shorter than a beat
        }
    }
}
