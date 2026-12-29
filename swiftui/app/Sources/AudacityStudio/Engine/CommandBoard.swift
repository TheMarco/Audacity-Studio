import AppKit
import SwiftUI

struct StudioBinding: Hashable, Codable {
    var value: String
    init(_ characters: String, _ flags: NSEvent.ModifierFlags = []) {
        let base = characters == " " ? "Space" : characters.uppercased()
        value = (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + base
    }
    init?(_ event: NSEvent) {
        guard let chars = event.charactersIgnoringModifiers, chars.count == 1,
              chars == " " || chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xf700 })
        else { return nil }
        self.init(chars, event.modifierFlags)
    }
}

@MainActor
struct StudioCommand: Identifiable {
    var id: String
    var group: String
    var title: String
    var key: StudioBinding?
    var reason: String?
    var run: () -> Void
    func contains(_ needle: String) -> Bool {
        let keywords: [String: String] = [
            "Split Cut Selection": "cut without closing the gap lift leave hole",
            "Save Edited Audio As…": "print export waveform file",
            "Render Queue…": "export chapters stems",
            "Selection Statistics…": "peak sample rms dc offset",
            "Match Loudness Across Files…": "batch lufs normalize",
            "Rename Clip…": "change label name"
        ]
        let haystack = [title,group,keywords[title] ?? ""].joined(separator: " ")
        return needle.split(whereSeparator: \.isWhitespace).allSatisfy { haystack.localizedStandardContains(String($0)) }
    }
}

@MainActor @Observable
final class CommandBoard {
    struct Override: Codable {
        let original: StudioBinding?
        let replacement: StudioBinding
    }
    private static let key = "Studio.commandBindings.v1"
    @ObservationIgnored private let defaults: UserDefaults
    var rows: [StudioCommand] = []
    private(set) var overrides: [String: Override]
    private var reserved: [StudioBinding:String] = [:]
    @ObservationIgnored var capture: ((NSEvent) -> Bool)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Override].self, from: $0) } ?? [:]
    }
    func shortcut(_ row: StudioCommand) -> StudioBinding? { overrides[row.id]?.replacement ?? row.key }
    func update(_ row: StudioCommand, to key: StudioBinding?) -> String? {
        if let key, key != row.key {
            if let conflict = reserved[key] { return "Already used by \(conflict)." }
            if let other = rows.first(where: { $0.id != row.id && (shortcut($0) == key || $0.key == key) }) {
                return "Already used by \(other.title)."
            }
            if overrides.contains(where: { $0.key != row.id && ($0.value.replacement == key || $0.value.original == key) }) {
                return "Already used by another saved shortcut."
            }
            overrides[row.id] = Override(original: row.key, replacement: key)
        } else { overrides.removeValue(forKey: row.id) }
        if let data = try? JSONEncoder().encode(overrides) { defaults.set(data, forKey: Self.key) }
        return nil
    }
    func reset() { overrides = [:]; defaults.removeObject(forKey: Self.key) }

    func show(_ store: StudioStore) {
        collect(store)
        store.activeSheet = .commands
    }

    func execute(_ id: String, store: StudioStore) {
        collect(store)
        if let command = rows.first(where: { $0.id == id }), command.reason == nil { command.run() }
        else { store.statusMessage = "Command no longer available." }
    }

    func handle(_ event: NSEvent, store: StudioStore) -> Bool {
        guard !overrides.isEmpty, let key = StudioBinding(event) else { return false }
        if let id = overrides.first(where: { $0.value.replacement == key })?.key {
            if !event.isARepeat {
                collect(store)
                if let row = rows.first(where: { $0.id == id }), row.reason == nil {
                    row.run()
                } else { NSSound.beep() }
            }
            return true
        }
        // J, K and L switch owners when shuttle mode changes. An
        // override for Jump to Start must not swallow Shuttle Backward,
        // and rebinding a shuttle key must not disable the normal key.
        if ["J", "K", "L"].contains(key.value) {
            collect(store)
            return replacesCurrentDefault(key)
        }
        return overrides.values.contains { $0.original == key }
    }

    func replacesCurrentDefault(_ key: StudioBinding) -> Bool {
        rows.contains { $0.key == key && overrides[$0.id] != nil }
    }

    // Read the live menu before showing the sheet so plug-in commands, dynamic
    // enablement and platform shortcuts have the same source of truth as the app.
    private func collect(_ store: StudioStore) {
        var result: [StudioCommand] = []
        reserved = [StudioBinding("f", [.command,.option]): "Focus editor",
                    StudioBinding("k", [.command,.option]): "Find commands"]
        func visit(_ menu: NSMenu, path: [String], include: Bool) {
            if include { menu.update() }
            for item in menu.items where !item.isSeparatorItem && !item.isHidden && !item.title.isEmpty {
                if let child = item.submenu {
                    if include { visit(child, path: path + [item.title], include: true) }
                    continue
                }
                let key = item.keyEquivalent.isEmpty ? nil : StudioBinding(item.keyEquivalent, item.keyEquivalentModifierMask)
                guard include, item.title != "Find Commands…", item.title != "Open Recent" else {
                    if let key { reserved[key] = item.title }
                    continue
                }
                let title = item.title
                var transport = ["Play (Space)":" ", "Pause (Space)":" "]
                if store.shuttleKeys {
                    transport["Shuttle Backward (J)"] = "j"
                    transport["Stop at Playhead (K)"] = "k"
                    transport["Shuttle Forward (L)"] = "l"
                } else {
                    transport["Jump to Start"] = "j"
                    transport["Jump to End"] = "k"
                    transport["Toggle Loop Playback"] = "l"
                }
                let group = path.joined(separator: "  ›  ")
                let id = group + "/" + (title.hasSuffix("(Space)") ? "Play/Pause" : title)
                if result.contains(where: { $0.id == id }) { continue }
                let reason = item.isEnabled ? nil : "Unavailable with the current selection or transport"
                result.append(StudioCommand(id: id, group: group, title: title,
                    key: key ?? transport[title].map { StudioBinding($0) }, reason: reason) { [weak item] in
                    guard let item, let menu = item.menu else { return }
                    let index = menu.index(of: item)
                    if index >= 0, item.isEnabled { menu.performActionForItem(at: index) }
                })
            }
        }
        for item in NSApp.mainMenu?.items ?? [] {
            if let menu = item.submenu {
                let include = ["File","Edit","View","Multitrack","Effects","Generate","Analyze","AI & MCP","Transport"].contains(item.title)
                visit(menu, path: [item.title], include: include)
            }
        }
        let recorded = store.telemetry.hasRecordingTake
        func tool(_ title: String, _ key: String, shift: Bool = false, action: @escaping (StudioStore) -> Void) {
            result.append(StudioCommand(id: "tool/" + title, group: "Timeline", title: title,
                key: StudioBinding(key, shift ? .shift : []), reason: recorded ? "Stop recording first" : nil) { [weak store] in
                    if let store { action(store) }
                })
        }
        tool("Move tool", "v") { $0.activeTool = .move }
        tool("Razor tool", "r") { $0.activeTool = .razor }
        tool("Razor all tracks", "r", shift: true) { $0.activeTool = .razorAll }
        tool("Time selection tool", "t") { $0.activeTool = .timeSelect }
        tool("Slip tool", "y") { $0.activeTool = .slip }
        tool("Envelope tool", "e") { $0.activeTool = .envelope }
        tool("Spectral selection", "b") { $0.activeTool = .spectralBox; $0.showSpectralDisplay = true }
        tool("Stretch tool", "s") { $0.activeTool = .stretch }
        tool("Toggle snapping", "g") { $0.snapEnabled.toggle() }
        tool("Add marker", "m") { $0.addMarker() }
        tool("Pause or resume", "p") { $0.pauseOrResume() }
        tool("Find zero crossings", "z") { $0.findZeroCrossings() }
        tool("Zoom in", "=") { $0.zoom(by: 1.32) }
        tool("Zoom out", "-") { $0.zoom(by: 0.75) }
        result.append(StudioCommand(id: "clip/rename", group: "Clip", title: "Rename Clip…", key: nil,
                                     reason: store.selectedClip == nil || recorded ? "Select an editable clip" : nil) { [weak store] in
            if let track = store?.selectedTrack, let clip = store?.selectedClip { store?.arranging = .rename(track, clip) }
        })
        rows = result
    }
}
