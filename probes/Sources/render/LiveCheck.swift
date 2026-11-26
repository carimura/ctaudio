import AVFoundation
import AudioToolbox
import ProbeKit

/// Muted, realtime reproduction of what the play probe does: select patches, switch kits, restart the engine
/// for a buffer change. Prints a loudness and brightness fingerprint of each sound so changes are visible.
func liveCheck() throws {
    let engine = AVAudioEngine()
    let synth = Bank.makeInstrument()
    engine.attach(synth)
    let format = AVAudioFormat(standardFormatWithSampleRate: engine.outputNode.outputFormat(forBus: 0).sampleRate, channels: 2)
    try engine.connectNode(synth, to: engine.mainMixerNode, format: format)
    engine.mainMixerNode.outputVolume = 0

    let lock = NSLock()
    var samples: [Float] = []
    func tap() {
        synth.removeTap(onBus: 0)
        synth.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let p = buffer.floatChannelData![0]
            lock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buffer.frameLength))); lock.unlock()
        }
    }
    func hear(_ label: String, _ notes: [UInt8], channel: UInt8) {
        Thread.sleep(forTimeInterval: 0.3)
        lock.lock(); samples.removeAll(); lock.unlock()
        for n in notes { synth.startNote(n, withVelocity: 100, onChannel: channel) }
        Thread.sleep(forTimeInterval: 0.6)
        lock.lock(); let s = samples; lock.unlock()
        for n in notes { synth.stopNote(n, onChannel: channel) }
        guard s.count > 2 else { print("  \(label): no audio captured"); return }
        let rms = (s.reduce(0) { $0 + $1 * $1 } / Float(s.count)).squareRoot()
        var diff: Float = 0, level: Float = 0
        for i in 1..<s.count { diff += abs(s[i] - s[i - 1]); level += abs(s[i]) }
        print("  \(label): loudness \(String(format: "%.4f", rms)), brightness \(String(format: "%.3f", level > 0 ? diff / level : 0))")
    }

    func timed(_ work: () throws -> Void) rethrows -> String {
        let t = Date(); try work(); return String(format: "%.0f ms", Date().timeIntervalSince(t) * 1000)
    }
    print("1. fresh start")
    try engine.start(); tap()
    var ch = try Bank.select("piano", on: synth)
    hear("piano, one note C4", [60], channel: ch)
    hear("piano, chord C4 E4 G4", [60, 64, 67], channel: ch)

    print("2. switching kits")
    for kit in ["drums", "drums-power", "drums-brush"] {
        ch = try Bank.select(kit, on: synth)
        hear("\(kit), snare", [38], channel: ch)
    }
    print("3. back to piano")
    ch = try Bank.select("piano", on: synth)
    hear("piano, one note C4", [60], channel: ch)

    print("4. pause and start (resources kept)")
    engine.pause()
    try engine.start()
    hear("piano, one note C4", [60], channel: ch)

    func deviceBuffer() -> UInt32 {
        var frames: UInt32 = 0, size: UInt32 = 4
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(engine.outputNode.auAudioUnit.deviceID, &address, 0, nil, &size, &frames)
        return frames
    }
    print("5. pause, set buffer to 256, start (device buffer was \(deviceBuffer()))")
    engine.pause()
    var frames: UInt32 = 256
    let status = AudioUnitSetProperty(engine.outputNode.audioUnit!, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, 4)
    try engine.start()
    hear("piano (set status \(status), device buffer now \(deviceBuffer()))", [60], channel: ch)
    for kit in ["drums", "drums-power"] {
        ch = try Bank.select(kit, on: synth)
        hear("\(kit), snare", [38], channel: ch)
    }

    print("6. full stop, then a brand-new synth in place of the old one")
    engine.stop()
    engine.detach(synth)
    let fresh = Bank.makeInstrument()
    engine.attach(fresh)
    try engine.connectNode(fresh, to: engine.mainMixerNode, format: format)
    try engine.start()
    fresh.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
        let p = buffer.floatChannelData![0]
        lock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buffer.frameLength))); lock.unlock()
    }
    let channel = try Bank.select("piano", on: fresh)
    Thread.sleep(forTimeInterval: 0.3)
    lock.lock(); samples.removeAll(); lock.unlock()
    fresh.startNote(60, withVelocity: 100, onChannel: channel)
    Thread.sleep(forTimeInterval: 0.6)
    lock.lock(); let s = samples; lock.unlock()
    var diff: Float = 0, level: Float = 0
    for i in 1..<max(s.count, 2) where s.count > 2 { diff += abs(s[i] - s[i - 1]); level += abs(s[i]) }
    print("  new synth piano: brightness \(String(format: "%.3f", level > 0 ? diff / level : 0)) (real piano is about 0.25, the sine fallback 0.03)")
    engine.stop()
}

/// The play probe's original start-up order: stop (on a never-started engine), set the buffer, start.
func liveCheckStartup() throws {
    let engine = AVAudioEngine()
    let synth = Bank.makeInstrument()
    engine.attach(synth)
    try engine.connectNode(synth, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: engine.outputNode.outputFormat(forBus: 0).sampleRate, channels: 2))
    engine.mainMixerNode.outputVolume = 0
    engine.stop()
    var frames: UInt32 = 128
    AudioUnitSetProperty(engine.outputNode.audioUnit!, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, 4)
    try engine.start()
    let lock = NSLock()
    var samples: [Float] = []
    synth.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
        let p = buffer.floatChannelData![0]
        lock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buffer.frameLength))); lock.unlock()
    }
    for (patch, note) in [("piano", UInt8(60)), ("drums", 38), ("drums-power", 38)] {
        let channel = try Bank.select(patch, on: synth)
        Thread.sleep(forTimeInterval: 0.3)
        lock.lock(); samples.removeAll(); lock.unlock()
        // The probe sends raw status bytes rather than startNote; do the same, as a three-note chord for the piano.
        for n in patch == "piano" ? [note, note + 4, note + 7] : [note] { synth.sendMIDIEvent(0x90 | channel, data1: n, data2: 100) }
        Thread.sleep(forTimeInterval: 0.6)
        lock.lock(); let s = samples; lock.unlock()
        let rms = (s.reduce(0) { $0 + $1 * $1 } / Float(max(s.count, 1))).squareRoot()
        var diff: Float = 0, level: Float = 0
        for i in 1..<max(s.count, 2) where s.count > 2 { diff += abs(s[i] - s[i - 1]); level += abs(s[i]) }
        print("  \(patch): loudness \(String(format: "%.4f", rms)), brightness \(String(format: "%.3f", level > 0 ? diff / level : 0))")
    }
    engine.stop()
}
