import SwiftUI

/// Some model runners advertise an open dictionary with no list of fields.
/// Preserve the user's existing data and expose scalar values without JSON syntax.
struct MCPParameterEditor: View {
    @Binding var text: String
    @Binding var unfinished: Bool
    @State private var name = ""
    @State private var value = ""
    @State private var type = "Text"
    @State private var editing: String?

    private var entries: [String: Any]? {
        if text.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private var key: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var typed: Any? {
        switch type {
        case "Number":
            guard let n = Double(value), n.isFinite else { return nil }
            if let i = Int(value) { return i }
            return n
        case "Yes / No": return value == "true"
        case "Object / list": return try? JSONSerialization.jsonObject(with: Data(value.utf8))
        default: return value.isEmpty ? nil : value
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let entries {
                Text("Add the parameters your model accepts. Use All tools for the full JSON editor.")
                    .font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                ForEach(entries.keys.sorted(), id: \.self) { key in
                    if let stored = entries[key] {
                        HStack {
                            Text(key).font(StudioTheme.titleFont).lineLimit(1)
                            Text(describe(stored).1).lineLimit(1).foregroundStyle(StudioTheme.textSecondary)
                            Spacer()
                            Button("Edit") {
                                let item = describe(stored)
                                editing = key
                                name = key
                                type = item.0
                                value = item.1
                            }
                            Button { var items = entries; items[key] = nil; save(items) } label: {
                                Image(systemName: "minus.circle")
                            }.accessibilityLabel("Remove \(key)")
                        }
                    }
                }
                HStack {
                    TextField("Parameter name", text: $name).frame(width: 155)
                    Picker("Type", selection: $type) {
                        ForEach(["Text", "Number", "Yes / No", "Object / list"], id: \.self) { Text($0) }
                    }.labelsHidden().frame(width: 118)
                    if type == "Yes / No" {
                        Picker("Value", selection: $value) {
                            Text("No").tag("false")
                            Text("Yes").tag("true")
                        }.labelsHidden()
                        .onAppear { if value != "true" { value = "false" } }
                    } else {
                        TextField("Value", text: $value, axis: .vertical).lineLimit(1...4)
                    }
                    Button(editing == nil ? "Add" : "Apply") {
                        guard let typed else { return }
                        var updated = entries
                        if let editing { updated[editing] = nil }
                        updated[key] = typed
                        save(updated)
                    }
                    .disabled(key.isEmpty || typed == nil || (entries[key] != nil && key != editing))
                    if !name.isEmpty || !value.isEmpty { Button("Cancel") { clear() } }
                }
                if !name.isEmpty || !value.isEmpty {
                    Text("Only saved parameters will be sent.").font(StudioTheme.captionFont).foregroundStyle(StudioTheme.textSecondary)
                }
            } else {
                Text("Use All tools to edit these custom inputs.").foregroundStyle(StudioTheme.textSecondary)
            }
        }
        .onChange(of: [name, value]) { _, _ in unfinished = !name.isEmpty || !value.isEmpty }
        .onDisappear { unfinished = false }
        .padding(12).background(StudioTheme.bgVoid, in: RoundedRectangle(cornerRadius: 8))
    }

    private func describe(_ value: Any) -> (String, String) {
        if let s = value as? String { return ("Text", s) }
        if let n = value as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? ("Yes / No", String(n.boolValue)) : ("Number", n.stringValue)
        }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) {
            return ("Object / list", String(decoding: data, as: UTF8.self))
        }
        return ("Text", "")
    }

    private func save(_ entries: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys]) else { return }
        text = String(decoding: data, as: UTF8.self)
        clear()
    }

    private func clear() {
        name = ""
        type = "Text"
        value = ""
        editing = nil
    }
}
