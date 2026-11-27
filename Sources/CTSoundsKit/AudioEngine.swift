import AVFoundation
import AudioToolbox
import CoreAudio

/// Plays the project: one instrument per track into the mixer, then a limiter, then the output.
/// The keyboard plays the armed track; the transport sends each track its notes, stamped with when they should sound.
/// Everything here runs on the main thread except `play`, `send`, `click` and `flushAll`.
public final class AudioEngine {
    private let engine = AVAudioEngine()
    private let limiter: AVAudioUnitEffect
    private let library: PatchLibrary
    private var instruments: [UUID: (patchID: String, instrument: Instrument)] = [:]
    /// Plugins load in the background. A track is listed here while its plugin loads, and stays listed if that failed.
    private var loads: [UUID: (patchID: String, failed: Bool)] = [:]
    private var auditioning: SoundFontInstrument?
    private var project = Project()
    private var armed: UUID?
    private var lastRestart = Date.distantPast

    // Shared with the MIDI and transport threads; guarded by `lock`.
    private let lock = NSLock()
    private var target: Instrument?
    private var routes: [UUID: Instrument] = [:]
    private var clickInstrument: SoundFontInstrument?

    public private(set) var bufferFrames: Int
    /// Key-to-speaker delay on the current output, in plain words.
    public private(set) var latencyDescription = ""
    /// How long after a buffer's time stamp its sound leaves the speaker, in seconds (the device's own delay).
    public private(set) var outputDelay = 0.0
    /// Set when the engine could not start.
    public private(set) var problem: String?
    /// Called on the main thread before the engine restarts (buffer change, new output device), and again after.
    public var onRestart: ((_ finished: Bool) -> Void)?
    /// Called on the main thread when a plugin starts loading, has loaded, has failed, or has gone away.
    public var onPluginsChanged: (() -> Void)?

    /// Set for an engine that computes audio on request instead of playing it (tests, and later export).
    private let offlineSampleRate: Double?

    /// - Parameter offlineSampleRate: if given, nothing reaches the speakers; call `renderOffline` to get the audio.
    public init(library: PatchLibrary, bufferFrames: Int = 128, muted: Bool = false, offlineSampleRate: Double? = nil) {
        self.library = library
        self.bufferFrames = bufferFrames
        self.offlineSampleRate = offlineSampleRate
        limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        engine.attach(limiter)
        // The shortest attack it allows: the limiter delays the sound by its attack time, and playing must stay immediate.
        limiter.withAUAudioUnit { unit in
            unit.parameterTree?.allParameters.first { $0.address == AUParameterAddress(kLimiterParam_AttackTime) }?.value = 0.0005
        }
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

    /// Stops the audio thread and lets go of every instrument. Call before the app exits: a plugin that is still
    /// loaded, or still being asked for sound, while the process is taken apart can crash it.
    public func shutDown() {
        autoreleasepool {
            lock.lock(); target = nil; routes = [:]; clickInstrument = nil; lock.unlock()
            engine.stop()
            for entry in instruments.values { engine.detach(entry.instrument.node) }
            instruments = [:]
            loads = [:]
        }
    }

    public func setBufferFrames(_ frames: Int) {
        bufferFrames = frames
        restart()
    }

    // MARK: Sending notes (any thread)

    /// Plays a MIDI message now on the armed track (or the preset being auditioned).
    public func play(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        lock.lock(); let instrument = target; lock.unlock()
        instrument?.send(status, d1, d2)
    }

    /// Sends a track a MIDI message to sound at `hostTime`.
    public func send(to track: UUID, _ status: UInt8, _ d1: UInt8, _ d2: UInt8, at hostTime: UInt64) {
        lock.lock(); let instrument = routes[track]; lock.unlock()
        instrument?.send(status, d1, d2, at: hostTime)
    }

    /// One metronome click at `hostTime`. `accent` marks the first beat of a bar.
    public func click(accent: Bool, at hostTime: UInt64) {
        lock.lock(); let instrument = clickInstrument; lock.unlock()
        instrument?.send(0x90, accent ? 76 : 77, accent ? 120 : 80, at: hostTime)   // high and low wood block
    }

    /// Releases every note on every track and forgets what was scheduled. For stop and for jumping the playhead.
    public func flushAll() {
        lock.lock(); let all = Array(routes.values) + [clickInstrument].compactMap { $0 }; lock.unlock()
        all.forEach { $0.flush() }
    }

    // MARK: Auditioning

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

    // MARK: Plugins

    /// The loaded plugin behind a track, for showing its window and reading its state. Nil for sound-bank tracks.
    public func plugin(for track: UUID) -> AUAudioUnit? { (instruments[track]?.instrument as? PluginInstrument)?.unit }

    /// In words, what each track without its plugin is waiting on.
    public var pluginStatus: [UUID: String] { loads.mapValues { $0.failed ? "Plugin not available" : "Loading…" } }

    /// Says that the plugin a track has loaded now belongs to another patch, so a change to that patch reloads nothing.
    public func retag(_ track: UUID, patchID: String) { instruments[track]?.patchID = patchID }

    // MARK: Readings

    /// The loudest sample a track produced since the last call, before its fader.
    public func takePeak(for track: UUID) -> Float { instruments[track]?.instrument.takePeak() ?? 0 }

    /// The longest any instrument took to compute one buffer since the last call, in milliseconds.
    public func takeWorstRenderMs() -> Double { instruments.values.map { $0.instrument.takeWorstRenderMs() }.max() ?? 0 }

    public var isRunning: Bool { engine.isRunning }

    /// The delay the limiter adds, in milliseconds.
    public var limiterDelayMs: Double { limiter.withAUAudioUnit { $0.latency * 1000 } }

    // MARK: Engine

    private var sampleRate: Double { engine.outputNode.outputFormat(forBus: 0).sampleRate }
    private var format: AVAudioFormat? { AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) }

    /// Full stop and start: at launch, for a buffer change, and when the output device changes.
    /// Instruments are rebuilt so they run at the device's sample rate; with a rate conversion in the path, timing drifts.
    /// A paused engine cannot grow its buffer (it goes silent), hence the full stop.
    private func restart() {
        onRestart?(false)
        lock.lock(); target = nil; routes = [:]; clickInstrument = nil; lock.unlock()
        engine.stop()
        for entry in instruments.values { engine.detach(entry.instrument.node) }
        for extra in [auditioning, click] { if let extra { engine.detach(extra.node) } }
        // Sound banks are rebuilt below. Plugins take a while to load, so they are kept and set up again instead.
        instruments = instruments.filter { $0.value.instrument is PluginInstrument }
        auditioning = nil
        click = nil
        if let offlineSampleRate {
            let format = AVAudioFormat(standardFormatWithSampleRate: offlineSampleRate, channels: 2)!
            try? engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        } else {
            var frames = UInt32(bufferFrames)
            engine.outputNode.withAudioUnit { unit in
                if let unit { AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, 4) }
            }
        }
        do {
            try engine.connectNode(engine.mainMixerNode, to: limiter, format: format)
            try engine.connectNode(limiter, to: engine.outputNode, format: format)
        } catch { problem = error.localizedDescription }
        // The metronome is the starter kit's wood block.
        click = makeInstrument(file: PatchLibrary.starterFile, bank: 128, program: 0)
        if let click { attach(click) }
        for (id, entry) in instruments {
            do {
                try (entry.instrument as? PluginInstrument)?.retune(sampleRate: sampleRate, offline: offlineSampleRate != nil)
                attach(entry.instrument)
            } catch { instruments[id] = nil }   // reconcile loads it afresh
        }
        reconcile()
        do { try engine.start(); problem = nil } catch { problem = error.localizedDescription }
        lastRestart = Date()
        if offlineSampleRate == nil { readLatency() }
        onRestart?(true)
    }

    private var click: SoundFontInstrument?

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
        func patchID(_ track: UUID) -> String? { project.tracks.first { $0.id == track }?.patchID }
        var pluginsChanged = false
        // Let go of instruments whose track is gone or now uses another patch.
        for (id, entry) in instruments where patchID(id) != entry.patchID {
            instruments[id] = nil
            detach(entry.instrument)
            pluginsChanged = pluginsChanged || entry.instrument is PluginInstrument
        }
        for (id, load) in loads where patchID(id) != load.patchID {
            loads[id] = nil
            pluginsChanged = true
        }
        for track in project.tracks {
            if instruments[track.id] == nil, let patch = library[track.patchID] {
                switch patch.source {
                case .soundFont(let file, let bank, let program):
                    if let instrument = makeInstrument(file: file, bank: bank, program: program) {
                        attach(instrument)
                        instruments[track.id] = (patch.id, instrument)
                    }
                case .plugin(let subType, let manufacturer):
                    if loads[track.id] == nil {
                        loadPlugin(subType: subType, manufacturer: manufacturer, patchID: patch.id, for: track.id)
                        pluginsChanged = true
                    }
                }
            }
            if let node = instruments[track.id]?.instrument.node {
                node.volume = Float(project.audibleGain(of: track))
                node.pan = Float(track.pan)
            }
        }
        retarget()
        if pluginsChanged { onPluginsChanged?() }
    }

    /// Starts loading a plugin for a track. When it is ready it is given its patch's saved sound and joins the engine.
    private func loadPlugin(subType: String, manufacturer: String, patchID: String, for track: UUID) {
        loads[track] = (patchID, false)
        let description = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: fourCC(subType),
                                                    componentManufacturer: fourCC(manufacturer), componentFlags: 0, componentFlagsMask: 0)
        AUAudioUnit.instantiate(with: description, options: []) { [weak self] unit, _ in
            DispatchQueue.main.async {
                // Nothing to do if the track went away or changed its patch in the meantime.
                guard let self, let load = self.loads[track], load.patchID == patchID, !load.failed else { return }
                do {
                    guard let unit else { throw CocoaError(.fileNoSuchFile) }
                    if let state = self.library.pluginState(of: patchID) { unit.fullState = state }
                    let instrument = try PluginInstrument(unit: unit, sampleRate: self.sampleRate, offline: self.offlineSampleRate != nil)
                    self.loads[track] = nil
                    self.attach(instrument)
                    self.instruments[track] = (patchID, instrument)
                    self.reconcile()
                } catch {
                    self.loads[track]?.failed = true
                }
                self.onPluginsChanged?()
            }
        }
    }

    private func makeInstrument(file: String, bank: Int, program: Int) -> SoundFontInstrument? {
        guard let font = library.font(file), let index = library.presetIndex(in: font, bank: bank, program: program) else { return nil }
        return SoundFontInstrument(font: font, presetIndex: index, sampleRate: sampleRate)
    }

    private func attach(_ instrument: Instrument) {
        engine.attach(instrument.node)
        do { try engine.connectNode(instrument.node, to: engine.mainMixerNode, format: format) } catch { problem = error.localizedDescription }
    }

    private func detach(_ instrument: Instrument) {
        engine.detach(instrument.node)
        // Keep it alive a moment longer, in case the audio thread is still inside its last buffer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { _ = instrument }
    }

    /// Publishes which instrument each thread should talk to: the keyboard's target (the auditioned preset if there is
    /// one, otherwise the armed track), every track's instrument, and the click.
    private func retarget() {
        let next: Instrument? = auditioning ?? armed.flatMap { instruments[$0]?.instrument }
        lock.lock()
        let previous = target
        target = next
        routes = instruments.mapValues(\.instrument)
        clickInstrument = click
        lock.unlock()
        if let previous, previous !== next { previous.allNotesOff() }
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
        let limiterDelay = limiterDelayMs / 1000
        let fixed = Double(buffer + deviceLatency + safety) / rate + limiterDelay
        outputDelay = Double(deviceLatency) / rate + limiterDelay
        latencyDescription = String(format: "%.1f to %.1f ms from key to speaker on %@ (%.0f Hz)",
                                    fixed * 1000, (fixed + Double(buffer) / rate) * 1000, (name?.takeRetainedValue() as String?) ?? "the output", rate)
    }
}
