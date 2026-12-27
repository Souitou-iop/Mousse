import ApplicationServices
import AppKit
import CoreGraphics

enum PrivacySettingsOpener {
    static let rootURL = URL(string: "x-apple.systempreferences:com.apple.preference.security")!

    static func paneURL(for section: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)") ?? rootURL
    }

    /// Deep-link into the requested Privacy & Security section; if macOS refuses the anchor
    /// (observed across recent Settings reorganizations), fall back to the Privacy & Security root.
    @discardableResult
    static func open(section: String,
                     opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        if opener(paneURL(for: section)) {
            return true
        }
        return opener(rootURL)
    }
}

/// Thin wrapper over the Accessibility (AX) trust API. A mouse event tap requires this permission.
enum AccessibilityPermission {

    /// Whether the app currently has Accessibility permission.
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Ask the system to prompt the user for permission (no-op if already granted).
    @discardableResult
    static func request() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Open System Settings directly to the Accessibility / System & App Protection Override pane.
    static func openSettings() {
        PrivacySettingsOpener.open(section: "Privacy_Accessibility")
    }
}

/// Input Monitoring is a separate TCC permission from Accessibility. Depending on the exact
/// event-tap mode and macOS release, a missing grant can look identical to a dead event tap, so it
/// is surfaced independently in Settings and Diagnostics.
enum InputMonitoringPermission {
    static var isTrusted: Bool { CGPreflightListenEventAccess() }

    @discardableResult
    static func request() -> Bool {
        CGRequestListenEventAccess()
    }

    static func openSettings() {
        PrivacySettingsOpener.open(section: "Privacy_ListenEvent")
    }
}

enum MoussePermissionGate {
    static var isGranted: Bool {
        AccessibilityPermission.isTrusted && InputMonitoringPermission.isTrusted
    }
}
