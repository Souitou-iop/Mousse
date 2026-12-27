import Foundation

/// How System Settings expects users to add an app to the privacy panes on a given macOS release.
///
/// - macOS 14–26: dragging an `.app` directly onto the Accessibility / Input Monitoring list works.
/// - macOS 27.0–27.2: Accessibility was rebranded to "Device Control and Data Access" and uses `+`.
/// - macOS 27.3+: Accessibility is reserved for assistive tech; mouse/window utilities live under
///   "System & App Protection Override" and direct drag-to-list is gone — users click `+`, then
///   pick from "Recently Requested" or "Choose App…" (where dragging or pasting a path still works).
enum PermissionGuidanceStyle: Equatable, Sendable {
    case dragToList
    case plusButtonDeviceControl
    case plusButtonOverride

    static var current: PermissionGuidanceStyle {
        resolve(for: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func resolve(for version: OperatingSystemVersion) -> PermissionGuidanceStyle {
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return .plusButtonOverride
        }
        if version.majorVersion == 27 {
            return .plusButtonDeviceControl
        }
        return .dragToList
    }

    var usesPlusButtonFlow: Bool { self != .dragToList }
}

/// The two TCC grants Mousse cannot work without. Both live under Privacy & Security, and either
/// can be missing on its own: Accessibility enables the event tap, Input Monitoring is what lets
/// the engine attribute events to a device.
enum MoussePermissionKind: String, CaseIterable, Sendable, Equatable {
    case accessibility
    case inputMonitoring

    /// Order matters: the event tap is the primary requirement, so it is asked for first.
    static let requiredOrder: [MoussePermissionKind] = [.accessibility, .inputMonitoring]

    var localizationKey: String {
        switch self {
        case .accessibility: return "general.accessibility"
        case .inputMonitoring: return "general.inputMonitoring"
        }
    }

    var purposeKey: String {
        switch self {
        case .accessibility: return "permissionGuide.accessibilityPurpose"
        case .inputMonitoring: return "permissionGuide.inputMonitoringPurpose"
        }
    }

    var systemImage: String {
        switch self {
        case .accessibility: return "accessibility"
        case .inputMonitoring: return "keyboard"
        }
    }

    /// The privacy pane to deep-link into System Settings.
    var settingsSection: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .inputMonitoring: return "Privacy_ListenEvent"
        }
    }

    /// Name of the list in System Settings, used by the helper instructions.
    var settingsListKey: String {
        settingsListKey(for: .current)
    }

    func settingsListKey(for style: PermissionGuidanceStyle) -> String {
        switch (self, style) {
        case (.accessibility, .plusButtonOverride):
            return "permissionGuide.pane.protectionOverride"
        case (.accessibility, .plusButtonDeviceControl):
            return "permissionGuide.pane.deviceControl"
        case (.accessibility, .dragToList):
            return "general.accessibility"
        case (.inputMonitoring, _):
            return "general.inputMonitoring"
        }
    }

    func helperInstructionKey(for style: PermissionGuidanceStyle) -> String {
        switch (self, style) {
        case (_, .dragToList):
            return "permissionGuide.dragInstruction"
        case (.accessibility, .plusButtonOverride):
            return "permissionGuide.plusInstruction.accessibilityOverride"
        case (.accessibility, .plusButtonDeviceControl):
            return "permissionGuide.plusInstruction.deviceControl"
        case (.inputMonitoring, _):
            return "permissionGuide.plusInstruction.inputMonitoring"
        }
    }

    /// Input Monitoring only prompts through the CoreGraphics request; Accessibility prompts
    /// through its own trust API.
    var currentStatus: Bool {
        switch self {
        case .accessibility: return AccessibilityPermission.isTrusted
        case .inputMonitoring: return InputMonitoringPermission.isTrusted
        }
    }

    @discardableResult
    func request() -> Bool {
        switch self {
        case .accessibility: return AccessibilityPermission.request()
        case .inputMonitoring: return InputMonitoringPermission.request()
        }
    }

    func openSettings() {
        switch self {
        case .accessibility: AccessibilityPermission.openSettings()
        case .inputMonitoring: InputMonitoringPermission.openSettings()
        }
    }
}

/// A snapshot of both grants, taken together so the page never shows a half-updated pair.
struct PermissionAccess: Equatable, Sendable {
    var accessibility: Bool
    var inputMonitoring: Bool

    static var current: PermissionAccess {
        PermissionAccess(accessibility: MoussePermissionKind.accessibility.currentStatus,
                         inputMonitoring: MoussePermissionKind.inputMonitoring.currentStatus)
    }

    func grants(_ kind: MoussePermissionKind) -> Bool {
        switch kind {
        case .accessibility: return accessibility
        case .inputMonitoring: return inputMonitoring
        }
    }

    var allGranted: Bool { accessibility && inputMonitoring }

    /// First grant still missing, in the order the page asks for them.
    var firstMissing: MoussePermissionKind? {
        MoussePermissionKind.requiredOrder.first { !grants($0) }
    }
}

/// Presentation state for the permission page. Pure so the sequencing is unit-tested without
/// touching TCC; the controller feeds it real snapshots.
struct PermissionGuideFlow: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case openSettings(MoussePermissionKind)
        case finish
    }

    private(set) var access: PermissionAccess
    /// Set while System Settings owns the screen for a specific grant. The page keeps polling, but
    /// it must not jump to "done" and close itself under the user mid-authorization.
    private(set) var awaitingReturnFrom: MoussePermissionKind?

    init(access: PermissionAccess) {
        self.access = access
    }

    /// Live refresh from polling or app activation. A grant that lands while System Settings is
    /// in front simply updates its row; the user still confirms with the continue button.
    mutating func refresh(_ access: PermissionAccess) {
        self.access = access
        if access.allGranted { awaitingReturnFrom = nil }
    }

    mutating func openedSettings(for kind: MoussePermissionKind) {
        guard !access.grants(kind) else { return }
        awaitingReturnFrom = kind
    }

    var isComplete: Bool { access.allGranted }

    /// What the single primary control should do right now.
    var primaryAction: Action {
        if let missing = access.firstMissing { return .openSettings(missing) }
        return .finish
    }

    /// Row-level hint: which grant the page is currently waiting on, if any.
    func isAwaiting(_ kind: MoussePermissionKind) -> Bool {
        awaitingReturnFrom == kind && !access.grants(kind)
    }
}
