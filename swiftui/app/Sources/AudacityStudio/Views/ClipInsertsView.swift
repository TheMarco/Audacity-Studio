import SwiftUI
import CAudacityEngine

struct ClipInsertChain: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case gain, peak, highpass, lowpass, notch
        var title: String {
            switch self {
            case .gain: return "Trim"
            case .peak: return "Parametric EQ"
            case .highpass: return "High-pass"
            case .lowpass: return "Low-pass"
            case .notch: return "Notch"
            }
        }
    }
    struct Slot: Codable, Equatable {
        var type: Kind
        var hz, q, db: Double
        var bypass = false
        init(_ kind: Kind) {
            type = kind
            hz = 0
            db = 0
            q = 1
            switch kind {
            case .peak: hz = 1000; db = 3
            case .highpass: hz = 80; q = sqrt(0.5)
            case .lowpass: hz = 12000; q = sqrt(0.5)
            case .notch: hz = 60; q = 12
            case .gain: break
            }
        }
    }
    var slots = [Slot]()
    var bypass = false

    var json: String? {
        if slots.isEmpty { return "" }
        return (try? JSONEncoder().encode(self)).map { String(decoding:$0,as:UTF8.self) }
    }
    static func decode(_ text: String) -> Self? {
        try? JSONDecoder().decode(Self.self,from:Data(text.utf8))
    }
}

struct ClipInsertsView: View {
    let store: StudioStore
    @State private var rack = ClipInsertChain()
    @State private var error = ""
    @State private var listening = false

    private func stop() {
        if listening { _ = au_transport_stop(); listening = false }
    }
    private func render(_ preview: Bool, dry: Bool = false) {
        stop()
        var chain = rack
        if dry { chain.bypass = true }
        guard let t = store.selectedTrack, let c = store.selectedClip, let value = chain.json else { return }
        let ok = au_clip_rack(t.id,c.id,value,preview)
        if !ok {
            store.reportLastErrorIf(false)
            error = store.errorMessage ?? "Couldn’t change clip effects."
        } else if preview {
            error = ""
            listening = true
        } else {
            store.refreshSnapshot()
            store.statusMessage = chain.slots.isEmpty ? "Removed clip effects" : "Updated clip effects"
            store.activeSheet = nil
        }
    }
    private func parameter(_ label: String, value: Binding<Double>, limit: ClosedRange<Double>, log: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(width:28,alignment:.leading).foregroundStyle(.secondary)
            if log {
                Slider(value:Binding(get:{log10(max(limit.lowerBound, value.wrappedValue))},
                                     set:{value.wrappedValue = min(limit.upperBound,max(limit.lowerBound,pow(10,$0)))}),
                       in:log10(limit.lowerBound)...log10(limit.upperBound))
            } else {
                Slider(value:value,in:limit)
            }
            TextField(label,text:Binding(get:{ value.wrappedValue.formatted(.number.precision(.fractionLength(0...3))) },set:{ text in
                if let x = try? Double(text,format:.number), limit.contains(x) { value.wrappedValue = x }
            })).labelsHidden().monospacedDigit().multilineTextAlignment(.trailing).frame(width:75)
        }
    }
    @ViewBuilder private func row(_ index: Int) -> some View {
        if rack.slots.indices.contains(index) {
            let slot = rack.slots[index]
            VStack(spacing:6) {
                HStack {
                    Button { rack.slots[index].bypass.toggle() } label: {
                        Image(systemName:"power").foregroundStyle(slot.bypass ? Color.secondary : .accentColor)
                    }.help(slot.bypass ? "Enable" : "Bypass")
                    Text(slot.type.title).font(.headline)
                    Spacer()
                    Button { rack.slots.swapAt(index,index-1) } label:{ Image(systemName:"chevron.up") }.disabled(index == 0)
                    Button { rack.slots.swapAt(index,index+1) } label:{ Image(systemName:"chevron.down") }.disabled(index+1 == rack.slots.count)
                    Button { rack.slots.remove(at:index) } label:{ Image(systemName:"trash") }
                }
                if slot.type != .gain {
                    parameter("Hz",value:$rack.slots[index].hz,limit:10...22000,log:true)
                    parameter("Q",value:$rack.slots[index].q,limit:0.1...30,log:true)
                }
                if slot.type == .peak || slot.type == .gain {
                    parameter("dB",value:$rack.slots[index].db,limit:(-36)...18)
                }
            }.padding(10).background(.quaternary,in:RoundedRectangle(cornerRadius:8))
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label("Clip Effects",systemImage:"slider.horizontal.3").font(.title2.bold())
                Spacer()
                Toggle("Bypass All",isOn:$rack.bypass).disabled(rack.slots.isEmpty)
            }
            Text("Clip gain → Clip effects → Track effects").foregroundStyle(.secondary)
            HStack {
                Menu("Add Effect") {
                    ForEach(ClipInsertChain.Kind.allCases,id:\.self) { kind in
                        Button(kind.title) { rack.slots.append(.init(kind)) }
                    }
                }.disabled(rack.slots.count >= 16).frame(width:145)
                Spacer()
                Button("Copy") { store.copiedClipRack = rack }.disabled(rack.slots.isEmpty)
                Button("Paste") { if let copy = store.copiedClipRack { rack = copy } }.disabled(store.copiedClipRack == nil)
                Button("Clear") { rack = .init() }.disabled(rack.slots.isEmpty)
            }
            if rack.slots.isEmpty {
                ContentUnavailableView("No clip effects",systemImage:"waveform",description:Text("Add a filter or trim. Other clips from the same source keep their own sound."))
                    .frame(height:200)
            } else {
                ScrollView {
                    VStack(spacing:8) { ForEach(rack.slots.indices,id:\.self) { i in row(i) } }
                }.frame(height:310)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Original") { render(true,dry:true) }
                Button("Preview") { render(true) }
                Button("Stop") { stop() }.disabled(!listening)
                Spacer()
                Button("Cancel") { store.activeSheet = nil }.keyboardShortcut(.cancelAction)
                Button("Apply") { render(false) }.keyboardShortcut(.defaultAction).disabled(store.selectedClip == nil)
            }
        }.padding(20).frame(width:500)
        .onAppear { if let saved = store.selectedClip?.clipRack, let value = ClipInsertChain.decode(saved) { rack = value } }
        .onChange(of:rack) { _,_ in stop() }
        .onDisappear { stop() }
    }
}
