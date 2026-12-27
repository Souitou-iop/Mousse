import XCTest
@testable import Mousse

final class AppVersionTests: XCTestCase {

    func testParsesTagPrefixAndTrailingZeros() {
        XCTAssertEqual(AppVersion("v0.31.0")?.components, [0, 31])
        XCTAssertEqual(AppVersion("0.31")?.components, [0, 31])
        XCTAssertEqual(AppVersion("  V1.2.3 ")?.components, [1, 2, 3])
        XCTAssertEqual(AppVersion("0.31.0")?.description, "0.31")
    }

    func testComparesNumericallyNotLexically() {
        // "0.9" > "0.10" lexically; the version must order by value.
        XCTAssertTrue(AppVersion("0.10")! > AppVersion("0.9")!)
        XCTAssertTrue(AppVersion("1.0")! > AppVersion("0.99.9")!)
        XCTAssertEqual(AppVersion("0.31.0"), AppVersion("0.31"))
        XCTAssertFalse(AppVersion("0.31")! > AppVersion("0.31.0")!)
    }

    func testRejectsNonVersions() {
        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("nightly"))
        XCTAssertNil(AppVersion("v"))
        XCTAssertNil(AppVersion("1.2.x"))
        XCTAssertNil(AppVersion("-1"))
    }

    func testPreReleaseSuffixIsIgnoredForTheNumericCore() {
        XCTAssertEqual(AppVersion("0.32.0-beta.1"), AppVersion("0.32.0"))
    }
}

final class ReleaseDecodingTests: XCTestCase {

    private func payload(tag: String = "v0.32.0",
                         draft: Bool = false,
                         prerelease: Bool = false,
                         assets: [(String, String)] = [
                            ("Mousse-arm64.zip", "https://example.com/arm64.zip"),
                            ("Mousse-x86_64.zip", "https://example.com/x86.zip"),
                            ("SHA256SUMS", "https://example.com/SHA256SUMS"),
                         ]) -> Data {
        let assetJSON = assets.map { #"{"name":"\#($0.0)","browser_download_url":"\#($0.1)"}"# }
            .joined(separator: ",")
        let json = """
        {"tag_name":"\(tag)","html_url":"https://github.com/Souitou-iop/Mousse/releases/tag/\(tag)",
         "body":"notes","draft":\(draft),"prerelease":\(prerelease),"assets":[\(assetJSON)]}
        """
        return Data(json.utf8)
    }

    func testDecodesStableReleaseAndPicksArchitecture() throws {
        let release = try UpdateChecker.decodeRelease(payload())
        XCTAssertEqual(release.version, "0.32.0")
        XCTAssertEqual(release.tag, "v0.32.0")
        XCTAssertEqual(release.notes, "notes")
        XCTAssertEqual(release.asset(for: .arm64)?.url.absoluteString, "https://example.com/arm64.zip")
        XCTAssertEqual(release.asset(for: .x86_64)?.url.absoluteString, "https://example.com/x86.zip")
        XCTAssertEqual(release.checksumAsset()?.name, "SHA256SUMS")
    }

    func testRejectsDraftAndPrerelease() {
        XCTAssertThrowsError(try UpdateChecker.decodeRelease(payload(draft: true)))
        XCTAssertThrowsError(try UpdateChecker.decodeRelease(payload(prerelease: true)))
    }

    func testRejectsUnreadableTag() {
        XCTAssertThrowsError(try UpdateChecker.decodeRelease(payload(tag: "nightly")))
    }

    func testMissingArchitectureAssetReturnsNil() throws {
        let release = try UpdateChecker.decodeRelease(payload(assets: [("Mousse-arm64.zip", "https://e/a.zip")]))
        XCTAssertNotNil(release.asset(for: .arm64))
        XCTAssertNil(release.asset(for: .x86_64))
        XCTAssertNil(release.checksumAsset())
    }
}

final class ChecksumManifestTests: XCTestCase {
    private let digest = String(repeating: "a", count: 64)

    func testParsesShasumOutput() {
        let text = "\(digest)  Mousse-arm64.zip\n\(String(repeating: "b", count: 64))  Mousse-x86_64.zip\n"
        let parsed = ChecksumManifest.parse(text)
        XCTAssertEqual(parsed["Mousse-arm64.zip"], digest)
        XCTAssertEqual(parsed["Mousse-x86_64.zip"], String(repeating: "b", count: 64))
    }

    func testParsesBinaryModeMarkerAndIgnoresJunk() {
        let text = "\(digest) *Mousse-arm64.zip\nnot-a-digest  other.zip\n\n"
        XCTAssertEqual(ChecksumManifest.parse(text)["Mousse-arm64.zip"], digest)
        XCTAssertNil(ChecksumManifest.parse(text)["other.zip"])
    }

    func testHashesKnownData() {
        // Well-known SHA-256 of "abc".
        XCTAssertEqual(ChecksumManifest.sha256(of: Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

@MainActor
final class UpdateCheckerTests: XCTestCase {

    private func releaseJSON(tag: String) -> Data {
        Data("""
        {"tag_name":"\(tag)","html_url":"https://github.com/Souitou-iop/Mousse/releases/tag/\(tag)",
         "body":"","draft":false,"prerelease":false,
         "assets":[{"name":"Mousse-arm64.zip","browser_download_url":"https://example.com/Mousse-arm64.zip"},
                   {"name":"Mousse-x86_64.zip","browser_download_url":"https://example.com/Mousse-x86_64.zip"},
                   {"name":"SHA256SUMS","browser_download_url":"https://example.com/SHA256SUMS"}]}
        """.utf8)
    }

    private func httpResponse(_ status: Int) -> URLResponse {
        HTTPURLResponse(url: URL(string: "https://api.github.com")!, statusCode: status,
                        httpVersion: nil, headerFields: nil)!
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "MousseTests.update.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testNewerReleaseIsReportedAsAvailable() async {
        let checker = UpdateChecker(currentVersion: "0.31.0", defaults: makeDefaults()) { _ in
            (self.releaseJSON(tag: "v0.32.0"), self.httpResponse(200))
        }
        let phase = await checker.check()
        guard case .available(let release) = phase else {
            return XCTFail("expected .available, got \(phase)")
        }
        XCTAssertEqual(release.version, "0.32.0")
        XCTAssertEqual(checker.phase, phase)
    }

    func testSameVersionIsUpToDate() async {
        let checker = UpdateChecker(currentVersion: "0.32.0", defaults: makeDefaults()) { _ in
            (self.releaseJSON(tag: "v0.32.0"), self.httpResponse(200))
        }
        guard case .upToDate(let current) = await checker.check() else {
            return XCTFail("expected .upToDate")
        }
        XCTAssertEqual(current, "0.32.0")
    }

    func testOlderPublishedReleaseIsNotAnUpdate() async {
        let checker = UpdateChecker(currentVersion: "0.33.0", defaults: makeDefaults()) { _ in
            (self.releaseJSON(tag: "v0.32.0"), self.httpResponse(200))
        }
        guard case .upToDate = await checker.check() else {
            return XCTFail("a downgrade must not be offered")
        }
    }

    func testHTTPFailureSurfacesAsFailedPhase() async {
        let checker = UpdateChecker(currentVersion: "0.31.0", defaults: makeDefaults()) { _ in
            (Data(), self.httpResponse(503))
        }
        guard case .failed(let reason) = await checker.check() else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(reason.contains("503"))
    }

    func testNetworkErrorSurfacesAsFailedPhase() async {
        struct Offline: Error {}
        let checker = UpdateChecker(currentVersion: "0.31.0", defaults: makeDefaults()) { _ in
            throw Offline()
        }
        guard case .failed = await checker.check() else {
            return XCTFail("expected .failed")
        }
    }

    func testConcurrentChecksShareOneRequest() async {
        let counter = RequestCounter()
        let checker = UpdateChecker(currentVersion: "0.31.0", defaults: makeDefaults()) { _ in
            await counter.increment()
            return (self.releaseJSON(tag: "v0.32.0"), self.httpResponse(200))
        }
        async let first = checker.check()
        async let second = checker.check()
        _ = await (first, second)
        let count = await counter.value
        XCTAssertEqual(count, 1, "an in-flight check must be reused, not duplicated")
    }

    func testAutomaticChecksDisabledClearsSchedule() {
        let checker = UpdateChecker(currentVersion: "0.31.0", defaults: makeDefaults())
        checker.startAutomaticChecks(enabled: true)
        checker.startAutomaticChecks(enabled: false)
        // Nothing observable to assert beyond "does not crash / no timer retains the checker";
        // the state transition is the contract here.
        XCTAssertEqual(checker.phase, .idle)
    }

    /// A failed check must not be remembered as "checked today", or a flaky network at launch
    /// would delay the next automatic attempt by 24 hours.
    func testFailureDoesNotRecordCheckTimestamp() async {
        let defaults = makeDefaults()
        struct Offline: Error {}
        let failing = UpdateChecker(currentVersion: "0.31.0", defaults: defaults) { _ in throw Offline() }
        guard case .failed = await failing.check() else { return XCTFail("expected .failed") }

        let counter = RequestCounter()
        let succeeding = UpdateChecker(currentVersion: "0.31.0", defaults: defaults) { _ in
            await counter.increment()
            return (self.releaseJSON(tag: "v0.31.0"), self.httpResponse(200))
        }
        guard case .upToDate = await succeeding.check() else { return XCTFail("expected .upToDate") }
        let requests = await counter.value
        XCTAssertEqual(requests, 1)
    }

    // MARK: Download + install pipeline (stubbed transport, real hashing + unpack)

    private func archiveBytes() throws -> Data {
        // A tiny real zip so `ditto -x -k` succeeds and produces Mousse.app.
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mousse-zip-\(UUID())", isDirectory: true)
        let bundle = root.appendingPathComponent("Mousse.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"),
                                                withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: bundle.appendingPathComponent("Contents/MacOS/Mousse"))
        try Data(bundleInfo(version: "0.31.0").utf8)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appendingPathComponent("archive.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", bundle.path, zip.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try Data(contentsOf: zip)
    }

    private func bundleInfo(version: String, bundleID: String = "com.mousse.app") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>\(bundleID)</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        </dict></plist>
        """
    }

    /// Builds a fake running app and an installed-bundle target in throwaway directories, and
    /// returns a checker whose install/relaunch/terminate steps are stubbed.
    private struct InstallHarness {
        let checker: UpdateChecker
        let downloads: URL
        let target: URL
        let terminateCount: Box<Int>
        let scheduled: Box<[UpdateInstaller.Installation]>
        let installCalls: Box<Int>
    }

    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private func installHarness(archive: Data,
                                manifest: String,
                                current: String = "0.30.0",
                                installShouldFail: Bool = false,
                                relaunchShouldFail: Bool = false) throws -> InstallHarness {
        let defaults = makeDefaults()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mousse-install-\(UUID())", isDirectory: true)
        let downloads = root.appendingPathComponent("downloads", isDirectory: true)
        let target = root.appendingPathComponent("Applications/Mousse.app", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("Contents/MacOS"),
                                                withIntermediateDirectories: true)
        try Data("old-binary".utf8).write(to: target.appendingPathComponent("Contents/MacOS/Mousse"))
        try Data(bundleInfo(version: current).utf8)
            .write(to: target.appendingPathComponent("Contents/Info.plist"))
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let terminateCount = Box(0)
        let scheduled = Box<[UpdateInstaller.Installation]>([])
        let installCalls = Box(0)
        let checker = UpdateChecker(currentVersion: current, defaults: defaults,
                                    downloadsDirectory: downloads, appBundleURL: target,
                                    installBundle: { downloaded, destination, version in
            installCalls.value += 1
            if installShouldFail { throw UpdateInstaller.InstallError.targetNotWritable(destination.path) }
            return try UpdateInstaller.install(downloadedBundle: downloaded, over: destination,
                                               expectedVersion: version,
                                               signatureVerifier: { _ in })
        },
                                    scheduleRelaunch: { installation in
            if relaunchShouldFail { throw CocoaError(.fileWriteUnknown) }
            scheduled.value.append(installation)
        },
                                    terminate: { terminateCount.value += 1 }) { request in
            let body: Data
            switch request.url?.lastPathComponent {
            case "SHA256SUMS": body = Data(manifest.utf8)
            case "Mousse-arm64.zip", "Mousse-x86_64.zip": body = archive
            default: body = self.releaseJSON(tag: "v0.31.0")
            }
            return (body, self.httpResponse(200))
        }
        return InstallHarness(checker: checker, downloads: downloads, target: target,
                              terminateCount: terminateCount, scheduled: scheduled,
                              installCalls: installCalls)
    }

    private func waitForDownload(_ checker: UpdateChecker) async throws -> UpdateChecker.DownloadState {
        for _ in 0..<200 {
            let state = checker.downloadState
            // `.restarting` is terminal here: the real app calls NSApp.terminate right after
            // scheduling the relaunch, so nothing will replace this state afterwards.
            if state != .downloading, state != .installing { return state }
            try await Task.sleep(for: .milliseconds(50))
        }
        return checker.downloadState
    }

    func testDownloadVerifiesChecksumAndInstallsAndRestarts() async throws {
        let archive = try archiveBytes()
        let name = UpdateArchitecture.current.archiveName
        let manifest = "\(ChecksumManifest.sha256(of: archive))  \(name)\n"
        let h = try installHarness(archive: archive, manifest: manifest)
        guard case .available(let release) = await h.checker.check() else { return XCTFail("no release") }
        h.checker.download(release)
        let state = try await waitForDownload(h.checker)
        XCTAssertEqual(state, .restarting)
        XCTAssertEqual(h.installCalls.value, 1)
        XCTAssertEqual(h.terminateCount.value, 1, "the old process must quit so the relaunch helper can swap")
        XCTAssertEqual(h.scheduled.value.count, 1)
        let installed = try XCTUnwrap(h.scheduled.value.first)
        XCTAssertEqual(installed.targetURL, h.target)
        XCTAssertEqual(try String(contentsOf: h.target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8),
                       "binary")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.backupURL.path),
                      "backup stays until the relaunched app is confirmed running")
    }

    func testDownloadFallsBackToSavedWhenInstallLocationIsReadOnly() async throws {
        let archive = try archiveBytes()
        let name = UpdateArchitecture.current.archiveName
        let manifest = "\(ChecksumManifest.sha256(of: archive))  \(name)\n"
        let h = try installHarness(archive: archive, manifest: manifest, installShouldFail: true)
        guard case .available(let release) = await h.checker.check() else { return XCTFail("no release") }
        h.checker.download(release)
        let state = try await waitForDownload(h.checker)
        guard case .saved(let bundle) = state else { return XCTFail("expected .saved, got \(state)") }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: bundle.appendingPathComponent("Contents/MacOS/Mousse").path))
        XCTAssertTrue(bundle.path.contains("mousse-install-"), bundle.path)
        XCTAssertEqual(h.terminateCount.value, 0)
        XCTAssertEqual(try String(contentsOf: h.target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8),
                       "old-binary")
    }

    func testDownloadRollsBackAndStaysAliveWhenRelaunchCannotBeScheduled() async throws {
        let archive = try archiveBytes()
        let name = UpdateArchitecture.current.archiveName
        let manifest = "\(ChecksumManifest.sha256(of: archive))  \(name)\n"
        let h = try installHarness(archive: archive, manifest: manifest, relaunchShouldFail: true)
        guard case .available(let release) = await h.checker.check() else { return XCTFail("no release") }
        h.checker.download(release)
        let state = try await waitForDownload(h.checker)
        guard case .failed = state else { return XCTFail("expected .failed, got \(state)") }
        XCTAssertEqual(h.terminateCount.value, 0, "a failed relaunch must not quit the running app")
        XCTAssertEqual(try String(contentsOf: h.target.appendingPathComponent("Contents/MacOS/Mousse"), encoding: .utf8),
                       "old-binary")
    }

    func testDownloadFailsWithoutInstallingWhenDownloadedBundleIsInvalid() async throws {
        let archive = try archiveBytes()
        let name = UpdateArchitecture.current.archiveName
        let manifest = "\(ChecksumManifest.sha256(of: archive))  \(name)\n"
        let h = try installHarness(archive: archive, manifest: manifest)
        // Force the installer to reject the bundle the way a bad signature would.
        let checker = UpdateChecker(currentVersion: "0.30.0", defaults: makeDefaults(),
                                    downloadsDirectory: h.downloads, appBundleURL: h.target,
                                    installBundle: { _, _, _ in
            throw UpdateInstaller.InstallError.invalidSignature("bad signature")
        },
                                    scheduleRelaunch: { _ in },
                                    terminate: { h.terminateCount.value += 1 }) { request in
            let body: Data
            switch request.url?.lastPathComponent {
            case "SHA256SUMS": body = Data(manifest.utf8)
            case "Mousse-arm64.zip", "Mousse-x86_64.zip": body = archive
            default: body = self.releaseJSON(tag: "v0.31.0")
            }
            return (body, self.httpResponse(200))
        }
        guard case .available(let release) = await checker.check() else { return XCTFail("no release") }
        checker.download(release)
        let state = try await waitForDownload(checker)
        guard case .failed(let reason) = state else { return XCTFail("expected .failed, got \(state)") }
        XCTAssertTrue(reason.contains("signature"), reason)
        XCTAssertEqual(h.terminateCount.value, 0)
    }

    func testDownloadRejectsTamperedArchive() async throws {
        let archive = try archiveBytes()
        let manifest = "\(String(repeating: "0", count: 64))  \(UpdateArchitecture.current.archiveName)\n"
        let h = try installHarness(archive: archive, manifest: manifest)
        guard case .available(let release) = await h.checker.check() else { return XCTFail("no release") }
        h.checker.download(release)
        let state = try await waitForDownload(h.checker)
        guard case .failed(let reason) = state else { return XCTFail("expected .failed, got \(state)") }
        XCTAssertTrue(reason.contains("checksum"), reason)
        XCTAssertEqual(h.installCalls.value, 0)
        XCTAssertEqual(h.terminateCount.value, 0)
    }

    func testDownloadFailsWhenManifestLacksTheArchive() async throws {
        let archive = try archiveBytes()
        let manifest = "\(String(repeating: "a", count: 64))  other.zip\n"
        let h = try installHarness(archive: archive, manifest: manifest)
        guard case .available(let release) = await h.checker.check() else { return XCTFail("no release") }
        h.checker.download(release)
        let state = try await waitForDownload(h.checker)
        guard case .failed(let reason) = state else { return XCTFail("expected .failed, got \(state)") }
        XCTAssertTrue(reason.contains("SHA256SUMS"), reason)
    }

    func testCheckManuallyAlwaysPresentsOutcome() async {
        var presented: [UpdateChecker.Phase] = []
        let upToDate = UpdateChecker(currentVersion: "0.35.0", defaults: makeDefaults()) { _ in
            (self.releaseJSON(tag: "v0.35.0"), self.httpResponse(200))
        }
        let phase = await upToDate.checkManually { presented.append($0) }
        XCTAssertEqual(phase, .upToDate(current: "0.35.0"))
        XCTAssertEqual(presented, [.upToDate(current: "0.35.0")])

        presented.removeAll()
        let failing = UpdateChecker(currentVersion: "0.35.0", defaults: makeDefaults()) { _ in
            (Data(), self.httpResponse(502))
        }
        let failPhase = await failing.checkManually { presented.append($0) }
        guard case .failed(let reason) = failPhase else { return XCTFail("expected .failed") }
        XCTAssertTrue(reason.contains("502"))
        XCTAssertEqual(presented, [failPhase])
    }

    func testAlertNotesPreviewCollapsesBlankLinesAndTruncates() {
        let input = "  Line 1  \n\n\n  Line 2 \n" + String(repeating: "a", count: 400)
        let preview = UpdateChecker.alertNotesPreview(input, limit: 40)
        XCTAssertTrue(preview.hasPrefix("Line 1\n\nLine 2\n"))
        XCTAssertTrue(preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(preview.count, 41)
        XCTAssertEqual(UpdateChecker.alertNotesPreview("   \n  "), "")
    }
}

private actor RequestCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}
