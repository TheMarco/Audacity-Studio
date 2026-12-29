import SwiftUI
import AppKit

struct CommandPaletteView: View {
    @Bindable var store: StudioStore
    @Bindable var board: CommandBoard
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var focused: String?
    @State private var editing: String?
    @State private var hint = "Return runs a command. Click a shortcut to change it."
    @FocusState private var searching: Bool

    private var matches: [StudioCommand] { board.rows.filter { $0.contains(query) } }
    private var choice: StudioCommand? { matches.first { $0.id == focused } ?? matches.first }
    private func run(_ command: StudioCommand) {
        guard command.reason == nil, editing == nil else { return }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            guard !store.hasOpenSheet else { return }
            board.execute(command.id, store: store)
        }
    }
    private func edit(_ row: StudioCommand) {
        editing = row.id
        hint = "Press a shortcut. Escape cancels. Delete restores the original shortcut."
        board.capture = { [weak board] event in
            guard let board else { return false }
            if event.isARepeat { return true }
            if event.keyCode == 53 { hint = "Shortcut unchanged." }
            else {
                let key = StudioBinding(event)
                guard key != nil || event.keyCode == 51 else { hint = "Choose a letter, number or punctuation key."; return true }
                if let conflict = board.update(row, to: key) {
                    hint = conflict + " Choose another shortcut."
                    return true
                }
                hint = "Saved. Custom shortcuts apply in the editor when text entry is inactive."
            }
            editing = nil; board.capture = nil; searching = true
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commands or describe an edit…", text: $query).textFieldStyle(.plain)
                    .font(.title3).focused($searching).onSubmit { if let choice { run(choice) } }
                    .onKeyPress(.downArrow) { focused = matches.first?.id; searching = false; return .handled }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            List(matches, selection: $focused) { row in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).lineLimit(1).foregroundStyle(row.reason == nil ? .primary : .secondary)
                        Text(row.reason ?? row.group).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(editing == row.id ? "Press keys…" : board.shortcut(row)?.value ?? "Set shortcut") { edit(row) }
                        .font(.system(.body, design: .monospaced)).buttonStyle(.bordered)
                }
                .padding(.vertical, 3).contentShape(Rectangle()).onTapGesture(count: 2) { run(row) }
                .tag(row.id)
            }
            .onKeyPress(.return) { if let choice { run(choice) }; return .handled }
            .overlay { if matches.isEmpty { Text("No matching commands").foregroundStyle(.secondary) } }
            Text(hint).font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Reset All Shortcuts") { board.reset(); hint = "Original shortcuts restored." }
                    .disabled(board.overrides.isEmpty || editing != nil)
                Spacer()
                Button("Run") { if let choice { run(choice) } }
                    .disabled(choice == nil || choice?.reason != nil || editing != nil)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16).frame(width: 575, height: 440)
        .onAppear { searching = true; focused = matches.first?.id }
        .onChange(of: query) { _, _ in focused = matches.first?.id }
        .onDisappear { board.capture = nil }
    }
}
