import SwiftUI

/// Structured arguments stay in the form draft when the user collapses
/// options. Only the final provider payload uses the provider's JSON types.
struct MCPObjectEditor: View {
    let field: MCPParsedField
    @Binding var text: String

    private var rows: [[String: Any]] {
        let value = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        if field.isArray { return value as? [[String: Any]] ?? [] }
        return [value as? [String: Any] ?? [:]]
    }

    var body: some View {
        let children = field.objectFields
        let items = rows
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 8) {
                    if field.isArray {
                        HStack {
                            Text("\(field.title) · \(index + 1)").font(StudioTheme.titleFont)
                            Spacer()
                            Button("Remove") {
                                var copy = rows
                                guard copy.indices.contains(index) else { return }
                                copy.remove(at: index)
                                save(copy)
                            }.controlSize(.small)
                        }
                    }
                    ForEach(children) { child in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(child.title + (child.required ? " *" : ""))
                                .frame(width: 145, alignment: .leading)
                                .foregroundStyle(StudioTheme.textSecondary)
                            input(child, at: index)
                        }
                        .help(child.description.isEmpty ? child.title : child.description)
                    }
                }
                .padding(12)
                .background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 7))
            }
            if field.isArray {
                Button {
                    save(rows + [[:]])
                } label: { Label("Add item", systemImage: "plus") }
                .disabled(items.count >= (field.schema["maxItems"] as? Int ?? .max))
            }
        }
        .font(StudioTheme.controlFont)
    }

    private func save(_ items: [[String: Any]]) {
        if items.isEmpty || (!field.isArray && items[0].isEmpty) { text = ""; return }
        let value: Any = field.isArray ? items as Any : items[0] as Any
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            text = String(decoding: data, as: UTF8.self)
        }
    }

    @ViewBuilder
    private func input(_ child: MCPParsedField, at index: Int) -> some View {
        let value = Binding<String>(
            get: {
                let items = rows
                guard items.indices.contains(index), let raw = items[index][child.name] else { return "" }
                if child.kind == .boolean, let b = raw as? Bool { return String(b) }
                if let array = raw as? [String] { return array.joined(separator: ", ") }
                if JSONSerialization.isValidJSONObject(raw),
                   let data = try? JSONSerialization.data(withJSONObject: raw) { return String(decoding: data, as: UTF8.self) }
                return String(describing: raw)
            },
            set: { updated in
                var items = rows
                guard items.indices.contains(index) else { return }
                // Preserve incomplete text while typing. Validation runs on submit.
                items[index][child.name] = updated.isEmpty ? nil : updated
                save(items)
            })
        switch child.kind {
        case .enumChoice(let choices):
            Picker(child.title, selection: value) {
                Text("Choose…").tag("")
                ForEach(choices, id: \.self) { Text($0).tag($0) }
            }.labelsHidden()
        case .boolean:
            Picker(child.title, selection: value) {
                Text("Default").tag("")
                Text("Yes").tag("true")
                Text("No").tag("false")
            }.labelsHidden()
        case .number(let low, let high, _):
            let hint = [low, high].compactMap { $0?.formatted() }.joined(separator: " – ")
            TextField(hint.isEmpty ? "Number" : hint, text: value)
        case .stringList:
            TextField("Separate items with commas", text: value)
        default:
            TextField(child.kind == .jsonRaw ? "JSON" : child.title, text: value, axis: .vertical).lineLimit(1...5)
        }
    }
}
