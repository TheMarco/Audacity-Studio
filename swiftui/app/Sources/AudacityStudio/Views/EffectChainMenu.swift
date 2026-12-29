import SwiftUI

struct EffectChainMenu: View {
    @Bindable var store: StudioStore
    let target: Int64
    let empty: Bool
    @State private var saving = false
    @State private var name = ""
    @State private var failure: String?

    @ViewBuilder
    private func destination(_ chain: SavedRack) -> some View {
        let missing = chain.missing(in: store.effects)
        Text(chain.summary)
        if !chain.active { Text("Rack bypassed") }
        if !missing.isEmpty {
            ForEach(missing, id: \.self) { item in Text("Missing · \(item)") }
        } else {
            Button("Replace Rack") { store.applyChain(chain, to: target, append: false) }
            Button("Append to Rack") { store.applyChain(chain, to: target, append: true) }
        }
    }
    var body: some View {
        Menu {
            Button("Copy Rack") {
                if let rack = store.readRack(target) {
                    store.copiedRack = rack
                    store.statusMessage = "Copied \(rack.slots.count) inserts"
                }
            }.disabled(empty)
            if let copied = store.copiedRack {
                Menu("Paste Rack") { destination(copied) }
            }
            if let problem = store.chainLibrary.problem {
                Text(problem)
                Button("Reload Saved Chains") { store.chainLibrary.reload() }
            }
            Button("Save Chain…") { name = ""; failure = nil; saving = true }
                .disabled(empty || store.chainLibrary.problem != nil)
            if !store.savedChains.isEmpty { Divider() }
            ForEach(store.savedChains.keys.sorted(), id: \.self) { key in
                if let chain = store.savedChains[key] {
                    Menu(key) {
                        destination(chain)
                        Divider()
                        Button("Delete Saved Chain", role: .destructive) {
                            do { try store.storeChain(named: key, rack: nil) }
                            catch { store.errorMessage = error.localizedDescription }
                        }.disabled(store.chainLibrary.problem != nil)
                    }
                }
            }
        } label: { Image(systemName: "link") }
        .fixedSize().menuStyle(.borderlessButton).help("Copy, paste and save effect chains")
        .accessibilityLabel("Effect chains")
        .disabled(store.telemetry.hasRecordingTake)
        .sheet(isPresented: $saving) {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .leading, spacing: 14) {
                Text("Save Effect Chain").font(.title2.bold())
                TextField("Chain name", text: $name)
                Text("Saves insert order, settings and bypass states on this Mac.").foregroundStyle(.secondary)
                if let failure { Text(failure).foregroundStyle(.orange) }
                HStack {
                    Spacer()
                    Button("Cancel") { saving = false }.keyboardShortcut(.cancelAction)
                    Button(store.savedChains[key] == nil ? "Save" : "Replace Saved Chain") {
                        guard let chain = store.readRack(target) else {
                            failure = store.errorMessage ?? "Unable to read this rack."
                            return
                        }
                        do { try store.storeChain(named: key, rack: chain); saving = false }
                        catch { failure = error.localizedDescription }
                    }.disabled(key.isEmpty || key.count > 100 || store.telemetry.hasRecordingTake).keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width: 400)
        }
    }
}
