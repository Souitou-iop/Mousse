import Foundation
import Combine
import OSLog

enum ConfigPersistenceIssue: Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case corruptConfigRecovered(backupPath: String?)
}

/// Loads/saves `AppConfig` as JSON in Application Support and pushes changes to the engine.
/// `@MainActor` so SwiftUI can bind to it directly.
@MainActor
final class ConfigStore: ObservableObject {

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mousse.app",
        category: "Config")

    static let shared = ConfigStore()

    @Published var config: AppConfig {
        didSet {
            // `didSet` fires on every assignment, including one that changes nothing — and SwiftUI
            // bindings write identical values constantly (a slider re-asserting its current step,
            // MenuBarExtra re-asserting its insertion state). Without this guard each of those
            // costs a disk write plus a full engine reload, and any binding whose write is itself
            // triggered by the resulting republish spins into a feedback loop.
            guard config != oldValue else { return }
            // Engine first and unconditionally — this is the change the user feels. Only the disk
            // write is deferred: dragging one slider walks ~30 distinct values, and each atomic
            // write (encode, temp file, rename) is main-thread I/O nobody needs mid-drag.
            Localized.language = config.language
            DeviceTracker.shared.configure(enabled: config.enabled, hasProfiles: !config.deviceProfiles.isEmpty)
            EventTapEngine.shared.reload(config)
            PointerSettingsController.shared.reload(config)
            UpdateChecker.shared.startAutomaticChecks(enabled: config.automaticallyChecksForUpdates)
            scheduleSave()
        }
    }

    @Published private(set) var persistenceIssue: ConfigPersistenceIssue?
    @Published private(set) var saveIsBlocked = false

    private let fileURL: URL

    /// Non-nil exactly while a change is written-pending — `flushPendingSave()` keys off that.
    private var saveTask: Task<Void, Never>?
    /// Do not overwrite the only copy of a config that could not be read or backed up. The explicit
    /// Retry Save button is the user's confirmation to replace it with the current in-memory config.
    private var protectsUnreadableConfig = false {
        didSet { saveIsBlocked = protectsUnreadableConfig }
    }

    init(fileURL configURL: URL? = nil) {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = configURL?.deletingLastPathComponent()
            ?? support.appendingPathComponent(AppIdentity.dataDirectoryName, isDirectory: true)
        var initialIssue: ConfigPersistenceIssue?
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            initialIssue = .saveFailed(error.localizedDescription)
            Self.logger.error("Could not create config directory: \(error.localizedDescription, privacy: .private)")
        }
        fileURL = configURL ?? dir.appendingPathComponent("config.json")

        // One-time migration: the app was called SilkMouse (and QmouseFix before that) — adopt
        // the newest prior config so a rename doesn't silently reset anyone's settings.
        // (Copy, not move: harmless leftover.)
        if configURL == nil, !FileManager.default.fileExists(atPath: fileURL.path),
           let legacy = ["SilkMouse/config.json", "QmouseFix/config.json"]
               .map({ support.appendingPathComponent($0) })
               .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            try? FileManager.default.copyItem(at: legacy, to: fileURL)
        }

        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                do {
                    config = try JSONDecoder().decode(AppConfig.self, from: data)
                } catch {
                    let backupURL = Self.corruptBackupURL(for: fileURL)
                    let backupPath: String?
                    do {
                        try FileManager.default.copyItem(at: fileURL, to: backupURL)
                        backupPath = backupURL.path
                    } catch {
                        backupPath = nil
                        protectsUnreadableConfig = true
                        Self.logger.error(
                            "Could not back up corrupt config: \(error.localizedDescription, privacy: .private)")
                    }
                    config = AppConfig()
                    initialIssue = .corruptConfigRecovered(backupPath: backupPath)
                    Self.logger.error("Config could not be decoded; defaults loaded and backup attempted")
                }
            } catch {
                config = AppConfig()
                protectsUnreadableConfig = true
                initialIssue = .loadFailed(error.localizedDescription)
                Self.logger.error("Config could not be read: \(error.localizedDescription, privacy: .private)")
            }
        } else {
            config = AppConfig()
        }
        persistenceIssue = initialIssue
        saveIsBlocked = protectsUnreadableConfig
        Localized.language = config.language
    }

    /// Coalesce a burst of changes into a single write, half a second after it settles.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.save()
        }
    }

    /// Write a still-pending change out now. Called on quit: a setting the user changed in the last
    /// half second must not die with the process.
    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        save()
    }

    func retrySave() {
        saveTask?.cancel()
        saveTask = nil
        save(force: true)
    }

    func dismissPersistenceIssue() {
        guard !protectsUnreadableConfig else { return }
        persistenceIssue = nil
    }

    private func save(force: Bool = false) {
        guard force || !protectsUnreadableConfig else { return }
        do {
            let data = try JSONEncoder().encode(config)
            try data.write(to: fileURL, options: .atomic)
            protectsUnreadableConfig = false
            if case .saveFailed = persistenceIssue { persistenceIssue = nil }
            if case .loadFailed = persistenceIssue { persistenceIssue = nil }
            if case .corruptConfigRecovered = persistenceIssue { persistenceIssue = nil }
        } catch {
            persistenceIssue = .saveFailed(error.localizedDescription)
            Self.logger.error("Config save failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    static func corruptBackupURL(for url: URL, at date: Date = Date()) -> URL {
        let stamp = ISO8601DateFormatter().string(from: date)
            .replacingOccurrences(of: ":", with: "-")
        return url.deletingLastPathComponent()
            .appendingPathComponent("config-corrupt-\(stamp).json")
    }
}
