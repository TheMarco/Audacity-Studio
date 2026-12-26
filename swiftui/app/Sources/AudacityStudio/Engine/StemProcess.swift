import Foundation
import AppKit
import StemKit

struct StemLimits {
    // A standard four-stem pass can peak above 3 GiB even with a short
    // input. Leave at least half the machine for macOS and the editor.
    var bytes = min(ProcessInfo.processInfo.physicalMemory / 2, 8 << 30)
    var stall: TimeInterval = 120
    var timeout: TimeInterval = 7200
    var audioTool = false
    private(set) var lastChange: TimeInterval = 0
    private var lastSignal: UInt64?
    private var pressureSince: TimeInterval?

    mutating func observe(elapsed: TimeInterval, signal: UInt64, footprint: UInt64,
                          pressure: DispatchSource.MemoryPressureEvent) throws {
        if signal != lastSignal {
            lastSignal = signal
            lastChange = elapsed
        }
        if pressure.contains(.warning) {
            if pressureSince == nil { pressureSince = elapsed }
        } else {
            pressureSince = nil
        }
        if footprint > bytes || pressure.contains(.critical) || elapsed - (pressureSince ?? elapsed) >= 2 {
            throw StemFailure("Processing stopped to free memory. Close other apps or try a shorter clip.")
        }
        if elapsed - lastChange >= stall || elapsed >= timeout {
            throw StemFailure(audioTool ? "Processing stopped responding. Try a shorter selection." :
                                "The separator stopped responding. Try a shorter clip or a different model.")
        }
    }
}

private final class StemPressure: @unchecked Sendable {
    private let lock = NSLock()
    private var state: DispatchSource.MemoryPressureEvent = .normal
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                 queue: .global(qos: .userInitiated))
    init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            lock.withLock { self.state = self.source.data }
        }
        source.resume()
    }
    deinit { source.cancel() }
    var current: DispatchSource.MemoryPressureEvent { lock.withLock { state } }
}

enum StemProcess {
    static func helper() throws -> URL {
        let bundle = Bundle.main
        let executable = bundle.bundleURL.pathExtension == "app"
            ? bundle.bundleURL.appendingPathComponent("Contents/Helpers/StudioStemWorker")
            : URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("StudioStemWorker")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw StemFailure("Studio’s stem helper is missing. Rebuild or reinstall the app.")
        }
        return executable
    }

    // Physical footprint includes charged compressed memory. It is a better
    // signal than the virtual size of memory-mapped audio and GPU resources.
    static func footprint(_ pid: pid_t) -> UInt64 {
        var info = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &info) { buffer in
            buffer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return status == 0 ? info.ri_phys_footprint : 0
    }

    static func run(_ executable: URL, arguments: [String], job: StemJob, externalModel: URL? = nil,
                    limits: StemLimits = StemLimits(),
                    progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        try await launch(executable, arguments: arguments, directory: job.directory,
                         externalModel: externalModel, limits: limits) { _, fraction in
            progress(fraction)
        }
    }

    private struct Status: Decodable {
        var stage: String
        var fraction: Double
    }

    static func launch(_ executable: URL, arguments: [String], directory: URL, externalModel: URL? = nil,
                       audioCache: URL? = nil, limits: StemLimits = StemLimits(),
                       progress: @escaping @MainActor @Sendable (String, Double) -> Void) async throws {
        try Task.checkCancellation()
        let external = externalModel != nil
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = directory
        child.qualityOfService = .utility
        child.standardInput = FileHandle.nullDevice
        let log = directory.appendingPathComponent(audioCache == nil ? "separator.log" : "worker.log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        child.standardOutput = handle
        child.standardError = handle
        let audioPartial = audioCache?.appendingPathComponent(".studio-\(UUID().uuidString).partial")
        defer {
            if let audioPartial { try? FileManager.default.removeItem(at: audioPartial) }
        }
        if let audioCache {
            var env = ProcessInfo.processInfo.environment
            env["STUDIO_STEM_CACHE"] = audioCache.path
            env["STUDIO_MODEL_PARTIAL"] = audioPartial?.lastPathComponent
            child.environment = env
        } else if external {
            var env = ProcessInfo.processInfo.environment
            let bin = executable.deletingLastPathComponent().path
            env["PATH"] = bin + ":/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            env["OMP_NUM_THREADS"] = "2"
            env["PYTHONUNBUFFERED"] = "1"
            child.environment = env
        }
        let pressure = StemPressure()
        var guardrails = limits
        guardrails.audioTool = audioCache != nil
        let start = ProcessInfo.processInfo.systemUptime
        try child.run()
        let pid = child.processIdentifier
        defer {
            // The CLI writes model.<pid>.partial and renames it on success.
            // A forced stop prevents Python's normal cleanup from running.
            if let externalModel, child.terminationStatus != 0 {
                let partial = externalModel.appendingPathExtension("\(pid).partial")
                try? FileManager.default.removeItem(at: partial)
            }
        }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                               object: nil, queue: nil) { _ in
            if child.isRunning { kill(pid, SIGKILL) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var fraction = -1.0
        var lastStatus: Data?
        var sequence: UInt64 = 0
        let progressFile = directory.appendingPathComponent(audioCache == nil ? "progress" : "progress.json")
        do {
            while child.isRunning {
                try Task.checkCancellation()
                if audioCache != nil {
                    if let bytes = try? Data(contentsOf: progressFile), bytes != lastStatus,
                       let status = try? JSONDecoder().decode(Status.self, from: bytes) {
                        lastStatus = bytes
                        sequence &+= 1
                        await progress(status.stage, min(1, max(0, status.fraction)))
                    }
                } else if !external, let str = try? String(contentsOf: progressFile, encoding: .utf8),
                   let next = Double(str), next.isFinite, next > fraction {
                    fraction = min(next, 1)
                    await progress("", fraction)
                }
                let signal = external ? (try handle.offset()) : (audioCache == nil ? fraction.bitPattern : sequence)
                try guardrails.observe(elapsed: ProcessInfo.processInfo.systemUptime - start,
                                        signal: signal, footprint: footprint(pid), pressure: pressure.current)
                try await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            // Do not wait on a GPU kernel or a full pipe when the user cancels.
            if child.isRunning { kill(pid, SIGKILL) }
            child.waitUntilExit()
            throw error
        }
        try Task.checkCancellation()
        guard child.terminationStatus == 0 else {
            if !external, let reason = try? String(contentsOf: directory.appendingPathComponent("failure"), encoding: .utf8), !reason.isEmpty {
                throw StemFailure(reason)
            }
            if external {
                throw StemFailure("Audio Separator couldn’t finish. Check its model download, FFmpeg and available memory.")
            }
            throw StemFailure(audioCache == nil ? "The stem helper quit unexpectedly. Try a shorter clip or a different model." :
                                "The audio tool stopped. Try a shorter selection or another model.")
        }
    }
}
