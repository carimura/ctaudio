import Foundation
import ProbeKit

// render selftest             check that scheduled notes land on the sample they were stamped with
// render patches [outdir] [id] load every starter patch (or one); with outdir, write a short demo WAV of each
// render <song.json> <out.wav>

let args = Array(CommandLine.arguments.dropFirst())
setvbuf(stdout, nil, _IONBF, 0)

func selftest() throws {
    for (label, mode) in [("absolute sample time", ScheduleMode.absolute), ("immediate + offset  ", .immediateOffset)] {
        for target in [10_000, 33_333, 48_000] {
            let hit = Track(name: "hit", patch: "drums", notes: [[Double(target) / sampleRate, 0.25, 38, 127]])
            let r = try render(Song(tempo: 60, tracks: [hit]), to: nil, mode: mode, tail: 1)
            print("\(label)  stamped \(target)  first sound \(r.firstSound)  off by \(r.firstSound - target) samples")
        }
    }
}

func demo(_ p: Patch) -> Song {
    if p.drums {
        var notes: [[Double]] = []
        for bar in 0..<2 {
            let b = Double(bar) * 4
            for i in 0..<8 { notes.append([b + Double(i) * 0.5, 0.25, 42, i % 2 == 0 ? 90 : 60]) }
            notes += [[b, 0.5, 36, 110], [b + 2.5, 0.5, 36, 100], [b + 1, 0.5, 38, 105], [b + 3, 0.5, 38, 110]]
        }
        for i in 0..<8 { notes.append([7 + Double(i) * 0.125, 0.1, 38, 60 + Double(i) * 9]) }
        notes.append([8, 1, 49, 115]); notes.append([8, 1, 36, 115])
        return Song(tempo: 100, tracks: [Track(name: p.label, patch: p.id, notes: notes)])
    }
    let low = p.id.contains("bass")
    let root = low ? 28.0 : 48.0
    var notes: [[Double]] = []
    for (i, step) in [0.0, 4, 7, 12, 16, 12, 7, 4].enumerated() { notes.append([Double(i) * 0.5, 0.5, root + step, 85]) }
    if !low { for step in [0.0, 4, 7, 12] { notes.append([4, 3, root + step, 80]) } } else { notes.append([4, 3, root, 90]) }
    return Song(tempo: 100, tracks: [Track(name: p.label, patch: p.id, notes: notes)])
}

do {
    switch args.first {
    case "selftest":
        try selftest()
    case "livecheck":
        try liveCheck()
    case "startupcheck":
        try liveCheckStartup()
    case "kitcheck":
        try kitCheck()
    case "stress":
        try stress()
    case "tsfstress":
        tsfStress()
    case "kitmap":
        kitMap()
    case "patches":
        let dir = args.count > 1 ? URL(fileURLWithPath: args[1]) : nil
        if let dir { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        for p in Bank.patches where args.count < 3 || args[2] == p.id {
            do {
                let r = try render(demo(p), to: dir?.appendingPathComponent("\(p.id).wav"))
                print("OK   \(p.id) (\(p.label))  peak \(String(format: "%.2f", r.peak))")
            } catch { print("FAIL \(p.id) (\(p.label))  \(error.localizedDescription)") }
        }
    case let path? where args.count == 2:
        let song = try JSONDecoder().decode(Song.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let r = try render(song, to: URL(fileURLWithPath: args[1]))
        print("rendered \(String(format: "%.1f", Double(r.frames) / sampleRate)) s, peak \(String(format: "%.2f", r.peak)), \(song.tracks.map { "\($0.name): \($0.notes.count) notes" }.joined(separator: ", "))")
    default:
        print("usage: render selftest | patches [outdir] | <song.json> <out.wav>")
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}
