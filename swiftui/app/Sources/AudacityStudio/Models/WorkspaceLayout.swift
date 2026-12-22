import Foundation

/// Only view preferences belong here. Never restore a selection, effect or
/// project-specific track identifier when loading a layout.
struct WorkspaceLayout: Codable, Equatable {
    var editor: EditorMode = .multitrack
    var sidebar: SidebarTab = .effects
    var dock: BottomDockTab = .mixer
    var sidebarVisible = true
    var dockVisible = true
    var spectral = false
    var master = false
    var sidebarWidth: CGFloat = 290
    var dockHeight: CGFloat?
    var trackHeight: CGFloat = 112
    var spectralSplit: CGFloat = 0.48

    // Optional additions keep layouts saved before the inspector was dockable readable.
    var inspectorVisible: Bool?
    var inspectorWidth: CGFloat?
    var viewOptions: ViewOptions?

    struct ViewOptions: Codable, Equatable {
        var follow: FollowMode
        var snap: Bool
        var division: SnapDivision
        var timeFormat: TimeDisplayFormat
        var frequencyScale: Int
        var fftSize: Int
        var colormap: Int
        var soloInspector: Bool
    }

    static func standard(_ preset: WorkspacePreset) -> Self {
        switch preset {
        case .multitrack: return Self()
        case .waveform: return Self(editor: .waveform, dockVisible: false, spectral: true)
        case .mastering: return Self(dock: .analysis, spectral: true, master: true)
        case .podcast: return Self(sidebar: .markers)
        }
    }

    /// At the minimum height reserve room for three audio lanes. An explicit
    /// resize overrides automatic sizing until the user resets the divider.
    static func dockHeight(for height: CGFloat, preferred: CGFloat?) -> CGFloat {
        min(380, max(210, preferred ?? min(264, height - 530)))
    }
}

enum WorkspaceAction: String {
    case create, rename, delete
}
