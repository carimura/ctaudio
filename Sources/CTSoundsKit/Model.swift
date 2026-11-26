import Foundation

/// A sound a track can play.
public struct Patch: Codable, Identifiable, Hashable {
    public enum Kind: String, Codable { case melodic, drums }
    public enum Source: Codable, Hashable {
        /// A preset in a SoundFont file kept in the patch library folder. Bank 128 holds drum kits.
        case soundFont(file: String, bank: Int, program: Int)
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var source: Source

    public init(id: String, name: String, kind: Kind, source: Source) {
        self.id = id; self.name = name; self.kind = kind; self.source = source
    }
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

    public static let unityVolume = 0.8

    public init(name: String, patchID: String, colour: Int = 0) {
        self.name = name; self.patchID = patchID; self.colour = colour
    }

    /// The fader as a gain factor: square-law, so the lower half of the travel is not all loudness.
    public var gain: Double { let v = volume / Track.unityVolume; return v * v }
}

public struct Project: Codable, Equatable {
    public var tempo = 120.0
    public var tracks: [Track] = []

    public init() {}

    /// What a track actually sounds at once mute and solo are taken into account.
    public func audibleGain(of track: Track) -> Double {
        if track.mute || (tracks.contains(where: \.solo) && !track.solo) { return 0 }
        return track.gain
    }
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
        }
    }
}
