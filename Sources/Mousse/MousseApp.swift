import SwiftUI

/// Process entry: CLI subcommands (`Mousse status`, `Mousse set ...`, `Mousse quit`) branch off
/// here and exit BEFORE AppKit/SwiftUI start — a CLI invocation never creates an event tap,
/// animator, or menu-bar scene. The running GUI instance stays the single owner of all engine
/// state; the CLI is a short-lived client that talks to it over the command socket.
@main
enum MousseEntry {
    static func main() {
        CLICommand.runIfRequested(CommandLine.arguments) // exits for CLI subcommands
        MousseApp.main()
    }
}

/// Mousse — a lean, single-process menu-bar mouse utility for Apple silicon / Intel and macOS 14+.
/// Original codebase (not derived from any other app). Pointer control uses a narrowly wrapped
/// IOHID service SPI; the rest of the app uses public macOS APIs.
struct MousseApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = ConfigStore.shared

    var body: some Scene {
        MenuBarExtra("Mousse", systemImage: "computermouse.fill") {
            MenuContent().environmentObject(store)
        }
        Settings {
            SettingsView().environmentObject(store)
        }
    }
}

/// App lifecycle: menu-bar accessory by default; switching to a regular app (Dock icon) only while
/// the Settings window is open — so the window behaves like a normal app window (minimize to Dock,
/// reopen from the Dock icon) without a permanently visible Dock presence. Also ensures
/// Accessibility and brings up the event-tap engine.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// The single app delegate, so views can reach app-level presentation (permission page) without
    /// threading a binding through every scene.
    static private(set) weak var shared: AppDelegate?

    /// Held for the app's lifetime: exempts the process from App Nap and timer coalescing. A napped
    /// (windowless, "idle-looking") agent gets its run-loop timers coalesced to ~1 s, so after an
    /// idle period the scroll animator's display link can lag a full second behind the first wheel
    /// tick — the wheel input is consumed but nothing moves until the nap lifts. Latency-critical is
    /// the right class for real-time input synthesis; allowing idle system sleep means this never
    /// keeps the Mac awake.
    private var noNapActivity: NSObjectProtocol?
    /// Owns the permission page; created lazily so a fully authorized launch never pays for a
    /// window it will not show.
    private var permissionGuide: PermissionGuideWindowController?
    /// Weak handle to SwiftUI's Settings window so closing it can be recognized by object identity
    /// even when SwiftUI overwrites `window.identifier` after view attachment (observed with
    /// macOS 14 SDK builds running on macOS 27).
    private weak var settingsWindow: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        // MenuBarExtra apps have no document windows. Keep the process alive while Control Center
        // reconnects a status-item scene, including after stale status-item cache recovery.
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = true
        ProcessInfo.processInfo.disableAutomaticTermination("Mousse owns a menu-bar status item")
        NSApp.setActivationPolicy(.accessory) // pure menu-bar app; Dock appears only with Settings
        noNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Real-time mouse input processing")

        presentPermissionGuideIfNeeded()
        DeviceTracker.shared.configure(enabled: ConfigStore.shared.config.enabled,
                                       hasProfiles: !ConfigStore.shared.config.deviceProfiles.isEmpty)
        EventTapEngine.shared.start(config: ConfigStore.shared.config)
        PointerSettingsController.shared.start(config: ConfigStore.shared.config)
        CommandServer.shared.start() // local CLI socket; owns no engine state, see CommandServer
        // A daily update check; the first one waits a few seconds so startup stays offline-silent.
        UpdateChecker.shared.startAutomaticChecks(
            enabled: ConfigStore.shared.config.automaticallyChecksForUpdates)
        // When the Settings window closes, drop the Dock presence again.
        NotificationCenter.default.addObserver(self, selector: #selector(settingsWindowClosed),
                                               name: NSWindow.willCloseNotification, object: nil)
    }

    func registerSettingsWindow(_ window: NSWindow) {
        settingsWindow = window
    }

    /// Drops the Dock icon once no managed window (Settings or the permission page) remains open
    /// or minimized. `closing` is excluded because `NSWindow.willCloseNotification` fires while
    /// the closing window still reports `isVisible == true`.
    func dropDockPresenceIfIdle(closing window: NSWindow? = nil) {
        let managed = [settingsWindow, permissionGuide?.window].compactMap { $0 }
        guard !SettingsWindowConfiguration.shouldKeepDockPresence(
            managedWindows: managed, closing: window)
        else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func settingsWindowClosed(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              SettingsWindowConfiguration.isSettingsWindow(window, registered: settingsWindow)
        else { return }
        dropDockPresenceIfIdle(closing: window)
    }

    /// First launch with a missing grant: open the permission page instead of firing the bare
    /// system prompts. The page asks for each grant in order, keeps polling while System Settings
    /// is in front, and reports readiness as soon as both land.
    private func presentPermissionGuideIfNeeded() {
        let access = PermissionAccess.current
        guard !access.allGranted else { return }
        // Show the page first. Firing the TCC prompt here would drag System Settings to the front
        // and bury the page behind it; the page requests the grant when the user actually asks.
        let guide = PermissionGuideWindowController()
        permissionGuide = guide
        guide.present(manual: false)
    }

    /// Menu entry point: always opens the page so a user can re-check or re-grant at any time.
    func showPermissionGuide() {
        let guide = permissionGuide ?? PermissionGuideWindowController()
        permissionGuide = guide
        guide.present(manual: true)
    }

    /// Clicking the Dock icon reopens the Settings window (this is not a document app and the
    /// window may have been closed or minimized). Restore the tracked Settings window directly so
    /// minimized and closed windows work on macOS 27, where `showSettingsWindow:` logs a
    /// `SettingsLink` fault and does nothing; before first open, trigger SwiftUI's `⌘,` menu item.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular) // the window needs a Dock presence to minimize into
        if let window = settingsWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        } else if let guideWindow = permissionGuide?.window, guideWindow.isVisible {
            guideWindow.makeKeyAndOrderFront(nil)
        } else if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
        } else if let item = SettingsWindowConfiguration.settingsMenuItem(in: NSApp.mainMenu),
                  let action = item.action {
            NSApp.sendAction(action, to: item.target, from: item)
        } else if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DeviceTracker.shared.shutdown()
        CommandServer.shared.stop() // unlink the socket before the process goes away
        PointerSettingsController.shared.stopAndRestore()
        // The config write is debounced; a change made in the last half second is still in flight.
        ConfigStore.shared.flushPendingSave()
    }
}
