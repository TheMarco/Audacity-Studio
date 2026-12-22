import CryptoKit
import Foundation

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct UpdateRelease: Decodable {
    struct Asset: Decodable { let name: String }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    let body: String?

    static let releases = URL(string: "https://github.com/TheMarco/Audacity-SwiftUI/releases")!
    static let feed = URL(string: "https://api.github.com/repos/TheMarco/Audacity-SwiftUI/releases/latest")!

    static func number(_ version: String) -> [UInt32]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let components = parts.compactMap { UInt32($0) }
        guard components.count == 3, components.map(String.init).joined(separator: ".") == version else { return nil }
        return components
    }

    var version: String { String(tag_name.dropFirst()) }
    var filename: String { "Audacity-Studio-\(version)-macos-arm64.tar.gz" }
    var packageURL: URL { Self.releases.appending(path: "download/\(tag_name)/\(filename)") }
    var hasPackage: Bool {
        let names = Set(assets.map(\.name))
        return names.contains(filename) && names.contains(filename + ".update.json")
    }

    func isNewer(than current: String) throws -> Bool {
        guard !draft, !prerelease, tag_name.hasPrefix("v"),
              let next = Self.number(version), let installed = Self.number(current) else {
            throw UpdateError("This release isn’t a stable Mac version. Check the release page.")
        }
        return installed.lexicographicallyPrecedes(next)
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("Audacity-Studio/\(StudioVersion.current)", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw UpdateError("GitHub couldn’t provide the update. Please try again later.")
        }
    }

    static func metadata<T: Decodable>(_ type: T.Type, from url: URL, limit: Int,
                                       session: URLSession = .shared) async throws -> T {
        let (bytes, response) = try await session.bytes(for: request(url))
        defer { bytes.task.cancel() }
        try validate(response)
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw UpdateError("The update information is too large.") }
            data.append(byte)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func latest() async throws -> Self {
        try await metadata(Self.self, from: feed, limit: 1_048_576)
    }
}

struct UpdateManifest: Decodable {
    let size: Int64
    let sha256: String
    let signature: String

    func verify(filename: String, publicKey: String) throws {
        let message = "Audacity Studio update v1\n\(filename)\n\(size)\n\(sha256)\n"
        guard (1...1_073_741_824).contains(size), sha256.utf8.count == 64,
              sha256.allSatisfy(\.isHexDigit),
              let bytes = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes),
              let signed = Data(base64Encoded: signature),
              key.isValidSignature(signed, for: Data(message.utf8)) else {
            throw UpdateError("The update signature is invalid. Nothing was installed.")
        }
    }

    func verifyFile(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var remaining = size
        while let block = try file.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            remaining -= Int64(block.count)
            if remaining < 0 { break }
            hash.update(data: block)
        }
        guard remaining == 0, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw UpdateError("The download doesn’t match the signed package. Nothing was installed.")
        }
    }
}

// URLSession writes the package directly to disk. Never load an entire update
// into the editor's memory, even when it arrives during a recording.
private final class UpdateProgress: NSObject, URLSessionDownloadDelegate {
    let size: Int64
    let report: @Sendable (Int) -> Void

    init(size: Int64, report: @escaping @Sendable (Int) -> Void) {
        self.size = size
        self.report = report
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= size else { downloadTask.cancel(); return }
        if totalBytesWritten * 100 / size != (totalBytesWritten - bytesWritten) * 100 / size {
            report(Int(totalBytesWritten * 100 / size))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

extension UpdateRelease {
    func prepare(installed: URL, current: String, publicKey: String, session: URLSession = .shared,
                 progress: @escaping @Sendable (Int) -> Void) async throws -> PreparedUpdate {
        guard try isNewer(than: current), hasPackage else { throw UpdateError("No automatic update available.") }
        let manifest = try await Self.metadata(UpdateManifest.self,
                                               from: packageURL.appendingPathExtension("update.json"),
                                               limit: 4096, session: session)
        try manifest.verify(filename: filename, publicKey: publicKey)
        try Task.checkCancellation()
        let delegate = UpdateProgress(size: manifest.size, report: progress)
        let (file, response) = try await session.download(for: Self.request(packageURL), delegate: delegate)
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.validate(response)
        return try PreparedUpdate(release: self, manifest: manifest, publicKey: publicKey,
                                  archive: file, installed: installed, current: current)
    }
}
