import SwiftUI
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreAudioKit
import CoreMIDI
import ProbeKit

// M0 play probe: KeyLab -> patch, with a latency readout and a click-and-record button.
// Throwaway. It answers "does playing feel instant?" and produces a real take for the AI probe.

@main
struct PlayProbeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup("CTSounds play probe") {
            ContentView().environmentObject(model).frame(width: 480)
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        Form {
            Section("Keyboard") {
                Text(m.sources.isEmpty ? "No MIDI keyboard found" : m.sources.joined(separator: ", "))
                LabeledContent("Last note", value: m.lastNote)
                LabeledContent("Notes played", value: "\(m.noteCount)")
                LabeledContent("MIDI handling delay", value: String(format: "%.2f ms", m.midiDelayMs))
            }
            Section("Sound") {
                Picker("Patch", selection: $m.patch) {
                    ForEach(Bank.patches, id: \.id) { Text($0.label).tag($0.id) }
                    Text("Analog Lab V (plugin)").tag("plugin")
                }
                if m.patch == "plugin" {
                    Button("Show Analog Lab V window") { m.showPluginWindow() }.disabled(!m.pluginLoaded)
                } else {
                    LabeledContent("SoundFont preset", value: m.presetName)
                }
            }
            Section("Latency") {
                Picker("Buffer", selection: $m.bufferFrames) {
                    ForEach([64, 128, 256, 512], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Text(m.latencyText).font(.callout).foregroundStyle(.secondary)
            }
            Section("Record a take") {
                Stepper("Tempo \(Int(m.bpm)) bpm", value: $m.bpm, in: 50...180, step: 2).disabled(m.recording)
                Button(m.recording ? "Stop and save" : "Record (one bar count-in)") { m.toggleRecord() }
                    .keyboardShortcut("r", modifiers: [])
                if !m.status.isEmpty { Text(m.status).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }
}

final class Model: ObservableObject {
    @Published var sources: [String] = []
    @Published var patch = "piano" { didSet { selectPatch() } }
    @Published var bufferFrames = 128 { didSet { rebuild() } }
    @Published var latencyText = ""
    @Published var lastNote = "none yet"
    @Published var noteCount = 0
    @Published var midiDelayMs = 0.0
    @Published var bpm = 96.0
    @Published var recording = false
    @Published var status = ""
    @Published var pluginLoaded = false
    @Published var presetName = ""

    private let engine = AVAudioEngine()
    private var synth: SoundFontSynth?
    private var plugin: AVAudioUnit?
    private var pluginWindow: NSWindow?
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()

    // Shared with the MIDI thread; guarded by `lock`.
    private let lock = NSLock()
    private var target: ((UInt8, UInt8, UInt8) -> Void)?   // plays a message (status without channel, data 1, data 2)
    private var capturing = false
    private var captured: [(time: UInt64, kind: UInt8, d1: UInt8, d2: UInt8)] = []

    private var beatZero: UInt64 = 0          // host time of beat 0, after the count-in
    private var nextClick = 0
    private var clickTimer: DispatchSourceTimer?
    private var outputLatency = 0.0           // seconds
    private var lastRebuild = Date.distantPast
    private let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()

    init() {
        rebuild()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // The engine stopped itself (output device changed). Ignore the echo of a restart we just did ourselves.
            guard let self, Date().timeIntervalSince(self.lastRebuild) > 1 else { return }
            self.rebuild()
        }
        setupMIDI()
        if ProcessInfo.processInfo.environment["PROBE_SELFTEST"] != nil { selfTest() }
    }

    // MARK: Engine

    /// Instruments run at the hardware rate. With a rate conversion in the path, scheduled clicks drift (measured: 0.13%).
    private func connect(_ node: AVAudioNode) {
        if node.engine == nil { engine.attach(node) }
        let format = AVAudioFormat(standardFormatWithSampleRate: engine.outputNode.outputFormat(forBus: 0).sampleRate, channels: 2)
        do { try engine.connectNode(node, to: engine.mainMixerNode, format: format) } catch { status = "engine: \(error.localizedDescription)" }
    }

    /// Full restart, used at launch, for every buffer change, and when the output device changes.
    /// The SoundFont synth is made new each time so it always runs at the device's sample rate.
    /// A paused engine cannot grow its buffer (it goes silent), hence the full stop.
    private func rebuild() {
        if recording { stopRecording() }
        lock.lock(); target = nil; lock.unlock()
        engine.stop()
        if let old = synth { engine.detach(old.node) }
        synth = SoundFontSynth(sampleRate: engine.outputNode.outputFormat(forBus: 0).sampleRate)
        if let synth { connect(synth.node) } else { status = "Could not load the SoundFont." }
        if let plugin { engine.disconnectNodeOutput(plugin); connect(plugin) }
        var frames = UInt32(bufferFrames)
        if let unit = engine.outputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, 4)
        }
        do { try engine.start() } catch { status = "engine: \(error.localizedDescription)" }
        lastRebuild = Date()
        selectPatch()
        updateLatency()
    }

    private func selectPatch() {
        if patch == "plugin" {
            if let p = plugin as? AVAudioUnitMIDIInstrument { setTarget { p.sendMIDIEvent($0, data1: $1, data2: $2) } } else { loadPlugin() }
        } else if let synth, let channel = try? synth.select(patch) {
            setTarget { synth.send($0 | channel, $1, $2) }
            presetName = synth.presetName(patch)
        }
    }

    private func setTarget(_ play: @escaping (UInt8, UInt8, UInt8) -> Void) {
        lock.lock(); target = play; lock.unlock()
    }

    private func loadPlugin() {
        status = "Loading Analog Lab V…"
        let desc = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: fourcc("Alav"),
                                             componentManufacturer: fourcc("Artu"), componentFlags: 0, componentFlagsMask: 0)
        AVAudioUnit.instantiate(with: desc, options: []) { [weak self] unit, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let unit else { self.status = "plugin: \(error?.localizedDescription ?? "failed to load")"; return }
                self.connect(unit)
                (unit as? AVAudioMixing)?.volume = 0.5   // headroom, as before
                self.plugin = unit
                self.pluginLoaded = true
                self.status = ""
                self.selectPatch()
            }
        }
    }

    func showPluginWindow() {
        plugin?.auAudioUnit.requestViewController { [weak self] controller in
            DispatchQueue.main.async {
                guard let self, let controller else { return }
                let window = NSWindow(contentViewController: controller)
                window.title = "Analog Lab V"
                window.isReleasedWhenClosed = false
                window.makeKeyAndOrderFront(nil)
                self.pluginWindow = window
            }
        }
    }

    private func updateLatency() {
        let device = engine.outputNode.auAudioUnit.deviceID
        func read<T>(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: inout T, on object: AudioObjectID) {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size)
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        }
        var rate = Float64(48000), buffer = UInt32(0), deviceLatency = UInt32(0), safety = UInt32(0)
        var name: Unmanaged<CFString>?
        read(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, on: device)
        read(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, &buffer, on: device)
        read(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, &deviceLatency, on: device)
        read(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, &safety, on: device)
        read(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name, on: device)
        // A key press waits for the next buffer to start (0 to 1 buffer), then the buffer travels to the speaker.
        let fixed = Double(buffer + deviceLatency + safety) / rate
        outputLatency = fixed
        latencyText = String(format: "%.1f to %.1f ms from key to speaker on %@ (buffer %d frames at %.0f Hz, device adds %d).",
                             fixed * 1000, (fixed + Double(buffer) / rate) * 1000,
                             (name?.takeRetainedValue() as String?) ?? "output", buffer, rate, deviceLatency + safety)
    }

    // MARK: MIDI in

    private func setupMIDI() {
        MIDIClientCreateWithBlock("CTSounds probe" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { self?.connectSources() }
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
            // The KeyLab's other ports carry DAW-control and plugin-control messages, not playing.
            if ["MCU/HUI", "ALV", "DINTHRU"].contains(where: name.contains) { continue }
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
                handle(kind: UInt8((word >> 16) & 0xF0), d1: UInt8((word >> 8) & 0x7F), d2: UInt8(word & 0x7F), stamp: stamp, now: now)
            }
        }
    }

    private func handle(kind: UInt8, d1: UInt8, d2: UInt8, stamp: UInt64, now: UInt64) {
        guard [0x80, 0x90, 0xB0, 0xE0].contains(kind) else { return }
        lock.lock()
        let target = self.target
        if capturing { captured.append((stamp, kind, d1, d2)) }
        lock.unlock()
        target?(kind, d1, d2)
        guard kind == 0x90, d2 > 0 else { return }
        let delay = now > stamp ? seconds(now - stamp) * 1000 : 0
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let label = "\(names[Int(d1) % 12])\(Int(d1) / 12 - 1)  velocity \(d2)"
        DispatchQueue.main.async {
            self.lastNote = label
            self.noteCount += 1
            self.midiDelayMs += (delay - self.midiDelayMs) / Double(min(self.noteCount, 50))
        }
    }

    // MARK: Click and record

    func toggleRecord() { recording ? stopRecording() : startRecording() }

    private func startRecording() {
        let beat = hostTicks(60 / bpm)
        beatZero = mach_absolute_time() + hostTicks(0.3) + 4 * beat
        nextClick = -4
        lock.lock(); captured = []; capturing = true; lock.unlock()
        recording = true
        status = "Recording. Four clicks, then play."
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "click", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        timer.setEventHandler { [weak self] in self?.scheduleClicks() }
        timer.resume()
        clickTimer = timer
    }

    /// Hands each click to the synth a little ahead of time, stamped with when it should sound, so timer jitter never
    /// reaches the audio. The synth places it on the exact sample.
    private func scheduleClicks() {
        let beat = Int64(hostTicks(60 / bpm))
        let horizon = Int64(mach_absolute_time() + hostTicks(0.15))
        while true {
            let when = Int64(beatZero) + Int64(nextClick) * beat
            if when > horizon { break }
            let downbeat = ((nextClick % 4) + 4) % 4 == 0
            synth?.send(0x9F, downbeat ? 76 : 77, downbeat ? 120 : 85, at: UInt64(when))   // high and low wood block
            nextClick += 1
        }
    }

    private func stopRecording() {
        clickTimer?.cancel()
        clickTimer = nil
        let end = mach_absolute_time()
        lock.lock(); capturing = false; let events = captured; lock.unlock()
        recording = false

        // What was heard left the speaker `outputLatency` late, so the playing lags the grid by that much. Take it back out.
        func beat(_ time: UInt64) -> Double {
            let s = Double(Int64(time) - Int64(beatZero)) * Double(timebase.numer) / Double(timebase.denom) / 1e9
            return ((s - outputLatency) * bpm / 60 * 1000).rounded() / 1000
        }
        var held: [UInt8: (Double, UInt8)] = [:]
        var notes: [[Double]] = [], cc: [[Double]] = []
        func close(_ pitch: UInt8, at b: Double) {
            guard let (start, velocity) = held.removeValue(forKey: pitch), b > 0 else { return }
            notes.append([max(0, start), max(0.05, b - max(0, start)), Double(pitch), Double(velocity)])
        }
        for e in events {
            let b = beat(e.time)
            if e.kind == 0x90, e.d2 > 0 { close(e.d1, at: b); held[e.d1] = (b, e.d2) }
            else if e.kind == 0x80 || e.kind == 0x90 { close(e.d1, at: b) }
            else if e.kind == 0xB0 { cc.append([max(0, b), Double(e.d1), Double(e.d2)]) }
        }
        for pitch in Array(held.keys) { close(pitch, at: beat(end)) }
        notes.sort { $0[0] < $1[0] }
        guard !notes.isEmpty else { status = "Nothing recorded."; return }

        let song = Song(tempo: bpm, tracks: [Track(name: "Take", patch: patch == "plugin" ? "piano" : patch, notes: notes, cc: cc.isEmpty ? nil : cc)])
        let takes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("takes")
        let stamp = DateFormatter(); stamp.dateFormat = "HHmmss"
        let file = takes.appendingPathComponent("take-\(stamp.string(from: Date())).json")
        do {
            try FileManager.default.createDirectory(at: takes, withIntermediateDirectories: true)
            try JSONEncoder().encode(song).write(to: file)
            status = "Saved \(notes.count) notes over \(Int((notes.last![0] / 4).rounded(.up))) bars to takes/\(file.lastPathComponent)"
        } catch { status = "save failed: \(error.localizedDescription)" }
    }

    // MARK: Time

    private func hostTicks(_ s: Double) -> UInt64 { UInt64(s * 1e9 * Double(timebase.denom) / Double(timebase.numer)) }
    private func seconds(_ ticks: UInt64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9 }
}

extension Model {
    /// PROBE_SELFTEST=1: drive the same code paths as the window's controls, muted, and print a fingerprint of the
    /// sound after each step. The real piano has a brightness near 0.25; the synth's sine fallback is near 0.03.
    func selfTest() {
        setvbuf(stdout, nil, _IONBF, 0)
        engine.mainMixerNode.outputVolume = 0
        func note(_ kind: UInt8, _ n: UInt8, _ velocity: UInt8) { handle(kind: kind, d1: n, d2: velocity, stamp: mach_absolute_time(), now: mach_absolute_time()) }
        /// Records the synth's output while `play` runs, then for `ring` seconds more.
        func capture(ring: Double, _ play: () -> Void) -> [Float] {
            let guardLock = NSLock()
            var samples: [Float] = []
            guard let node = synth?.node else { return [] }
            node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                guardLock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))); guardLock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.4)
            guardLock.lock(); samples.removeAll(); guardLock.unlock()
            play()
            Thread.sleep(forTimeInterval: ring)
            node.removeTap(onBus: 0)
            return samples
        }
        func hit(_ notes: [UInt8]) -> [Float] {
            let s = capture(ring: 0.6) { for n in notes { note(0x90, n, 100) } }
            for n in notes { note(0x80, n, 0) }
            return s
        }
        func fingerprint(_ label: String, _ notes: [UInt8]) {
            let s = hit(notes)
            let rms = (s.reduce(0) { $0 + $1 * $1 } / Float(max(s.count, 1))).squareRoot()
            var diff: Float = 0, level: Float = 0, peak: Float = 0
            for i in 1..<max(s.count, 2) where s.count > 2 { diff += abs(s[i] - s[i - 1]); level += abs(s[i]); peak = max(peak, abs(s[i])) }
            print(String(format: "%@: loudness %.4f, peak %.2f, brightness %.3f", label, rms, peak, level > 0 ? diff / level : 0) + "  [engine running \(engine.isRunning), status \"\(status)\"]")
        }
        /// 1.0 means the two recordings are the same sound; near 0 means unrelated sounds.
        func match(_ a: [Float], _ b: [Float]) -> Float {
            func trimmed(_ s: [Float]) -> ArraySlice<Float> { s[(s.firstIndex { abs($0) > 0.001 } ?? 0)...].prefix(12000) }
            let x = Array(trimmed(a)), y = Array(trimmed(b))
            let n = min(x.count, y.count)
            guard n > 1000 else { return 0 }
            var xy: Float = 0, xx: Float = 0, yy: Float = 0
            for i in 0..<n { xy += x[i] * y[i]; xx += x[i] * x[i]; yy += y[i] * y[i] }
            return xx > 0 && yy > 0 ? xy / (xx * yy).squareRoot() : 0
        }
        var overloads = 0
        let overloadQueue = DispatchQueue(label: "overload")
        var overloadAddress = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(engine.outputNode.auAudioUnit.deviceID, &overloadAddress, overloadQueue) { _, _ in overloads += 1 }

        DispatchQueue.global().async {
            fingerprint("at launch, piano one note", [60])
            fingerprint("at launch, piano chord", [60, 64, 67])
            for frames in [256, 64, 512, 128] {
                DispatchQueue.main.sync { self.bufferFrames = frames }
                fingerprint("buffer \(frames), piano chord", [60, 64, 67])
            }

            print("kits, compared with the Standard kit (1.00 = the same sound):")
            var standard: [UInt8: [Float]] = [:]
            for kit in Bank.patches.filter(\.drums).map(\.id) + ["drums"] {
                DispatchQueue.main.sync { self.patch = kit }
                Thread.sleep(forTimeInterval: 2)   // let the previous sound die away first
                var line = "  \(self.presetName)".padding(toLength: 16, withPad: " ", startingAt: 0)
                for (name, key) in [("kick", UInt8(36)), ("snare", 38), ("closed hat", 42), ("crash", 49)] {
                    let s = hit([key])
                    if let reference = standard[key] { line += String(format: "  %@ %.2f", name, match(reference, s)) } else { standard[key] = s; line += "  \(name) (reference)" }
                }
                print(line)
            }

            for frames in [64, 128] {
                DispatchQueue.main.sync { self.patch = "piano"; self.bufferFrames = frames }
                Thread.sleep(forTimeInterval: 0.5)
                _ = self.synth?.worstRenderMs()
                overloadQueue.sync { overloads = 0 }
                // 24 strikes of 10 notes at full velocity, pedal down, about 90 ms apart.
                let s = capture(ring: 1.5) {
                    note(0xB0, 64, 127)
                    for strike in 0..<24 {
                        let base = UInt8(36 + (strike * 5) % 36)
                        for i in 0..<10 { note(0x90, base + UInt8(i * 3), 127) }
                        Thread.sleep(forTimeInterval: 0.06)
                        for i in 0..<10 { note(0x80, base + UInt8(i * 3), 0) }
                        Thread.sleep(forTimeInterval: 0.03)
                    }
                }
                note(0xB0, 64, 0)
                print(String(format: "pile-up at buffer %d (%.2f ms each): slowest buffer took %.3f ms, device overloads %d, peak %.2f",
                             frames, Double(frames) / 48, self.synth?.worstRenderMs() ?? -1, overloadQueue.sync { overloads }, s.map(abs).max() ?? 0))
            }

            // Eight clicks a quarter second apart, stamped ahead of time; measure where they actually landed.
            Thread.sleep(forTimeInterval: 4)   // let the piano die away first
            let quarter = self.hostTicks(0.25)
            let clicks = capture(ring: 2.5) {
                let first = mach_absolute_time() + self.hostTicks(0.3)
                for i in 0..<8 { self.synth?.send(0x9F, 76, 120, at: first + UInt64(i) * quarter) }
            }
            var onsets: [Int] = []
            for (i, v) in clicks.enumerated() where abs(v) > 0.02 && i > (onsets.last ?? -5000) + 4000 { onsets.append(i) }
            print("click spacing in samples (12000 is exact): \(zip(onsets.dropFirst(), onsets).map { $0 - $1 }), first click at sample \(onsets.first ?? -1) (14400 expected), loudest \(clicks.map(abs).max() ?? 0)")

            DispatchQueue.main.sync { self.rebuild() }
            fingerprint("after a simulated output-device change, piano chord", [60, 64, 67])
            Thread.sleep(forTimeInterval: 1.5)
            fingerprint("two seconds later (no restart loop), piano chord", [60, 64, 67])
            exit(0)
        }
    }
}

func fourcc(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
