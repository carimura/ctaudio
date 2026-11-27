import CoreMIDI
import Foundation
import Observation

/// Listens to every connected MIDI keyboard and hands notes, pedal and pitch bend to `onMessage`.
@Observable
public final class MIDIInput {
    /// Names of the keyboards being listened to.
    public private(set) var sources: [String] = []

    /// For a sustain pedal the keyboard reads the wrong way round (a Yamaha FC4A on the KeyLab: down arrives as up).
    /// Its values are turned over on the way in, so everything after this point, recordings included, has it right.
    public var pedalReversed = UserDefaults.standard.bool(forKey: "pedalReversed") {
        didSet { UserDefaults.standard.set(pedalReversed, forKey: "pedalReversed") }
    }

    /// Called on the MIDI thread with the status (channel stripped), the two data bytes, and the event's host time.
    @ObservationIgnored public var onMessage: ((UInt8, UInt8, UInt8, UInt64) -> Void)?

    @ObservationIgnored private var client = MIDIClientRef()
    @ObservationIgnored private var port = MIDIPortRef()

    /// Ports that carry DAW-control or plugin-control messages rather than playing (the KeyLab has three).
    static let ignoredPorts = ["MCU/HUI", "ALV", "DINTHRU"]

    public init() {
        MIDIClientCreateWithBlock("CTSounds" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { self?.connectSources() }   // something was plugged in or unplugged
        }
        MIDIInputPortCreateWithProtocol(client, "in" as CFString, ._1_0, &port) { [weak self] list, _ in
            self?.receive(list)
        }
        connectSources()
    }

    private func connectSources() {
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let source = MIDIGetSource(i)
            var cf: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &cf)
            let name = (cf?.takeRetainedValue() as String?) ?? "MIDI source"
            if Self.ignoredPorts.contains(where: name.contains) { continue }
            MIDIPortConnectSource(port, source, nil)
            names.append(name)
        }
        sources = names
    }

    private func receive(_ list: UnsafePointer<MIDIEventList>) {
        let now = mach_absolute_time()
        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \.words)!
        for packet in list.unsafeSequence() {
            let stamp = packet.pointee.timeStamp == 0 ? now : packet.pointee.timeStamp
            let words = UnsafeRawPointer(packet).advanced(by: wordsOffset).assumingMemoryBound(to: UInt32.self)
            for i in 0..<Int(packet.pointee.wordCount) {
                let word = words[i]
                guard word >> 28 == 0x2 else { continue }   // MIDI 1.0 channel voice message
                let status = UInt8((word >> 16) & 0xF0), d1 = UInt8((word >> 8) & 0x7F)
                var d2 = UInt8(word & 0x7F)
                if status == 0xB0, d1 == 64, pedalReversed { d2 = 127 - d2 }
                // Notes, sustain pedal and mod wheel, pitch bend. The KeyLab's knobs and faders send other
                // controllers; passing those on would change a track's level with nothing on screen to show it.
                guard status == 0x80 || status == 0x90 || status == 0xE0 || (status == 0xB0 && (d1 == 64 || d1 == 1)) else { continue }
                onMessage?(status, d1, d2, stamp)
            }
        }
    }
}
