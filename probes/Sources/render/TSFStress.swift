import Foundation
import ProbeKit
import CTSF

/// For every kit: which drum keys (35 to 81, the General MIDI drum range) sound different from the Standard kit.
func kitMap() {
    guard let f = tsf_load_filename(Bank.url.path) else { print("could not load the SoundFont"); return }
    tsf_set_output(f, TSF_MONO, 48000, 0)
    func sound(_ program: UInt8, _ key: Int32) -> [Float] {
        tsf_reset(f)
        var out = [Float](repeating: 0, count: 12000)
        tsf_note_on(f, tsf_get_presetindex(f, 128, Int32(program)), key, 0.8)
        tsf_render_float(f, &out, 12000, 0)
        return out
    }
    let standard = (35...81).map { sound(0, Int32($0)) }
    for kit in Bank.patches.filter(\.drums).dropFirst() {
        var different: [Int] = []
        for key in 35...81 {
            let a = standard[key - 35], b = sound(kit.program, Int32(key))
            var ab: Float = 0, aa: Float = 0, bb: Float = 0
            for i in 0..<12000 { ab += a[i] * b[i]; aa += a[i] * a[i]; bb += b[i] * b[i] }
            if !(aa > 0 && bb > 0 && ab / (aa * bb).squareRoot() > 0.99) { different.append(key) }
        }
        print("\(kit.label): \(different.count) of 47 keys differ from Standard: \(different)")
    }
    tsf_close(f)
}

/// The same pile-up as `stress`, through TinySoundFont, computed as fast as possible, timing every buffer.
func tsfStress() {
    let env = ProcessInfo.processInfo.environment
    let velocity = Float(env["PROBE_VEL"] ?? "") ?? 100
    let pedal = env["PROBE_PEDAL"] != "0"
    let voices = Int32(env["PROBE_VOICES"] ?? "") ?? 256
    var timebase = mach_timebase_info_data_t(); mach_timebase_info(&timebase)
    func ms(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }
    let loadStart = mach_absolute_time()
    guard let f = tsf_load_filename(Bank.url.path) else { print("could not load the SoundFont"); return }
    print(String(format: "loaded in %.0f ms, %d presets", ms(mach_absolute_time() - loadStart), tsf_get_presetcount(f)))
    tsf_set_output(f, TSF_STEREO_INTERLEAVED, 48000, 0)
    tsf_set_max_voices(f, voices)
    for frames in [64, 128, 256, 512] {
        tsf_reset(f)
        tsf_channel_set_presetnumber(f, 0, 0, 0)
        var buffer = [Float](repeating: 0, count: frames * 2)
        let budget = Double(frames) / 48000 * 1000
        var position = 0, total = 0.0, worst = 0.0, blocks = 0, peak: Float = 0, mostVoices: Int32 = 0, over = 0
        // The same script as the live test: 24 strikes of 10 notes, 96 ms apart, then let it ring.
        var events: [(Int, Int32, Float)] = []   // sample, key, velocity (0 = off)
        for strike in 0..<24 {
            let base = Int32(36 + (strike * 5) % 36), at = strike * 4608
            for i in 0..<10 {
                events.append((at, base + Int32(i * 3), velocity / 127))
                events.append((at + 3072, base + Int32(i * 3), 0))
            }
        }
        events.sort { $0.0 < $1.0 }
        var next = 0
        tsf_channel_midi_control(f, 0, 64, pedal ? 127 : 0)
        while position < 48000 * 4 {
            let t = mach_absolute_time()
            while next < events.count, events[next].0 < position + frames {
                let e = events[next]; next += 1
                if e.2 > 0 { tsf_channel_note_on(f, 0, e.1, e.2) } else { tsf_channel_note_off(f, 0, e.1) }
            }
            tsf_render_float(f, &buffer, Int32(frames), 0)
            let d = ms(mach_absolute_time() - t)
            total += d; worst = max(worst, d); blocks += 1
            if d > budget { over += 1 }
            for s in buffer { peak = max(peak, abs(s)) }
            mostVoices = max(mostVoices, tsf_active_voice_count(f))
            position += frames
        }
        print(String(format: "buffer %3d (%.2f ms each): %d buffers, average %.3f ms, worst %.3f ms, over budget %d, most voices at once %d, peak %.2f",
                     frames, budget, blocks, total / Double(blocks), worst, over, mostVoices, peak))
    }
    for (name, bank, number) in [("piano", Int32(0), Int32(0)), ("standard kit", 128, 0), ("808 kit", 128, 25), ("brush kit", 128, 40)] {
        print("  \(name): \(String(cString: tsf_bank_get_presetname(f, bank, number)))")
    }
    tsf_close(f)
}
