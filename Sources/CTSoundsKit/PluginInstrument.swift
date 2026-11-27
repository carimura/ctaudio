import AVFoundation
import Accelerate
import CTSF

/// "Alav" to and from the four-character codes Audio Units are identified by.
func fourCC(_ text: String) -> UInt32 { (text.data(using: .macOSRoman) ?? Data()).prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
func fourCC(_ code: UInt32) -> String {
    String(data: Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }), encoding: .macOSRoman) ?? ""
}

/// An Audio Unit instrument plugin as an engine node. It takes the same time-stamped MIDI as a SoundFont instrument:
/// each buffer hands the plugin the messages that fall inside it, each with its sample, then asks it for the sound.
final class PluginInstrument: Instrument {
    private(set) var node: AVAudioSourceNode
    let port: OpaquePointer
    let unit: AUAudioUnit
    private let due: UnsafeMutablePointer<ctsf_message>

    /// Plugins come at whatever level their maker chose, usually near full scale. This brings them down to sit with
    /// the sound banks, which play at -12 dB.
    static let gain: Float = 0.5

    /// Main thread. Throws if the plugin will not run at this sample rate in stereo.
    init(unit: AUAudioUnit, sampleRate: Double, offline: Bool) throws {
        let port = ctsf_port_create()!, due = UnsafeMutablePointer<ctsf_message>.allocate(capacity: Int(CTSF_MAX_DUE))
        do {
            node = try Self.wire(unit, port: port, due: due, sampleRate: sampleRate, offline: offline)
        } catch {
            ctsf_port_free(port)
            due.deallocate()
            throw error
        }
        self.unit = unit
        self.port = port
        self.due = due
    }

    deinit {
        unit.deallocateRenderResources()
        ctsf_port_free(port)
        due.deallocate()
    }

    /// Sets the plugin up again for a new sample rate, with a new node. Main thread, with the old node out of the engine.
    func retune(sampleRate: Double, offline: Bool) throws {
        node = try Self.wire(unit, port: port, due: due, sampleRate: sampleRate, offline: offline)
    }

    private static func wire(_ unit: AUAudioUnit, port: OpaquePointer, due: UnsafeMutablePointer<ctsf_message>,
                             sampleRate: Double, offline: Bool) throws -> AVAudioSourceNode {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
        try unit.outputBusses[0].setFormat(format)
        unit.maximumFramesToRender = 4096
        unit.isRenderingOffline = offline
        try unit.allocateRenderResources()
        guard let schedule = unit.scheduleMIDIEventBlock else { throw CocoaError(.featureUnsupported) }
        let render = unit.renderBlock
        let ticksPerSample = HostClock.ticksPerSecond / sampleRate, offlineStart = HostClock.offlineStart
        let bytes = MemoryLayout<ctsf_message>.offset(of: \.status)!
        var gain = Self.gain
        return AVAudioSourceNode(format: format) { silent, timestamp, frames, output in
            let began = mach_absolute_time()
            // Live buffers carry the host time they will play at. Offline ones only count samples.
            let host = timestamp.pointee.mFlags.contains(.hostTimeValid)
                ? timestamp.pointee.mHostTime
                : offlineStart + UInt64((timestamp.pointee.mSampleTime * ticksPerSample).rounded())
            for i in 0..<Int(ctsf_port_take(port, host, Int32(frames), sampleRate, due)) {
                schedule(AUEventSampleTimeImmediate + AUEventSampleTime(due[i].offset), 0, 3,
                         UnsafeRawPointer(due + i).advanced(by: bytes).assumingMemoryBound(to: UInt8.self))
            }
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            var flags = AudioUnitRenderActionFlags()
            guard render(&flags, timestamp, frames, 0, output, nil) == noErr else {
                for i in 0..<buffers.count { memset(buffers[i].mData, 0, Int(buffers[i].mDataByteSize)) }
                silent.pointee = true
                return noErr
            }
            var peak: Float = 0
            for i in 0..<buffers.count {
                let samples = buffers[i].mData!.assumingMemoryBound(to: Float.self)
                var loudest: Float = 0
                vDSP_vsmul(samples, 1, &gain, samples, 1, vDSP_Length(frames))
                vDSP_maxmgv(samples, 1, &loudest, vDSP_Length(frames))
                peak = max(peak, loudest)
            }
            ctsf_port_report(port, peak, mach_absolute_time() - began)
            return noErr
        }
    }
}
