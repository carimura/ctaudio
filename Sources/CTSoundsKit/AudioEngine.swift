import AVFoundation
import AudioToolbox
import CoreAudio

/// Plays the project: one instrument per track into the mixer. The keyboard plays the armed track.
/// Everything here runs on the main thread except `play`, which the MIDI thread calls.
public final class AudioEngine {
    private let engine = AVAudioEngine()
    private let library: PatchLibrary
    private var instruments: [UUID: (patchID: String, instrument: SoundFontInstrument)] = [:]
    private var auditioning: SoundFontInstrument?
    private var project = Project()
    private var armed: UUID?
    private var lastRestart = Date.distantPast

    // Shared with the MIDI thread; guarded by `lock`.
    private let lock = NSLock()
    private var target: SoundFontInstrument?

    public private(set) var bufferFrames: Int
    /// Key-to-speaker delay on the current output, in plain words.
    public private(set) var latencyDescription = ""
    /// Set when the engine could not start.
    public private(set) var problem: String?
    /// Called on the main thread after the engine restarts (buffer change, new output device).
    public var onRestart: (() -> Void)?

    /// Set for an engine that computes audio on request instead of playing it (tests, and later export).
    private let offlineSampleRate: Double?

    /// - Parameter offlineSampleRate: if given, nothing reaches the speakers; call `renderOffline` to get the audio.
    public init(library: PatchLibrary, bufferFrames: Int = 128, muted: Bool = false, offlineSampleRate: Double? = nil) {
        self.library = library
        self.bufferFrames = bufferFrames
        self.offlineSampleRate = offlineSampleRate
        if muted { engine.mainMixerNode.outputVolume = 0 }
        restart()
        if offlineSampleRate != nil { return }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // The engine stopped itself (the output device changed). Ignore the echo of a restart we just did ourselves.
            guard let self, Date().timeIntervalSince(self.lastRestart) > 1 else { return }
            self.restart()
        }
    }

    /// Brings the instruments in line with the project: adds, removes and swaps them, sets levels, and aims the keyboard.
    public func update(_ project: Project, armed: UUID?) {
        self.project = project
        self.armed = armed
        reconcile()
    }

    public func setBufferFrames(_ frames: Int) {
        bufferFrames = frames
        restart()
    }

    /// Plays a MIDI message on the armed track (or the preset being auditioned). Safe to call from the MIDI thread.
    public func play(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        lock.lock(); let instrument = target; lock.unlock()
        instrument?.send(status, d1, d2)
    }

    /// Points the keyboard at a preset that is not on any track yet, so it can be heard before it is added.
    public func audition(file: String, bank: Int, program: Int) {
        let previous = auditioning
        auditioning = makeInstrument(file: file, bank: bank, program: program)
        if let auditioning { attach(auditioning) }
        retarget()
        if let previous { detach(previous) }
    }

    public func stopAudition() {
        guard let previous = auditioning else { return }
        auditioning = nil
        retarget()
        detach(previous)
    }

    /// The loudest sample a track produced since the last call, before its fader.
    public func takePeak(for track: UUID) -> Float { instruments[track]?.instrument.takePeak() ?? 0 }

    /// The longest any instrument took to compute one buffer since the last call, in milliseconds.
    public func takeWorstRenderMs() -> Double { instruments.values.map { $0.instrument.takeWorstRenderMs() }.max() ?? 0 }

    public var isRunning: Bool { engine.isRunning }

    // MARK: Engine

    private var sampleRate: Double { engine.outputNode.outputFormat(forBus: 0).sampleRate }

    /// Full stop and start: at launch, for a buffer change, and when the output device changes.
    /// Instruments are rebuilt so they run at the device's sample rate; with a rate conversion in the path, timing drifts.
    /// A paused engine cannot grow its buffer (it goes silent), hence the full stop.
    private func restart() {
        setTarget(nil)
        engine.stop()
        for entry in instruments.values { engine.detach(entry.instrument.node) }
        if let auditioning { engine.detach(auditioning.node) }
        instruments = [:]
        auditioning = nil
        if let offlineSampleRate {
            let format = AVAudioFormat(standardFormatWithSampleRate: offlineSampleRate, channels: 2)!
            try? engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        } else {
            var frames = UInt32(bufferFrames)
            engine.outputNode.withAudioUnit { unit in
                if let unit { AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, 4) }
            }
        }
        _ = engine.mainMixerNode
        reconcile()
        do { try engine.start(); problem = nil } catch { problem = error.localizedDescription }
        lastRestart = Date()
        if offlineSampleRate == nil { readLatency() }
        onRestart?()
    }

    /// Offline engines only: computes the next stretch of audio. Returns the left and right channels.
    public func renderOffline(frames: Int) throws -> (left: [Float], right: [Float]) {
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        var left: [Float] = [], right: [Float] = []
        while left.count < frames {
            guard try engine.renderOffline(AVAudioFrameCount(min(4096, frames - left.count)), to: buffer) == .success else { break }
            let n = Int(buffer.frameLength)
            left.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: n))
            right.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![1], count: n))
        }
        return (left, right)
    }

    private func reconcile() {
        // Let go of instruments whose track is gone or now uses another patch.
        for (id, entry) in instruments where project.tracks.first(where: { $0.id == id })?.patchID != entry.patchID {
            instruments[id] = nil
            if target === entry.instrument { setTarget(nil) }
            detach(entry.instrument)
        }
        for track in project.tracks {
            if instruments[track.id] == nil, let instrument = makeInstrument(patchID: track.patchID) {
                attach(instrument)
                instruments[track.id] = (track.patchID, instrument)
            }
            if let node = instruments[track.id]?.instrument.node {
                node.volume = Float(project.audibleGain(of: track))
                node.pan = Float(track.pan)
            }
        }
        retarget()
    }

    private func makeInstrument(patchID: String) -> SoundFontInstrument? {
        guard let patch = library[patchID] else { return nil }
        switch patch.source {
        case .soundFont(let file, let bank, let program): return makeInstrument(file: file, bank: bank, program: program)
        }
    }

    private func makeInstrument(file: String, bank: Int, program: Int) -> SoundFontInstrument? {
        guard let font = library.font(file), let index = library.presetIndex(in: font, bank: bank, program: program) else { return nil }
        return SoundFontInstrument(font: font, presetIndex: index, sampleRate: sampleRate)
    }

    private func attach(_ instrument: SoundFontInstrument) {
        engine.attach(instrument.node)
        do {
            try engine.connectNode(instrument.node, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        } catch { problem = error.localizedDescription }
    }

    private func detach(_ instrument: SoundFontInstrument) {
        engine.detach(instrument.node)
        // Keep it alive a moment longer, in case the audio thread is still inside its last buffer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { _ = instrument }
    }

    /// Aims the keyboard at the auditioned preset if there is one, otherwise at the armed track.
    private func retarget() {
        let next = auditioning ?? armed.flatMap { instruments[$0]?.instrument }
        lock.lock(); let previous = target; lock.unlock()
        guard previous !== next else { return }
        setTarget(next)
        previous?.allNotesOff()
    }

    private func setTarget(_ instrument: SoundFontInstrument?) {
        lock.lock(); target = instrument; lock.unlock()
    }

    private func readLatency() {
        let device = engine.outputNode.withAUAudioUnit { $0.deviceID }
        func read(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ size: Int, into value: UnsafeMutableRawPointer) {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(size)
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, value)
        }
        var rate = Float64(48000), buffer = UInt32(0), deviceLatency = UInt32(0), safety = UInt32(0)
        var name: Unmanaged<CFString>?
        read(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 8, into: &rate)
        read(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, 4, into: &buffer)
        read(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, 4, into: &deviceLatency)
        read(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, 4, into: &safety)
        withUnsafeMutablePointer(to: &name) { read(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, MemoryLayout<Unmanaged<CFString>?>.size, into: $0) }
        // A key press waits for the next buffer to start (0 to 1 buffer), then the buffer travels to the speaker.
        let fixed = Double(buffer + deviceLatency + safety) / rate
        latencyDescription = String(format: "%.1f to %.1f ms from key to speaker on %@ (%.0f Hz)",
                                    fixed * 1000, (fixed + Double(buffer) / rate) * 1000, (name?.takeRetainedValue() as String?) ?? "the output", rate)
    }
}
