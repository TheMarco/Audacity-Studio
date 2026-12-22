import SwiftUI

/// Scrollable tracks have their own focus lifetime. A disappearing control
/// must not clear a newer control's focus or keep swallowing timeline keys.
@MainActor
enum StudioAdjustmentFocus {
    static var current: UUID?
}

struct StudioAdjustment: ViewModifier {
    let name: String
    let display: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let reset: Double
    var set: (Double) -> Void

    @FocusState private var focused: Bool
    @State private var id = UUID()

    private func commit(_ requested: Double) {
        let result = min(range.upperBound, max(range.lowerBound, requested))
        if result != value { set(result) }
    }

    func body(content: Content) -> some View {
        content
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(StudioTheme.auditionBlue, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: focused) { _, active in
                if active { StudioAdjustmentFocus.current = id }
                else if StudioAdjustmentFocus.current == id { StudioAdjustmentFocus.current = nil }
            }
            .onDisappear {
                if StudioAdjustmentFocus.current == id { StudioAdjustmentFocus.current = nil }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return, .escape]) { event in
                guard event.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                switch event.key {
                case .return: commit(reset)
                case .escape: focused = false
                case .upArrow, .rightArrow: commit(value + step)
                default: commit(value - step)
                }
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(display)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: commit(value + step)
                case .decrement: commit(value - step)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "Reset") { commit(reset) }
    }
}

func studioPanDescription(_ value: Double) -> String {
    let magnitude = Int((abs(value) * 100).rounded())
    return magnitude == 0 ? "Center" : "\(magnitude)% \(value < 0 ? "left" : "right")"
}
