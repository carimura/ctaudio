import AVFoundation
import AudioToolbox
import CoreAudio
import ProbeKit

private func correlation(_ a: [Float], _ b: [Float]) -> Float {
    // Best match over small time shifts, since live captures do not start on the same sample.
    var best: Float = 0
    let n = min(a.count, b.count, 16000) - 4096
    guard n > 1000 else { return 0 }
    var ea: Float = 0
    for i in 0..<n { ea += a[i] * a[i] }
    for lag in stride(from: 0, to: 4096, by: 2) {
        var ab: Float = 0, eb: Float = 0
        for i in 0..<n { ab += a[i] * b[i + lag]; eb += b[i + lag] * b[i + lag] }
        if ea > 0, eb > 0 { best = max(best, ab / (ea * eb).squareRoot()) }
    }
    return best
}

/// Live, muted: switch kits the way the window does and compare what each kit's snare and kick actually sound like.
func kitCheck() throws {
    let engine = AVAudioEngine()
    let synth = Bank.makeInstrument()
    engine.attach(synth)
    let format = AVAudioFormat(standardFormatWithSampleRate: engine.outputNode.outputFormat(forBus: 0).sampleRate, channels: 2)
    try engine.connectNode(synth, to: engine.mainMixerNode, format: format)
    engine.mainMixerNode.outputVolume = 0
    try engine.start()
    let lock = NSLock()
    var samples: [Float] = []
    synth.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
        lock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))); lock.unlock()
    }
    func capture(_ note: UInt8, _ channel: UInt8) -> [Float] {
        Thread.sleep(forTimeInterval: 0.5)
        lock.lock(); samples.removeAll(); lock.unlock()
        synth.sendMIDIEvent(0x90 | channel, data1: note, data2: 100)
        Thread.sleep(forTimeInterval: 0.7)
        synth.sendMIDIEvent(0x80 | channel, data1: note, data2: 0)
        lock.lock(); let s = samples; lock.unlock()
        // Trim to the onset so captures line up roughly.
        let start = s.firstIndex { abs($0) > 0.002 } ?? 0
        return Array(s[start...])
    }
    _ = try Bank.select("piano", on: synth)
    var reference: [String: [Float]] = [:]
    for kit in Bank.patches.filter(\.drums).map(\.id) + ["drums"] {
        let ch = try Bank.select(kit, on: synth)
        var line = kit.padding(toLength: 18, withPad: " ", startingAt: 0)
        for (name, note) in [("kick", UInt8(36)), ("snare", 38), ("hat", 42)] {
            let s = capture(note, ch)
            let rms = (s.reduce(0) { $0 + $1 * $1 } / Float(max(s.count, 1))).squareRoot()
            if let ref = reference[name] { line += String(format: "  %@ loudness %.3f match-to-Standard %.2f", name, rms, correlation(ref, s)) }
            else { reference[name] = s; line += String(format: "  %@ loudness %.3f (reference)", name, rms) }
        }
        print(line)
    }
    engine.stop()
}

final class RenderLog {
    var timebase = mach_timebase_info_data_t()
    var started: UInt64 = 0
    var count = 0
    let capacity = 200_000
    let starts: UnsafeMutablePointer<UInt64>, durations: UnsafeMutablePointer<UInt64>
    init() {
        mach_timebase_info(&timebase)
        starts = .allocate(capacity: capacity); durations = .allocate(capacity: capacity)
    }
    func ms(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }
}

private let renderNotify: AURenderCallback = { refCon, flags, _, _, _, _ in
    let log = Unmanaged<RenderLog>.fromOpaque(refCon).takeUnretainedValue()
    if flags.pointee.contains(.unitRenderAction_PreRender) { log.started = mach_absolute_time() }
    else if flags.pointee.contains(.unitRenderAction_PostRender), log.count < log.capacity {
        log.starts[log.count] = log.started
        log.durations[log.count] = mach_absolute_time() - log.started
        log.count += 1
    }
    return noErr
}

/// Live, muted: pile up fast 10-note piano chords at each buffer size and measure how long the synth takes to
/// compute each buffer, how often the audio device reports an overload, and how loud the result gets.
func stress() throws {
    let env = ProcessInfo.processInfo.environment
    let velocity = UInt8(env["PROBE_VEL"] ?? "") ?? 100
    let pedal = env["PROBE_PEDAL"] != "0"
    let rounds = Int(env["PROBE_ROUNDS"] ?? "") ?? 1
    let notesPerStrike = Int(env["PROBE_NOTES"] ?? "") ?? 10
    for frames in (env["PROBE_FRAMES"].map { [Int($0)!] } ?? [64, 128, 256, 512]) {
        let engine = AVAudioEngine()
        let synth = Bank.makeInstrument()
        engine.attach(synth)
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        try engine.connectNode(synth, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        engine.mainMixerNode.outputVolume = 0
        var f = UInt32(frames)
        AudioUnitSetProperty(engine.outputNode.audioUnit!, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &f, 4)
        let log = RenderLog()
        AudioUnitAddRenderNotify(synth.audioUnit, renderNotify, Unmanaged.passUnretained(log).toOpaque())
        var overloads = 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let device = engine.outputNode.auAudioUnit.deviceID
        let queue = DispatchQueue(label: "overload")
        let listener: AudioObjectPropertyListenerBlock = { _, _ in overloads += 1 }
        AudioObjectAddPropertyListenerBlock(device, &address, queue, listener)
        try engine.start()
        let lock = NSLock()
        var peak: Float = 0
        synth.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let p = buffer.floatChannelData![0]
            var m: Float = 0
            for i in 0..<Int(buffer.frameLength) { m = max(m, abs(p[i])) }
            lock.lock(); peak = max(peak, m); lock.unlock()
        }
        let ch = try Bank.select("piano", on: synth)
        Thread.sleep(forTimeInterval: 1.0)
        let budget = Double(frames) / rate * 1000
        for round in 1...rounds {
            let first = log.count
            queue.sync { overloads = 0 }
            lock.lock(); peak = 0; lock.unlock()
            let t0 = mach_absolute_time()
            // 24 strikes of 10 notes, 90 ms apart, moving around the keyboard.
            if pedal { synth.sendMIDIEvent(0xB0 | ch, data1: 64, data2: 127) }
            for strike in 0..<24 {
                let base = UInt8(36 + (strike * 5) % 36)
                for i in 0..<notesPerStrike { synth.sendMIDIEvent(0x90 | ch, data1: base + UInt8(i * 3), data2: velocity) }
                Thread.sleep(forTimeInterval: 0.06)
                for i in 0..<notesPerStrike { synth.sendMIDIEvent(0x80 | ch, data1: base + UInt8(i * 3), data2: 0) }
                Thread.sleep(forTimeInterval: 0.03)
            }
            Thread.sleep(forTimeInterval: 1.0)
            synth.sendMIDIEvent(0xB0 | ch, data1: 64, data2: 0)
            Thread.sleep(forTimeInterval: 1.5)
            let last = log.count
            var total = 0.0, worst = 0.0, over = 0, late: [String] = []
            for i in first..<last {
                let d = log.ms(log.durations[i])
                total += d; worst = max(worst, d)
                if d > budget { over += 1; if late.count < 6 { late.append(String(format: "%.1f ms at %.2f s", d, log.ms(log.starts[i] - t0) / 1000)) } }
            }
            let n = max(last - first, 1)
            lock.lock(); let p = peak; lock.unlock()
            print(String(format: "buffer %3d (%.2f ms each) round %d: %d buffers, synth average %.3f ms, worst %.2f ms, over budget %d, device overloads %d, peak before volume %.2f, engine running %@",
                         frames, budget, round, n, total / Double(n), worst, over, queue.sync { overloads }, p, engine.isRunning ? "yes" : "NO"))
            if !late.isEmpty { print("    slow buffers: " + late.joined(separator: ", ")) }
        }
        AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener)
        engine.stop()
    }
}
