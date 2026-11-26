import Foundation
import Observation
import CTSF

/// The patch list, and the folder of SoundFont files behind it.
/// The list is `patches.json` in that folder; importing a SoundFont copies the file in next to it.
@Observable
public final class PatchLibrary {
    public private(set) var patches: [Patch] = []
    public let folder: URL

    /// Loaded SoundFonts by file name. Each is loaded once and shared by every instrument that plays it.
    @ObservationIgnored private var fonts: [String: OpaquePointer] = [:]

    /// One preset inside a SoundFont file.
    public struct Preset: Identifiable, Hashable {
        public let name: String, bank: Int, program: Int
        public var id: Int { bank << 8 | program }
        public var kind: Patch.Kind { bank == 128 ? .drums : .melodic }
    }

    public static let defaultFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CTSounds/Patches")

    /// The bank the starter patches come from, and the six patches a new library begins with.
    static let starterFile = "GeneralUser-GS.sf2"
    static let starters: [(id: String, name: String, bank: Int, program: Int)] = [
        ("piano", "Grand Piano", 0, 0), ("strings", "String Ensemble", 0, 48), ("guitar", "Nylon Guitar", 0, 24),
        ("bass", "Fingered Bass", 0, 33), ("drums", "Standard Kit", 128, 0), ("drums-808", "808 Kit", 128, 25),
    ]

    public init(folder: URL = PatchLibrary.defaultFolder) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([Patch].self, from: data) {
            patches = saved
        } else if FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.starterFile).path) {
            patches = Self.starters.map {
                Patch(id: $0.id, name: $0.name, kind: $0.bank == 128 ? .drums : .melodic,
                      source: .soundFont(file: Self.starterFile, bank: $0.bank, program: $0.program))
            }
            save()
        }
    }

    deinit { fonts.values.forEach { tsf_close($0) } }

    private var index: URL { folder.appendingPathComponent("patches.json") }

    public subscript(id: String) -> Patch? { patches.first { $0.id == id } }

    /// The loaded SoundFont for a file in the library folder, or nil if it cannot be read.
    func font(_ file: String) -> OpaquePointer? {
        if let font = fonts[file] { return font }
        guard let font = tsf_load_filename(folder.appendingPathComponent(file).path) else { return nil }
        fonts[file] = font
        return font
    }

    /// Where a preset sits inside a loaded font, or nil if the font has no such preset.
    func presetIndex(in font: OpaquePointer, bank: Int, program: Int) -> Int32? {
        let i = tsf_get_presetindex(font, Int32(bank), Int32(program))
        return i < 0 ? nil : i
    }

    /// Every preset in a SoundFont file that is in the library folder, in bank and program order.
    public func presets(inFile file: String) -> [Preset] {
        guard let font = font(file) else { return [] }
        return (0..<tsf_get_presetcount(font)).map { i in
            Preset(name: String(cString: tsf_get_presetname(font, i)).trimmingCharacters(in: .whitespaces),
                   bank: Int(ctsf_preset_bank(font, i)), program: Int(ctsf_preset_program(font, i)))
        }.sorted { ($0.bank, $0.program) < ($1.bank, $1.program) }
    }

    /// Copies a SoundFont into the library folder and returns its file name there. Adds no patches by itself.
    public func importFile(_ url: URL) throws -> String {
        let fm = FileManager.default
        if url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL { return url.lastPathComponent }
        func size(_ u: URL) -> Int? { (try? fm.attributesOfItem(atPath: u.path))?[.size] as? Int }
        var name = url.lastPathComponent
        var copy = 2
        // Same name and size means it is already here. Same name, different file: keep both.
        while fm.fileExists(atPath: folder.appendingPathComponent(name).path) {
            if size(folder.appendingPathComponent(name)) == size(url) { return name }
            name = "\(url.deletingPathExtension().lastPathComponent) \(copy).\(url.pathExtension)"
            copy += 1
        }
        try fm.copyItem(at: url, to: folder.appendingPathComponent(name))
        return name
    }

    /// Adds presets from a file in the library folder to the patch list. Ones already there are left alone.
    public func add(_ presets: [Preset], fromFile file: String) {
        let stem = (file as NSString).deletingPathExtension.lowercased().replacingOccurrences(of: " ", with: "-")
        for p in presets {
            let id = "\(stem)-\(p.bank)-\(p.program)"
            if self[id] == nil {
                patches.append(Patch(id: id, name: p.name, kind: p.kind, source: .soundFont(file: file, bank: p.bank, program: p.program)))
            }
        }
        save()
    }

    public func contains(_ preset: Preset, fromFile file: String) -> Bool {
        patches.contains { $0.source == .soundFont(file: file, bank: preset.bank, program: preset.program) }
    }

    public func remove(_ id: String) {
        patches.removeAll { $0.id == id }
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(patches).write(to: index, options: .atomic)
    }
}
