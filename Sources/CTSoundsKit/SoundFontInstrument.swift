import AVFoundation
import CTSF

/// Host time (mach ticks) in seconds and back.
public enum HostClock {
    private static let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
    public static let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)

    public static func now() -> UInt64 { mach_absolute_time() }
    public static func ticks(_ seconds: Double) -> UInt64 { UInt64((seconds * ticksPerSecond).rounded()) }
    /// Seconds from `earlier` to `later`; negative if `later` is in fact earlier.
    public static func seconds(from earlier: UInt64, to later: UInt64) -> Double {
        later >= earlier ? Double(later - earlier) / ticksPerSecond : -Double(earlier - later) / ticksPerSecond
    }

    /// Offline rendering has no real clock, so sample positions stand in for it: sample 0 is `offlineStart`.
    public static let offlineStart: UInt64 = 1_000_000
    public static func offline(sample: Double, sampleRate: Double) -> UInt64 { offlineStart + ticks(sample / sampleRate) }
}

/// What a track plays through: an engine node fed by a port (see ctsf.h). MIDI goes into the port from any thread;
/// the node's audio thread takes it out, each message on its own sample, and turns it into sound.
protocol Instrument: AnyObject {
    var node: AVAudioSourceNode { get }
    var port: OpaquePointer { get }
}

extension Instrument {
    /// Sends a MIDI message from any thread. `hostTime` is when it should sound; 0 means as soon as possible.
    func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8, at hostTime: UInt64 = 0) {
        ctsf_port_send(port, hostTime, status, d1, d2)
    }

    /// Releases every held and pedalled note.
    func allNotesOff() { ctsf_port_release(port) }

    /// Releases everything and forgets messages still waiting for their time. Used when playback stops or jumps.
    func flush() { ctsf_port_flush(port) }

    /// The loudest output sample since the last call, for meters.
    func takePeak() -> Float { ctsf_port_take_peak(port) }

    /// The longest single buffer took this long to compute since the last call, in milliseconds.
    func takeWorstRenderMs() -> Double { ctsf_port_take_worst_render_ms(port) }
}

/// One SoundFont preset as an engine node.
public final class SoundFontInstrument: Instrument {
    public let node: AVAudioSourceNode
    let port: OpaquePointer
    private let synth: OpaquePointer

    /// -12 dB: fast, hard ten-note piano chords then peak just under full scale (measured in M0).
    static let gainDB: Float = -12

    init?(font: OpaquePointer, presetIndex: Int32, sampleRate: Double) {
        guard let synth = ctsf_synth_create(font, presetIndex, sampleRate, Self.gainDB) else { return nil }
        self.synth = synth
        port = ctsf_synth_port(synth)
        let ticksPerSample = HostClock.ticksPerSecond / sampleRate, offlineStart = HostClock.offlineStart
        node = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!) { _, timestamp, frames, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            // Live buffers carry the host time they will play at. Offline ones only count samples.
            let host = timestamp.pointee.mFlags.contains(.hostTimeValid)
                ? timestamp.pointee.mHostTime
                : offlineStart + UInt64((timestamp.pointee.mSampleTime * ticksPerSample).rounded())
            ctsf_synth_render(synth, host, Int32(frames), buffers[0].mData!.assumingMemoryBound(to: Float.self), buffers[1].mData!.assumingMemoryBound(to: Float.self))
            return noErr
        }
    }

    deinit { ctsf_synth_free(synth) }

    /// Computes audio directly, without an engine.
    public func render(hostTime: UInt64, frames: Int, left: inout [Float], right: inout [Float]) {
        ctsf_synth_render(synth, hostTime, Int32(frames), &left, &right)
    }
}
