import AVFoundation
import AudioToolbox

/// A song as the probes exchange it. Times are in beats from the start.
public struct Song: Codable {
    public var tempo: Double
    public var tracks: [Track]
    public init(tempo: Double, tracks: [Track]) { self.tempo = tempo; self.tracks = tracks }
}

public struct Track: Codable {
    public var name: String
    public var patch: String
    /// Each note is [startBeat, lengthBeats, pitch, velocity].
    public var notes: [[Double]]
    /// Each controller event is [beat, controller, value].
    public var cc: [[Double]]?
    public init(name: String, patch: String, notes: [[Double]], cc: [[Double]]? = nil) {
        self.name = name; self.patch = patch; self.notes = notes; self.cc = cc
    }
}

public struct Patch {
    public let id: String, label: String, program: UInt8, drums: Bool
}

public enum Bank {
    public static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/CTSounds/Patches/GeneralUser-GS.sf2")

    public static let patches: [Patch] = [
        Patch(id: "piano", label: "Grand Piano", program: 0, drums: false),
        Patch(id: "strings", label: "String Ensemble", program: 48, drums: false),
        Patch(id: "guitar", label: "Nylon Guitar", program: 24, drums: false),
        Patch(id: "steel-guitar", label: "Steel Guitar", program: 25, drums: false),
        Patch(id: "bass", label: "Fingered Bass", program: 33, drums: false),
        Patch(id: "upright-bass", label: "Acoustic Bass", program: 32, drums: false),
        Patch(id: "drums", label: "Standard Kit", program: 0, drums: true),
        Patch(id: "drums-room", label: "Room Kit", program: 8, drums: true),
        Patch(id: "drums-power", label: "Power Kit", program: 16, drums: true),
        Patch(id: "drums-brush", label: "Brush Kit", program: 40, drums: true),
        Patch(id: "drums-jazz", label: "Jazz Kit", program: 32, drums: true),
        Patch(id: "drums-electronic", label: "Electronic Kit", program: 24, drums: true),
        Patch(id: "drums-808", label: "808 Kit", program: 25, drums: true),
    ]

    /// A sound-bank instrument. Apple's sampler (AVAudioUnitSampler) crashes on this bank's piano and
    /// strings, so sound banks play through Apple's AUMIDISynth instead.
    public static func makeInstrument() -> AVAudioUnitMIDIInstrument {
        let desc = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_MIDISynth,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        let synth = AVAudioUnitMIDIInstrument(audioComponentDescription: desc)
        loadBank(into: synth)
        return synth
    }

    /// Points the synth at the SoundFont. The synth forgets it whenever the engine stops, and then plays
    /// plain sine tones, so call this again after every engine start.
    public static func loadBank(into synth: AVAudioUnitMIDIInstrument) {
        var bank = url as CFURL
        AudioUnitSetProperty(synth.audioUnit, kMusicDeviceProperty_SoundBankURL, kAudioUnitScope_Global, 0, &bank, UInt32(MemoryLayout<CFURL>.size))
    }

    /// Selects a patch. Call once the engine is running. Returns the MIDI channel to play on.
    @discardableResult
    public static func select(_ id: String, on synth: AVAudioUnitMIDIInstrument) throws -> UInt8 {
        guard let p = patches.first(where: { $0.id == id }) else {
            throw NSError(domain: "probes", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown patch \(id)"])
        }
        let channel: UInt8 = p.drums ? 9 : 0
        // With preload on, a program change loads the samples; with it off, the same change selects them.
        for preload in [UInt32(1), 0] {
            var flag = preload
            AudioUnitSetProperty(synth.audioUnit, kAUMIDISynthProperty_EnablePreload, kAudioUnitScope_Global, 0, &flag, 4)
            synth.sendProgramChange(p.program, onChannel: channel)
        }
        return channel
    }
}

public enum ScheduleMode { case absolute, immediateOffset }

public struct RenderResult {
    public var frames = 0
    public var peak: Float = 0
    /// Index of the first audible sample, or -1 if the render was silent.
    public var firstSound = -1
}

private let env = ProcessInfo.processInfo.environment
public let sampleRate = Double(env["PROBE_SR"] ?? "") ?? 48000

/// Renders a song offline. Events are handed to each sampler one block ahead, stamped with the sample they belong on.
public func render(_ song: Song, to url: URL?, mode: ScheduleMode = .absolute, tail: Double = 3) throws -> RenderResult {
    let block = AVAudioFrameCount(env["PROBE_BLOCK"] ?? "") ?? 512
    let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    let engine = AVAudioEngine()
    let samplers = song.tracks.map { _ in Bank.makeInstrument() }
    for s in samplers {
        engine.attach(s)
        try engine.connectNode(s, to: engine.mainMixerNode, format: fmt)
    }
    engine.mainMixerNode.outputVolume = 0.5   // headroom: a piano chord alone peaks above full scale
    try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: block)
    try engine.start()
    let channels = try zip(song.tracks, samplers).map { try Bank.select($0.patch, on: $1) }
    if let pause = Double(env["PROBE_SLEEP"] ?? "") { Thread.sleep(forTimeInterval: pause) }

    struct Event { var time: Int64; var track: Int; var bytes: [UInt8] }
    let samplesPerBeat = sampleRate * 60 / song.tempo
    func at(_ beat: Double) -> Int64 { Int64((beat * samplesPerBeat).rounded()) }
    var events: [Event] = []
    for (i, t) in song.tracks.enumerated() {
        for n in t.notes where n.count >= 4 {
            let on = at(n[0])
            events.append(Event(time: on, track: i, bytes: [0x90 | channels[i], UInt8(n[2]), UInt8(max(1, min(127, n[3])))]))
            events.append(Event(time: max(at(n[0] + n[1]), on + 1), track: i, bytes: [0x80 | channels[i], UInt8(n[2]), 0]))
        }
        for c in t.cc ?? [] where c.count >= 3 {
            events.append(Event(time: at(c[0]), track: i, bytes: [0xB0 | channels[i], UInt8(c[1]), UInt8(c[2])]))
        }
    }
    // Note-offs (0x8n) sort ahead of note-ons (0x9n) on the same sample, so a repeated note retriggers.
    events.sort { ($0.time, $0.bytes[0] & 0xF0) < ($1.time, $1.bytes[0] & 0xF0) }

    let schedule = samplers.map { $0.auAudioUnit.scheduleMIDIEventBlock }
    let file = try url.map {
        try AVAudioFile(forWriting: $0, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
    }
    let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: block)!
    let total = (events.last?.time ?? 0) + Int64(tail * sampleRate)
    var position: Int64 = 0, next = 0
    var result = RenderResult()
    while position < total {
        while next < events.count, events[next].time < position + Int64(block) {
            let e = events[next]
            let when = mode == .absolute ? e.time : AUEventSampleTimeImmediate + (e.time - position)
            e.bytes.withUnsafeBufferPointer { schedule[e.track]?(when, 0, e.bytes.count, $0.baseAddress!) }
            next += 1
        }
        guard try engine.renderOffline(block, to: buffer) == .success else { break }
        let left = buffer.floatChannelData![0]
        for i in 0..<Int(buffer.frameLength) {
            let a = abs(left[i])
            result.peak = max(result.peak, a)
            if a > 1e-4, result.firstSound < 0 { result.firstSound = Int(position) + i }
        }
        try file?.write(from: buffer)
        position += Int64(buffer.frameLength)
    }
    result.frames = Int(position)
    engine.stop()
    return result
}
