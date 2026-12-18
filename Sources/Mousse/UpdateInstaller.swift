import Foundation

/// Installs a verified, downloaded update bundle over the running app and relaunches it.
///
/// The swap happens in the target bundle's own directory so both renames stay on one filesystem
/// and are atomic: the old bundle is kept as a hidden sibling backup until the relaunched process
/// is observed running. If the new build fails to start, a detached helper puts the backup back
/// and reopens it — the user is never left without a working app.
enum UpdateInstaller {

    struct Installation: Equatable {
        let targetURL: URL
        let backupURL: URL
    }

    enum InstallError: LocalizedError {
        case missingBundle(URL)
        case unreadableBundle(URL)
        case bundleIdentifierMismatch(expected: String, found: String?)
        case versionMismatch(expected: String, found: String?)
        case invalidSignature(String)
        case targetNotWritable(String)
        case stagingFailed(String)
        case backupFailed(String)
        case replaceFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingBundle(let url): return "downloaded bundle is missing at \(url.path)"
            case .unreadableBundle(let url): return "could not read bundle at \(url.path)"
            case .bundleIdentifierMismatch(let expected, let found):
                return "bundle identifier mismatch: expected \(expected), found \(found ?? "none")"
            case .versionMismatch(let expected, let found):
                return "version mismatch: expected \(expected), found \(found ?? "none")"
            case .invalidSignature(let detail):
                return "downloaded bundle failed signature verification: \(detail)"
            case .targetNotWritable(let path): return "app location is not writable: \(path)"
            case .stagingFailed(let detail): return "could not stage the update: \(detail)"
            case .backupFailed(let detail): return "could not move the current app aside: \(detail)"
            case .replaceFailed(let detail): return "could not put the new app in place: \(detail)"
            }
        }
    }

    /// Validates `downloadedBundle` against the running app, then atomically swaps it into
    /// `target`. Returns the backup location so the caller can roll back or schedule cleanup.
    @discardableResult
    static func install(downloadedBundle: URL,
                        over target: URL,
                        expectedVersion: String,
                        fileManager: FileManager = .default,
                        signatureVerifier: (URL) throws -> Void = verifySignature) throws -> Installation {
        let targetURL = target.standardizedFileURL
        let parent = targetURL.deletingLastPathComponent()

        guard fileManager.fileExists(atPath: downloadedBundle.path) else {
            throw InstallError.missingBundle(downloadedBundle)
        }
        guard let targetBundle = Bundle(url: targetURL), let targetID = targetBundle.bundleIdentifier else {
            throw InstallError.unreadableBundle(targetURL)
        }
        guard let newBundle = Bundle(url: downloadedBundle), let newID = newBundle.bundleIdentifier else {
            throw InstallError.unreadableBundle(downloadedBundle)
        }
        guard newID == targetID else {
            throw InstallError.bundleIdentifierMismatch(expected: targetID, found: newID)
        }
        let newVersion = newBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let newVersion, AppVersion(newVersion) == AppVersion(expectedVersion) else {
            throw InstallError.versionMismatch(expected: expectedVersion, found: newVersion)
        }
        try signatureVerifier(downloadedBundle)
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw InstallError.targetNotWritable(parent.path)
        }

        let stagingDir = parent.appendingPathComponent(".Mousse-update-\(UUID().uuidString)",
                                                       isDirectory: true)
        let stagedBundle = stagingDir.appendingPathComponent("Mousse.app", isDirectory: true)
        do {
            try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: false)
            try fileManager.copyItem(at: downloadedBundle, to: stagedBundle)
        } catch {
            try? fileManager.removeItem(at: stagingDir)
            throw InstallError.stagingFailed(error.localizedDescription)
        }

        let backup = parent.appendingPathComponent(".Mousse-backup-\(UUID().uuidString)",
                                                   isDirectory: true)
        do {
            try fileManager.moveItem(at: targetURL, to: backup)
        } catch {
            // The parent is writable but the bundle itself may be immutable or ACL-protected.
            try? fileManager.removeItem(at: stagingDir)
            throw InstallError.backupFailed(error.localizedDescription)
        }
        do {
            try fileManager.moveItem(at: stagedBundle, to: targetURL)
        } catch {
            _ = try? fileManager.moveItem(at: backup, to: targetURL)
            try? fileManager.removeItem(at: stagingDir)
            throw InstallError.replaceFailed(error.localizedDescription)
        }
        try? fileManager.removeItem(at: stagingDir)
        return Installation(targetURL: targetURL, backupURL: backup)
    }

    /// Puts the backup bundle back at the target path. Used when the relaunch helper could not be
    /// started at all, before the old process exits.
    static func rollback(_ installation: Installation, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: installation.targetURL)
        try? fileManager.moveItem(at: installation.backupURL, to: installation.targetURL)
    }

    /// Detached helper that waits for this process to exit, launches the new bundle, confirms it
    /// stayed running, and only then deletes the backup. If the new bundle never comes up, it
    /// restores the backup and reopens it.
    static func scheduleRelaunch(installation: Installation,
                                 oldPID: pid_t = ProcessInfo.processInfo.processIdentifier) throws {
        let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("mousse-relaunch-\(UUID().uuidString).sh")
        try Data(relaunchScript.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let executable = installation.targetURL
            .appendingPathComponent("Contents/MacOS/Mousse").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            installation.targetURL.path,
            installation.backupURL.path,
            executable,
            String(oldPID),
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// Verifies the bundle with the system `codesign` tool (ad-hoc signatures included).
    static func verifySignature(of bundle: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", bundle.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let detail = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw InstallError.invalidSignature(detail.isEmpty ? "codesign exited \(process.terminationStatus)" : detail)
        }
    }

    /// Shell script run detached after the current process exits. Arguments:
    /// $1 = target bundle path, $2 = backup bundle path, $3 = executable path, $4 = old pid.
    static let relaunchScript = """
    #!/bin/sh
    set -u
    target="$1"
    backup="$2"
    exe="$3"
    old_pid="$4"

    running() {
        # Match the executable path exactly (`comm`), so this script's own command line — which
        # contains "$exe" as an argument — can never be mistaken for the app.
        ps -axo comm= | awk -v exe="$exe" '$0 == exe { found = 1 } END { exit !found }'
    }

    # Wait for the old process to leave (up to 15 s), then launch the new bundle.
    i=0
    while kill -0 "$old_pid" 2>/dev/null; do
        [ "$i" -ge 75 ] && break
        sleep 0.2
        i=$((i + 1))
    done
    /usr/bin/open -n "$target"

    launched=0
    i=0
    while [ "$i" -lt 75 ]; do
        sleep 0.2
        if running; then
            launched=1
            break
        fi
        i=$((i + 1))
    done

    if [ "$launched" = "1" ]; then
        # Give the new process a moment to settle before declaring the update good.
        sleep 1
        if running; then
            rm -rf "$backup"
        else
            launched=0
        fi
    fi

    if [ "$launched" != "1" ]; then
        rm -rf "$target"
        mv "$backup" "$target"
        /usr/bin/open -n "$target"
    fi
    rm -f "$0"
    """
}
