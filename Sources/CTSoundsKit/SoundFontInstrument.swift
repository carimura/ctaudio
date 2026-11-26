import AVFoundation
import CTSF

/// One SoundFont preset as an engine node. MIDI goes in from any thread; the audio thread turns it into sound.
public final class SoundFontInstrument {
    public let node: AVAudioSourceNode
    private let synth: OpaquePointer

    /// -12 dB: fast, hard ten-note piano chords then peak just under full scale (measured in M0).
    static let gainDB: Float = -12

    init?(font: OpaquePointer, presetIndex: Int32, sampleRate: Double) {
        guard let synth = ctsf_synth_create(font, presetIndex, sampleRate, Self.gainDB) else { return nil }
        self.synth = synth
        node = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!) { _, timestamp, frames, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            let host = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : 0
            ctsf_synth_render(synth, host, Int32(frames), buffers[0].mData!.assumingMemoryBound(to: Float.self), buffers[1].mData!.assumingMemoryBound(to: Float.self))
            return noErr
        }
    }

    deinit { ctsf_synth_free(synth) }

    /// Sends a MIDI message from any thread. `hostTime` is when it should sound; 0 means as soon as possible.
    public func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8, at hostTime: UInt64 = 0) {
        ctsf_synth_send(synth, hostTime, status, d1, d2)
    }

    /// Releases every held and pedalled note.
    public func allNotesOff() {
        send(0xB0, 64, 0)
        send(0xB0, 123, 0)
    }

    /// The loudest output sample since the last call, for meters.
    public func takePeak() -> Float { ctsf_synth_take_peak(synth) }

    /// The longest single buffer took this long to compute since the last call, in milliseconds.
    public func takeWorstRenderMs() -> Double { ctsf_synth_take_worst_render_ms(synth) }

    /// Computes audio directly, without an engine. For tests and, later, export.
    public func render(hostTime: UInt64, frames: Int, left: inout [Float], right: inout [Float]) {
        ctsf_synth_render(synth, hostTime, Int32(frames), &left, &right)
    }
}
