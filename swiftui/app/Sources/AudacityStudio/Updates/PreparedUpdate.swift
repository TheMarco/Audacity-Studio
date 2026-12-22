import Darwin
import Foundation

/// Owns a private staging directory on the installed app's filesystem.
/// Dropping the object discards the staged update or, after a swap, the old copy.
final class PreparedUpdate {
    static let bundleID = "org.audacityteam.audacity-studio"
    let version: String
    private let installed: URL
    private let current: String
    private let identity: (dev_t, ino_t)
    private let directory: URL
    private var staged: URL { directory.appending(path: "Audacity Studio.app") }

    static func canInstall(_ bundle: Bundle) -> Bool {
        #if arch(arm64)
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        return bundle.bundleIdentifier == bundleID && url.pathExtension == "app"
            && !url.path.hasPrefix("/Volumes/") && !url.pathComponents.contains("AppTranslocation")
            && FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
            && FileManager.default.isWritableFile(atPath: url.path)
            && bundle.url(forResource: "update-key", withExtension: "pub") != nil
        #else
        return false
        #endif
    }

    init(release: UpdateRelease, manifest: UpdateManifest, publicKey: String,
         archive: URL, installed: URL, current: String) throws {
        guard try release.isNewer(than: current), release.hasPackage else {
            throw UpdateError("There’s no newer signed package to install.")
        }
        self.installed = installed
        self.current = current
        self.version = release.version
        identity = try Self.appIdentity(installed, version: current)
        try manifest.verify(filename: release.filename, publicKey: publicKey)
        try manifest.verifyFile(archive)
        let manager = FileManager.default
        directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: installed, create: true)
        do {
            try Task.checkCancellation()
            try Self.run("/usr/bin/tar", ["-xzf", archive.path, "-C", directory.path],
                         failure: "Couldn’t unpack the update.")
            try Task.checkCancellation()
            try validateStagedApp()
            try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", staged.path],
                         failure: "macOS declined this update. The current app is unchanged.")
            try Task.checkCancellation()
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func run(_ executable: String, _ arguments: [String], failure: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError(failure) }
    }

    // Read the plist from disk. Bundle(url:) can cache the pre-swap version.
    private static func appIdentity(_ url: URL, version: String) throws -> (dev_t, ino_t) {
        var infoStat = stat()
        let data = try Data(contentsOf: url.appending(path: "Contents/Info.plist"))
        guard lstat(url.path, &infoStat) == 0, (infoStat.st_mode & S_IFMT) == S_IFDIR,
              let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleShortVersionString"] as? String == version,
              info["CFBundleExecutable"] as? String == "AudacityStudio",
              FileManager.default.isExecutableFile(atPath: url.appending(path: "Contents/MacOS/AudacityStudio").path),
              let minimum = info["LSMinimumSystemVersion"] as? String else {
            throw UpdateError("The app’s identity or version has changed. Please check again.")
        }
        let parts = minimum.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard (1...3).contains(parts.count), numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }),
              ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: numbers[0], minorVersion: numbers.count > 1 ? numbers[1] : 0,
                                       patchVersion: numbers.count > 2 ? numbers[2] : 0)) else {
            throw UpdateError("This version requires macOS \(minimum) or later.")
        }
        return (infoStat.st_dev, infoStat.st_ino)
    }

    private func validateStagedApp() throws {
        _ = try Self.appIdentity(staged, version: version)
        let requirement = "anchor apple generic and identifier \"\(Self.bundleID)\" and certificate leaf[subject.OU] = \"3ML6V62AF5\""
        try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement, staged.path],
                     failure: "The update failed Apple code signature verification.")
    }

    func install() throws {
        guard try Self.appIdentity(installed, version: current) == identity else {
            throw UpdateError("The installed application changed while the update was pending.")
        }
        try validateStagedApp()
        try Self.swap(staged, installed)
    }

    static func swap(_ staged: URL, _ installed: URL) throws {
        // One atomic exchange. A failed operation leaves the original in place.
        guard renamex_np(staged.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
