import XCTest
@testable import Mousse

/// Guards the atomic swap used by the in-app updater: identity/version checks, signature
/// verification, backup/restore on failure, and rollback of a partial install.
final class UpdateInstallerTests: XCTestCase {

    private func makeBundle(at url: URL, version: String, bundleID: String = "com.mousse.app",
                            binary: String = "binary") throws {
        let macos = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try Data(binary.utf8).write(to: macos.appendingPathComponent("Mousse"))
        let info = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>\(bundleID)</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        </dict></plist>
        """
        try Data(info.utf8).write(to: url.appendingPathComponent("Contents/Info.plist"))
    }

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mousse-installer-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testInstallSwapsBundleAndKeepsBackup() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        let downloaded = root.appendingPathComponent("Downloads/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0", binary: "old")
        try makeBundle(at: downloaded, version: "0.34.0", binary: "new")

        let installation = try UpdateInstaller.install(downloadedBundle: downloaded, over: target,
                                                       expectedVersion: "0.34.0",
                                                       signatureVerifier: { _ in })
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: installation.backupURL.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8), "old")
        XCTAssertEqual(installation.targetURL, target.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloaded.path), "download stays intact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.deletingLastPathComponent()
            .appendingPathComponent(".Mousse-update-\(UUID().uuidString)").path))
    }

    func testRejectsBundleIdentifierMismatch() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        let downloaded = root.appendingPathComponent("Downloads/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0")
        try makeBundle(at: downloaded, version: "0.34.0", bundleID: "com.evil.app")

        XCTAssertThrowsError(try UpdateInstaller.install(downloadedBundle: downloaded, over: target,
                                                         expectedVersion: "0.34.0",
                                                         signatureVerifier: { _ in })) { error in
            guard case UpdateInstaller.InstallError.bundleIdentifierMismatch = error else {
                return XCTFail("expected bundleIdentifierMismatch, got \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8), "binary")
    }

    func testRejectsVersionMismatch() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        let downloaded = root.appendingPathComponent("Downloads/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0")
        try makeBundle(at: downloaded, version: "0.35.0")

        XCTAssertThrowsError(try UpdateInstaller.install(downloadedBundle: downloaded, over: target,
                                                         expectedVersion: "0.34.0",
                                                         signatureVerifier: { _ in })) { error in
            guard case UpdateInstaller.InstallError.versionMismatch = error else {
                return XCTFail("expected versionMismatch, got \(error)")
            }
        }
    }

    func testRejectsInvalidSignature() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        let downloaded = root.appendingPathComponent("Downloads/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0")
        try makeBundle(at: downloaded, version: "0.34.0")

        XCTAssertThrowsError(try UpdateInstaller.install(downloadedBundle: downloaded, over: target,
                                                         expectedVersion: "0.34.0",
                                                         signatureVerifier: { _ in
            throw UpdateInstaller.InstallError.invalidSignature("bad")
        })) { error in
            guard case UpdateInstaller.InstallError.invalidSignature = error else {
                return XCTFail("expected invalidSignature, got \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8), "binary")
    }

    func testDefaultSignatureVerifierRejectsUnsignedBundle() throws {
        let root = try makeRoot()
        let unsigned = root.appendingPathComponent("Mousse.app", isDirectory: true)
        try makeBundle(at: unsigned, version: "0.34.0")

        XCTAssertThrowsError(try UpdateInstaller.verifySignature(of: unsigned))
    }

    func testRollbackRestoresBackup() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        let downloaded = root.appendingPathComponent("Downloads/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0", binary: "old")
        try makeBundle(at: downloaded, version: "0.34.0", binary: "new")

        let installation = try UpdateInstaller.install(downloadedBundle: downloaded, over: target,
                                                       expectedVersion: "0.34.0",
                                                       signatureVerifier: { _ in })
        UpdateInstaller.rollback(installation)

        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installation.backupURL.path))
    }

    func testMissingDownloadedBundleThrows() throws {
        let root = try makeRoot()
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        try makeBundle(at: target, version: "0.33.0")

        XCTAssertThrowsError(try UpdateInstaller.install(downloadedBundle: root.appendingPathComponent("nope.app"),
                                                         over: target, expectedVersion: "0.34.0",
                                                         signatureVerifier: { _ in })) { error in
            guard case UpdateInstaller.InstallError.missingBundle = error else {
                return XCTFail("expected missingBundle, got \(error)")
            }
        }
    }
}
