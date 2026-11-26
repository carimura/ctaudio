import AVFoundation
import CTSF

/// A SoundFont instrument as an engine node, built on TinySoundFont. It replaced Apple's AUMIDISynth for live playing:
/// that one stalls for 5 to 9 ms every few chords under fast ten-note playing (longer than a whole buffer at 64, 128
/// and 256 frames) and forgets its bank whenever the engine stops. This one took 0.14 ms at worst in the same test.
public final class SoundFontSynth {
    public let node: AVAudioSourceNode
    private let core: OpaquePointer

    public init?(sampleRate: Double) {
        // -12 dB: fast, hard ten-note piano chords then peak just under full scale. Anything louder is bent, not clipped.
        guard let core = ctsf_create(Bank.url.path, sampleRate, -12) else { return nil }
        self.core = core
        node = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!) { _, timestamp, frames, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            let host = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : 0
            ctsf_render(core, host, Int32(frames), buffers[0].mData!.assumingMemoryBound(to: Float.self), buffers[1].mData!.assumingMemoryBound(to: Float.self))
            return noErr
        }
    }

    deinit { ctsf_destroy(core) }

    /// Sends a MIDI message from any thread. `hostTime` is when it should sound; 0 means as soon as possible.
    public func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8, at hostTime: UInt64 = 0) {
        ctsf_send(core, hostTime, status, d1, d2)
    }

    /// Selects a patch. Returns the MIDI channel to play it on.
    @discardableResult
    public func select(_ id: String) throws -> UInt8 {
        guard let p = Bank.patches.first(where: { $0.id == id }) else {
            throw NSError(domain: "probes", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown patch \(id)"])
        }
        // Let go of anything still held or pedalled on the previous patch.
        for channel: UInt8 in [0, 9] { send(0xB0 | channel, 64, 0); send(0xB0 | channel, 123, 0) }
        let channel: UInt8 = p.drums ? 9 : 0
        send(0xC0 | channel, p.program, p.drums ? 1 : 0)
        return channel
    }

    /// What the SoundFont itself calls this patch.
    public func presetName(_ id: String) -> String {
        guard let p = Bank.patches.first(where: { $0.id == id }), let name = ctsf_preset_name(core, p.drums ? 1 : 0, Int32(p.program)) else { return "" }
        return String(cString: name)
    }

    /// The longest single buffer took this long to compute since the last call.
    public func worstRenderMs() -> Double { ctsf_worst_render_ms(core) }
}
