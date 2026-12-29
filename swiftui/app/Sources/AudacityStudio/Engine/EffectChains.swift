import Foundation
import CAudacityEngine

struct SavedRack: Codable, Equatable {
    struct Slot: Codable, Equatable {
        var pluginId: String
        var name: String
        var active: Bool
        var settings: String
    }
    var active: Bool
    var slots: [Slot]
    var summary: String {
        slots.map { $0.name + ($0.active ? "" : " (off)") }.joined(separator: " → ")
    }

    func missing(in effects: [EffectDescriptor]) -> [String] {
        let installed = Set(effects.filter(\.realtime).map(\.id))
        return Array(Set(slots.filter { !installed.contains($0.pluginId) }.map(\.name))).sorted()
    }
}

struct EffectChainLibrary {
    private let file: URL?
    private(set) var entries: [String: SavedRack] = [:]
    private(set) var problem: String?

    init(file: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("AudacityStudio/Effect Chains.json")) {
        self.file = file
        reload()
    }

    private func read() throws -> [String: SavedRack] {
        guard let file else { throw CocoaError(.fileReadNoPermission) }
        do {
            return try JSONDecoder().decode([String: SavedRack].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
    }

    mutating func reload() {
        do {
            entries = try read()
            problem = nil
        } catch {
            problem = "Couldn’t read Effect Chains.json. Your file is unchanged. " + error.localizedDescription
        }
    }

    mutating func store(_ name: String, rack: SavedRack?) throws {
        // Re-read before both replace and delete. A failed load or a stale
        // menu must never become an instruction to overwrite the library.
        guard let file, problem == nil else { throw CocoaError(.fileReadUnknown) }
        do {
            guard try read() == entries else { throw CocoaError(.fileWriteFileExists) }
        } catch {
            problem = "Effect Chains.json changed or couldn’t be read. Reload the chains before saving."
            throw NSError(domain: "EffectChains", code: 1, userInfo: [
                NSLocalizedDescriptionKey: problem ?? error.localizedDescription, NSUnderlyingErrorKey: error
            ])
        }
        var next = entries
        next[name] = rack
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        entries = next
    }
}

extension StudioStore {
    var savedChains: [String: SavedRack] { chainLibrary.entries }

    func storeChain(named name: String, rack: SavedRack?) throws {
        try chainLibrary.store(name, rack: rack)
    }

    func readRack(_ track: Int64) -> SavedRack? {
        guard let raw = au_rtfx_chain_json(track) else {
            reportLastErrorIf(false)
            return nil
        }
        defer { au_engine_free_string(raw) }
        return try? JSONDecoder().decode(SavedRack.self, from: Data(bytes: raw, count: strlen(raw)))
    }

    func applyChain(_ chain: SavedRack, to track: Int64, append: Bool) {
        guard !telemetry.hasRecordingTake, let data = try? JSONEncoder().encode(chain) else { return }
        let missing = chain.missing(in: effects)
        guard missing.isEmpty else {
            errorMessage = "Unavailable plug-ins · " + missing.joined(separator: ", ")
            return
        }
        let ok = String(decoding: data, as: UTF8.self).withCString { au_rtfx_apply_chain(track, $0, append) }
        reportLastErrorIf(ok, successMsg: append ? "Appended effect chain" : "Replaced effect chain")
        if ok { selectedRackSlotIndex = nil; refreshSnapshot() }
    }
}
