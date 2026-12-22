import AppKit
import SwiftUI

@MainActor
final class SoftwareUpdates: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, current, available, downloading(Int), ready, failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: UpdateRelease?
    @Published private(set) var autoCheck: Bool
    @Published private(set) var autoInstall: Bool
    @Published private(set) var skipped: String
    @Published private(set) var lastCheck: Date?
    private let defaults: UserDefaults
    private var timer: Timer?
    private var panel: NSPanel?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var automaticJob = false
    private var ready: PreparedUpdate?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["updates.check": true, "updates.install": true])
        autoCheck = defaults.bool(forKey: "updates.check")
        autoInstall = defaults.bool(forKey: "updates.install")
        skipped = defaults.string(forKey: "updates.skipped") ?? ""
        lastCheck = defaults.object(forKey: "updates.lastCheck") as? Date
    }

    var canInstall: Bool { release?.hasPackage == true && PreparedUpdate.canInstall(.main) }
    var previouslyFailed: Bool {
        guard let release else { return false }
        return defaults.string(forKey: "updates.failed") == release.version
    }
    var menuLabel: String {
        switch phase {
        case .ready: return "Update Ready to Install…"
        case .available where release?.version != skipped: return "Update Available…"
        case .downloading: return "Downloading Update…"
        default: return "Check for Updates…"
        }
    }

    func setCheck(_ value: Bool) {
        defaults.set(value, forKey: "updates.check")
        autoCheck = value
        if !value && automaticJob { cancel() }
    }

    func setInstall(_ value: Bool) {
        defaults.set(value, forKey: "updates.install")
        autoInstall = value
        if !value && automaticJob { cancel() }
    }

    private func skip(_ version: String) {
        skipped = version
        defaults.set(version, forKey: "updates.skipped")
    }

    func skipVersion() {
        guard phase == .available, let release else { return }
        skip(release.version)
    }

    func isDue(at date: Date) -> Bool {
        guard autoCheck else { return false }
        guard let lastCheck else { return true }
        let elapsed = date.timeIntervalSince(lastCheck)
        return elapsed < 0 || elapsed >= 86_400
    }

    func start() {
        guard timer == nil, Bundle.main.bundleIdentifier == PreparedUpdate.bundleID else { return }
        let clock = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check(automatic: true) }
        }
        clock.tolerance = 120
        timer = clock
        check(automatic: true)
    }

    func check(automatic: Bool = false) {
        guard task == nil, ready == nil, !automatic || isDue(at: Date()) else { return }
        generation += 1
        automaticJob = automatic
        phase = .checking
        release = nil
        task = Task { [generation] in
            do {
                let result = try await UpdateRelease.latest()
                guard self.generation == generation else { return }
                let newer = try result.isNewer(than: StudioVersion.current)
                let now = Date()
                defaults.set(now, forKey: "updates.lastCheck")
                lastCheck = now
                task = nil
                automaticJob = false
                release = newer ? result : nil
                phase = newer ? .available : .current
                if automatic && newer && autoCheck && autoInstall && canInstall
                    && skipped != result.version && !previouslyFailed {
                    download(automatic: true)
                }
            } catch {
                fail(error, generation: generation)
            }
        }
    }

    func download(automatic: Bool = false) {
        guard let release, canInstall, task == nil, ready == nil,
              let key = Bundle.main.url(forResource: "update-key", withExtension: "pub") else { return }
        if skipped == release.version {
            guard !automatic else { return }
            skip("")
        }
        generation += 1
        automaticJob = automatic
        phase = .downloading(0)
        task = Task { [generation] in
            do {
                let pending = try await release.prepare(
                    installed: Bundle.main.bundleURL.resolvingSymlinksInPath(), current: StudioVersion.current,
                    publicKey: String(contentsOf: key, encoding: .utf8)
                ) { [weak self = self] value in
                    Task { @MainActor in
                        guard let self, generation == self.generation,
                              case .downloading(let previous) = self.phase, value > previous else { return }
                        self.phase = .downloading(value)
                    }
                }
                guard self.generation == generation else { return }
                task = nil
                ready = pending
                phase = .ready
            } catch {
                fail(error, generation: generation)
            }
        }
    }

    private func fail(_ error: Error, generation: Int) {
        guard generation == self.generation else { return }
        task = nil
        automaticJob = false
        phase = .failed(error.localizedDescription)
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        automaticJob = false
        ready = nil
        phase = release == nil ? .idle : .available
    }

    // Called exclusively from applicationWillTerminate, after Studio's normal
    // save/discard decision and engine shutdown. Checking never initiates quit.
    func installWhenQuitting() {
        timer?.invalidate()
        defer { cancel() }
        guard let ready, ready.version != skipped,
              !automaticJob || (autoCheck && autoInstall),
              PreparedUpdate.canInstall(.main) else { return }
        defaults.set(ready.version, forKey: "updates.failed")
        do {
            try ready.install()
            defaults.removeObject(forKey: "updates.failed")
        } catch {
            NSLog("Studio update was not installed: %@", error.localizedDescription)
        }
    }

    func show() {
        if panel == nil {
            let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable],
                                 backing: .buffered, defer: false)
            window.title = "Software Update"
            window.isReleasedWhenClosed = false
            let controller = NSHostingController(rootView: SoftwareUpdateView(updates: self))
            controller.sizingOptions = [.preferredContentSize, .minSize, .maxSize]
            window.contentViewController = controller
            window.setContentSize(controller.view.fittingSize)
            window.center()
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
        if case .failed = phase { return }
        check()
    }
}

private struct SoftwareUpdateView: View {
    @ObservedObject var updates: SoftwareUpdates
    private var version: String { updates.release?.version ?? "" }

    private var title: String {
        switch updates.phase {
        case .idle: return "Audacity Studio"
        case .checking: return "Checking for updates…"
        case .current: return "Audacity Studio is up to date"
        case .available: return "Audacity Studio \(version) is available"
        case .downloading(let percent): return percent == 100 ? "Verifying update…" : "Downloading \(version)…"
        case .ready: return "Version \(version) is ready"
        case .failed: return "Update couldn’t finish"
        }
    }

    private var detail: String {
        switch updates.phase {
        case .available where !updates.canInstall:
            return "This update requires a manual download. Open Releases for the Mac installer."
        case .available where updates.previouslyFailed:
            return "The previous installation didn’t finish. You can retry or download the installer."
        case .available where version == updates.skipped:
            return "Automatic installation is paused for this version."
        case .ready:
            return "Keep working. The update installs when you quit and takes effect the next time you open Studio."
        case .failed(let message): return message
        default: return "Installed version \(StudioVersion.current)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.title3.weight(.semibold))
                    Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if case .checking = updates.phase { ProgressView().progressViewStyle(.linear) }
            if case .downloading(let percent) = updates.phase {
                ProgressView(value: Double(percent), total: 100).accessibilityLabel("Update download")
            }
            if updates.phase == .available, let notes = updates.release?.body, !notes.isEmpty {
                ScrollView { Text(verbatim: String(notes.prefix(4000))).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 112).padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Check for updates daily", isOn: Binding(get: { updates.autoCheck }, set: updates.setCheck))
                Toggle("Download and install updates when I quit",
                       isOn: Binding(get: { updates.autoInstall }, set: updates.setInstall))
                    .disabled(!updates.autoCheck)
                if let date = updates.lastCheck {
                    Text("Last checked \(date.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary).font(.caption)
                }
            }
            HStack {
                Link("Releases", destination: UpdateRelease.releases)
                Spacer()
                switch updates.phase {
                case .checking, .downloading, .ready:
                    Button(updates.phase == .checking ? "Cancel" : "Cancel Update") { updates.cancel() }
                    if updates.phase == .ready {
                        Button("Quit and Install") { NSApp.terminate(nil) }.buttonStyle(.borderedProminent)
                    }
                case .available:
                    if version != updates.skipped {
                        Button("Skip This Version") { updates.skipVersion() }
                    }
                    if updates.canInstall {
                        Button("Install on Quit") { updates.download() }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Download…") { NSWorkspace.shared.open(UpdateRelease.releases) }
                    }
                default:
                    Button("Check Again") { updates.check() }
                }
            }
        }.padding(22).frame(width: 462).fixedSize(horizontal: false, vertical: true)
    }
}
