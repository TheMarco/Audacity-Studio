import CryptoKit
import XCTest
@testable import AudacityStudio

final class SoftwareUpdateTests: XCTestCase {
    private func release(_ tag: String, signed: Bool = true) -> UpdateRelease {
        let name = "Audacity-Studio-\(tag.dropFirst())-macos-arm64.tar.gz"
        return .init(tag_name: tag, draft: false, prerelease: false,
                     assets: (signed ? [name, name + ".update.json"] : [name]).map(UpdateRelease.Asset.init),
                     body: nil)
    }

    func testOnlyNewStableNativePackagesCanInstall() throws {
        XCTAssertTrue(try release("v4.0.10").isNewer(than: "4.0.9"))
        XCTAssertFalse(try release("v4.0.4").isNewer(than: "4.0.4"))
        XCTAssertFalse(try release("v3.9.9").isNewer(than: "4.0.4"))
        for tag in ["desktop-v8.1.0", "v5.1", "v4.9.1-beta", "v05.0.0", "v5.0.0.1", "v5.0.1/other"] {
            XCTAssertThrowsError(try release(tag).isNewer(than: "4.0.4"))
        }
        XCTAssertFalse(release("v5.0.0", signed: false).hasPackage)
        XCTAssertEqual(release("v4.0.4").packageURL.appendingPathExtension("update.json").absoluteString,
                       "https://github.com/TheMarco/Audacity-SwiftUI/releases/download/v4.0.4/Audacity-Studio-4.0.4-macos-arm64.tar.gz.update.json")
    }

    func testManifestBindsNameLengthAndPayload() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let name = release("v4.0.4").filename
        let hash = SHA256.hash(data: Data("sample".utf8)).map { String(format: "%02x", $0) }.joined()
        let message = "Audacity Studio update v1\n\(name)\n6\n\(hash)\n"
        let signature = try key.signature(for: Data(message.utf8)).base64EncodedString()
        let manifest = UpdateManifest(size: 6, sha256: hash, signature: signature)
        try manifest.verify(filename: name, publicKey: pub)
        XCTAssertThrowsError(try manifest.verify(filename: release("v4.0.5").filename, publicKey: pub))
        XCTAssertThrowsError(try UpdateManifest(size: 7, sha256: hash, signature: signature).verify(filename: name, publicKey: pub))
        try Data("sample".utf8).write(to: url)
        try manifest.verifyFile(url)
        for content in ["short", "tamper", "sample!"] {
            try Data(content.utf8).write(to: url)
            XCTAssertThrowsError(try manifest.verifyFile(url))
        }
    }

    @MainActor
    func testDailyScheduleAndPersistedPreferences() throws {
        let suite = "StudioUpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        XCTAssertTrue(SoftwareUpdates(defaults: defaults).isDue(at: now))
        defaults.set(now, forKey: "updates.lastCheck")
        let updates = SoftwareUpdates(defaults: defaults)
        XCTAssertFalse(updates.isDue(at: now.addingTimeInterval(86_399)))
        XCTAssertTrue(updates.isDue(at: now.addingTimeInterval(86_400)))
        updates.setCheck(false)
        updates.setInstall(false)
        let reopened = SoftwareUpdates(defaults: defaults)
        XCTAssertFalse(reopened.isDue(at: now.addingTimeInterval(172_800)))
        XCTAssertFalse(reopened.autoInstall)
    }

    func testMissingReplacementPreservesOriginal() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appending(path: "original")
        try Data("before".utf8).write(to: original)
        XCTAssertThrowsError(try PreparedUpdate.swap(dir.appending(path: "missing"), original))
        XCTAssertEqual(try Data(contentsOf: original), Data("before".utf8))
    }

    func testSignedMacUpgrade() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["STUDIO_REHEARSAL"] != nil, let previous = env["STUDIO_PREVIOUS_APP"],
              let version = env["STUDIO_TEST_VERSION"] else {
            throw XCTSkip("Requires an earlier Studio bundle and a signed, notarized update archive.")
        }
        let fm = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let key = try String(contentsOf: repo.appending(path: "desktop/src-tauri/update-key.pub"), encoding: .utf8)
        let candidate = release("v" + version)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LocalReleaseProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sandbox = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: sandbox) }
        let copy = sandbox.appending(path: "Audacity Studio.app")
        try fm.copyItem(at: URL(fileURLWithPath: previous), to: copy)
        func installedVersion() throws -> String {
            let plist = try Data(contentsOf: copy.appending(path: "Contents/Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            return try XCTUnwrap(info?["CFBundleShortVersionString"] as? String)
        }
        let current = try installedVersion()
        let pending = try await candidate.prepare(installed: copy, current: current, publicKey: key,
                                                  session: session) { _ in }
        XCTAssertEqual(try installedVersion(), current)
        try pending.install()
        XCTAssertEqual(try installedVersion(), version)
        XCTAssertThrowsError(try pending.install())
        XCTAssertEqual(try installedVersion(), version)
    }
}

// Serve only the two expected GitHub requests from the rehearsal directory.
// The editor's real downloader, verifier, staging and swap run unmodified.
private final class LocalReleaseProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let env = ProcessInfo.processInfo.environment
            let version = try XCTUnwrap(env["STUDIO_TEST_VERSION"])
            let filename = "Audacity-Studio-\(version)-macos-arm64.tar.gz"
            let expected = UpdateRelease.releases.appending(path: "download/v\(version)/\(filename)")
            let url = try XCTUnwrap(request.url)
            guard url == expected || url == expected.appendingPathExtension("update.json") else {
                throw URLError(.badURL)
            }
            let dir = URL(fileURLWithPath: try XCTUnwrap(env["STUDIO_REHEARSAL"]))
            let bytes = try Data(contentsOf: dir.appending(path: url.lastPathComponent))
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                        headerFields: ["Content-Length": String(bytes.count)]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
