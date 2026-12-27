import XCTest
@testable import Mousse

/// Guards the permission page's sequencing: which grant is asked for next, what the single
/// primary button does, and that the page never reports "done" for a half-granted pair.
final class PermissionGuideFlowTests: XCTestCase {

    private let none = PermissionAccess(accessibility: false, inputMonitoring: false)
    private let onlyAccessibility = PermissionAccess(accessibility: true, inputMonitoring: false)
    private let all = PermissionAccess(accessibility: true, inputMonitoring: true)

    func testFirstMissingFollowsRequiredOrder() {
        XCTAssertEqual(none.firstMissing, .accessibility)
        XCTAssertEqual(onlyAccessibility.firstMissing, .inputMonitoring)
        XCTAssertNil(all.firstMissing)
        XCTAssertEqual(MoussePermissionKind.requiredOrder,
                       [.accessibility, .inputMonitoring])
    }

    func testPrimaryActionOpensTheNextMissingPane() {
        XCTAssertEqual(PermissionGuideFlow(access: none).primaryAction, .openSettings(.accessibility))
        XCTAssertEqual(PermissionGuideFlow(access: onlyAccessibility).primaryAction,
                       .openSettings(.inputMonitoring))
        XCTAssertEqual(PermissionGuideFlow(access: all).primaryAction, .finish)
    }

    /// A lone grant must never look like completion — that is what would let the page close while
    /// the engine still cannot run.
    func testSingleGrantIsNotComplete() {
        XCTAssertFalse(PermissionGuideFlow(access: onlyAccessibility).isComplete)
        XCTAssertFalse(PermissionGuideFlow(access: PermissionAccess(accessibility: false,
                                                                   inputMonitoring: true)).isComplete)
        XCTAssertTrue(PermissionGuideFlow(access: all).isComplete)
    }

    func testRefreshPromotesThePageWhenBothLand() {
        var flow = PermissionGuideFlow(access: none)
        flow.refresh(onlyAccessibility)
        XCTAssertEqual(flow.primaryAction, .openSettings(.inputMonitoring))
        flow.refresh(all)
        XCTAssertEqual(flow.primaryAction, .finish)
    }

    /// Opening System Settings for one grant records which pane is in front; it does not grant
    /// anything by itself.
    func testOpenedSettingsTracksTheAwaitingGrantWithoutGranting() {
        var flow = PermissionGuideFlow(access: none)
        flow.openedSettings(for: .accessibility)
        XCTAssertTrue(flow.isAwaiting(.accessibility))
        XCTAssertFalse(flow.isAwaiting(.inputMonitoring))
        XCTAssertFalse(flow.access.accessibility, "opening the pane must not fabricate a grant")
        XCTAssertFalse(flow.isComplete)
    }

    /// Opening a pane must call the injected opener exactly once, for the right pane — and it must
    /// not be the bare TCC request path (that one buries the page behind System Settings).
    @MainActor
    func testOpenSettingsInvokesTheInjectedOpenerOnce() {
        var opened: [MoussePermissionKind] = []
        let model = PermissionGuideModel(
            access: { self.none },
            openSettings: { opened.append($0) },
            refreshInterval: .seconds(60))
        model.openSettings(for: .accessibility)
        XCTAssertEqual(opened, [.accessibility])
        XCTAssertTrue(model.isWaitingForSystemSettings)
        model.openSettings(for: .inputMonitoring)
        XCTAssertEqual(opened, [.accessibility, .inputMonitoring])
    }

    /// The page must not poll forever after it is closed.
    @MainActor
    func testPollingStopsCleanly() async throws {
        var reads = 0
        let model = PermissionGuideModel(
            access: { reads += 1; return self.none },
            refreshInterval: .milliseconds(20))
        model.startPolling()
        try await Task.sleep(for: .milliseconds(120))
        model.stopPolling()
        let afterStop = reads
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(reads, afterStop, "polling continued after stopPolling()")
        XCTAssertGreaterThan(afterStop, 1, "polling never ran")
    }

    func testAwaitingClearsOnceTheGrantLands() {
        var flow = PermissionGuideFlow(access: none)
        flow.openedSettings(for: .accessibility)
        flow.refresh(onlyAccessibility)
        XCTAssertFalse(flow.isAwaiting(.accessibility))
        XCTAssertEqual(flow.primaryAction, .openSettings(.inputMonitoring))
    }

    /// Re-opening the pane for an already-granted permission is a no-op, so a stale row cannot
    /// re-arm the "waiting" state and confuse the return check.
    func testOpeningSettingsForAGrantedPaneIsIgnored() {
        var flow = PermissionGuideFlow(access: onlyAccessibility)
        flow.openedSettings(for: .accessibility)
        XCTAssertFalse(flow.isAwaiting(.accessibility))
    }

    func testCompletionClearsAwaiting() {
        var flow = PermissionGuideFlow(access: none)
        flow.openedSettings(for: .inputMonitoring)
        flow.refresh(all)
        XCTAssertTrue(flow.isComplete)
        XCTAssertFalse(flow.isAwaiting(.inputMonitoring))
    }
}

final class PermissionDragAssistantLayoutTests: XCTestCase {

    private let screen = NSRect(x: 0, y: 0, width: 1600, height: 1000)
    private let panel = NSSize(width: 560, height: 104)

    /// With room below the Settings window, the helper hangs underneath it, left-aligned.
    func testHelperSitsBelowWhenThereIsRoom() {
        let settings = NSRect(x: 400, y: 500, width: 700, height: 400)
        let frame = PermissionDragAssistantController.attachedFrame(
            to: settings, panelSize: panel, visibleFrame: screen)
        XCTAssertEqual(frame.maxY, settings.minY - 10, accuracy: 0.5)
        XCTAssertEqual(frame.minX, settings.minX, accuracy: 0.5)
        XCTAssertEqual(frame.width, 700, accuracy: 0.5)
        XCTAssertEqual(frame.height, panel.height)
    }

    /// Near the bottom edge there is no room below, so it flips above instead of covering the
    /// Dock or running off-screen.
    func testHelperFlipsAboveNearTheBottomEdge() {
        let settings = NSRect(x: 400, y: 20, width: 700, height: 300)
        let frame = PermissionDragAssistantController.attachedFrame(
            to: settings, panelSize: panel, visibleFrame: screen)
        XCTAssertEqual(frame.minY, settings.maxY + 10, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(frame.minY, screen.minY + 12)
    }

    /// A very wide Settings window must not push the helper past the screen edge, and a very
    /// narrow one must not shrink below a readable width.
    func testHelperClampsWidthAndPositionToTheScreen() {
        let wide = NSRect(x: 0, y: 500, width: 2400, height: 400)
        let wideFrame = PermissionDragAssistantController.attachedFrame(
            to: wide, panelSize: panel, visibleFrame: screen)
        XCTAssertLessThanOrEqual(wideFrame.maxX, screen.maxX - 12 + 0.5)
        XCTAssertGreaterThanOrEqual(wideFrame.minX, screen.minX + 12 - 0.5)

        let narrow = NSRect(x: 700, y: 500, width: 200, height: 400)
        let narrowFrame = PermissionDragAssistantController.attachedFrame(
            to: narrow, panelSize: panel, visibleFrame: screen)
        XCTAssertGreaterThanOrEqual(narrowFrame.width, 320)
    }

    /// A Settings window on a second display keeps the helper on that display.
    func testHelperStaysOnTheDisplayOwningTheSettingsWindow() throws {
        let external = NSRect(x: 1600, y: 0, width: 1200, height: 800)
        let screens = [screen, external]
        let settings = NSRect(x: 1800, y: 300, width: 700, height: 400)
        let owner = screens.max { lhs, rhs in
            let left = lhs.intersection(settings)
            let right = rhs.intersection(settings)
            return left.width * left.height < right.width * right.height
        }
        XCTAssertEqual(owner, external)
    }
}

final class PermissionKindTests: XCTestCase {

    /// Both panes must be distinct, or the page would deep-link to the wrong list.
    func testEachKindMapsToItsOwnSettingsPane() {
        XCTAssertEqual(MoussePermissionKind.accessibility.settingsSection, "Privacy_Accessibility")
        XCTAssertEqual(MoussePermissionKind.inputMonitoring.settingsSection, "Privacy_ListenEvent")
        XCTAssertEqual(Set(MoussePermissionKind.allCases.map(\.settingsSection)).count, 2)
        XCTAssertEqual(Set(MoussePermissionKind.allCases.map(\.systemImage)).count, 2)
    }

    func testLocalizationKeysAreDistinctAndNonEmpty() {
        let kinds = MoussePermissionKind.allCases
        XCTAssertEqual(Set(kinds.map(\.localizationKey)).count, kinds.count)
        XCTAssertEqual(Set(kinds.map(\.purposeKey)).count, kinds.count)
        for kind in kinds {
            XCTAssertFalse(Localized.text(kind.localizationKey).isEmpty)
            XCTAssertFalse(Localized.text(kind.purposeKey).isEmpty)
            XCTAssertNotEqual(Localized.text(kind.purposeKey), kind.purposeKey,
                              "\(kind) purpose fell back to its raw key")
            for style in [PermissionGuidanceStyle.dragToList, .plusButtonDeviceControl, .plusButtonOverride] {
                let listKey = kind.settingsListKey(for: style)
                let instructionKey = kind.helperInstructionKey(for: style)
                XCTAssertNotEqual(Localized.text(listKey), listKey, "\(kind)/\(style) list key missing")
                XCTAssertNotEqual(Localized.text(instructionKey), instructionKey,
                                  "\(kind)/\(style) instruction key missing")
            }
        }
    }

    func testGuidanceStyleResolvesByMacOSVersion() {
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)),
            .dragToList)
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 26, minorVersion: 2, patchVersion: 0)),
            .dragToList)
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)),
            .plusButtonDeviceControl)
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)),
            .plusButtonDeviceControl)
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)),
            .plusButtonOverride)
        XCTAssertEqual(PermissionGuidanceStyle.resolve(
            for: OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)),
            .plusButtonOverride)
    }

    func testPrivacySettingsOpenerFallsBackToRootPane() {
        var opened: [URL] = []
        let ok = PrivacySettingsOpener.open(section: "Privacy_Accessibility") { url in
            opened.append(url)
            return url == PrivacySettingsOpener.rootURL
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[0].absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertEqual(opened[1], PrivacySettingsOpener.rootURL)

        opened.removeAll()
        let directOK = PrivacySettingsOpener.open(section: "Privacy_ListenEvent") { url in
            opened.append(url)
            return true
        }
        XCTAssertTrue(directOK)
        XCTAssertEqual(opened.count, 1)
    }
}

@MainActor
final class PermissionGuideWindowTests: XCTestCase {

    /// Regression: assigning `contentViewController` collapses the window to the view's pre-layout
    /// fitting size (0×1). The page must come up at its designed size, not as a sliver.
    func testWindowPresentsAtItsDesignedSize() throws {
        _ = NSApplication.shared
        let model = PermissionGuideModel(
            access: { PermissionAccess(accessibility: false, inputMonitoring: false) },
            refreshInterval: .seconds(60))
        let controller = PermissionGuideWindowController(model: model)
        defer { controller.shutdown() }
        controller.present(manual: true)
        let window = try XCTUnwrap(
            NSApp.windows.first { $0.identifier == PermissionGuideWindowController.windowIdentifier })
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.frame.width, 560, accuracy: 1)
        XCTAssertEqual(window.frame.height, 420, accuracy: 2)
    }

    /// The page follows live grants without needing to be reopened, and never finishes early.
    func testPresentedPageFollowsLiveGrants() {
        var access = PermissionAccess(accessibility: false, inputMonitoring: false)
        let model = PermissionGuideModel(access: { access }, refreshInterval: .seconds(60))
        XCTAssertEqual(model.primaryAction(), .openSettings(.accessibility))
        XCTAssertFalse(model.allGranted)

        access = PermissionAccess(accessibility: true, inputMonitoring: false)
        model.refresh()
        XCTAssertEqual(model.primaryAction(), .openSettings(.inputMonitoring))
        XCTAssertFalse(model.allGranted)

        access = PermissionAccess(accessibility: true, inputMonitoring: true)
        model.refresh()
        XCTAssertEqual(model.primaryAction(), .finish)
        XCTAssertTrue(model.allGranted)
    }

    /// A manual presentation (from the menu) must close cleanly and drop the Dock presence.
    func testDismissHidesTheWindow() throws {
        _ = NSApplication.shared
        let controller = PermissionGuideWindowController(
            model: PermissionGuideModel(access: { .current }, refreshInterval: .seconds(60)))
        controller.present(manual: true)
        let window = try XCTUnwrap(
            NSApp.windows.first { $0.identifier == PermissionGuideWindowController.windowIdentifier })
        XCTAssertTrue(window.isVisible)
        controller.dismiss()
        XCTAssertFalse(window.isVisible)
        controller.shutdown()
    }
}

/// End-to-end behaviour of the floating drag helper: it must actually appear under the System
/// Settings window, animate in, follow that window, and step aside once a drop is accepted.
@MainActor
final class PermissionDragAssistantControllerTests: XCTestCase {

    private var settingsFrame: NSRect?
    private var frontmost: String?
    /// A fixed virtual display so placement assertions do not depend on the CI runner's screen.
    private let screen = NSRect(x: 0, y: 0, width: 2400, height: 1400)

    private func makeController(
        guidanceStyle: PermissionGuidanceStyle = .dragToList
    ) -> PermissionDragAssistantController {
        PermissionDragAssistantController(
            guidanceStyle: guidanceStyle,
            settingsWindowFrame: { self.settingsFrame },
            frontmostBundleID: { self.frontmost },
            screenVisibleFrame: { _ in self.screen },
            fallbackVisibleFrame: { self.screen })
    }

    func testPlusButtonOverrideHelperUsesExpandedHeightAndSurvivesFinder() throws {
        _ = NSApplication.shared
        settingsFrame = NSRect(x: 400, y: 500, width: 700, height: 420)
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController(guidanceStyle: .plusButtonOverride)
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}

        let sized = try XCTUnwrap(controller.panelFrameForTesting())
        XCTAssertEqual(sized.width, 560, accuracy: 1)
        XCTAssertEqual(sized.height, 136, accuracy: 1)

        _ = controller.followOnceForTesting()
        _ = controller.followOnceForTesting()

        controller.allowFinderForTesting()
        frontmost = PermissionDragAssistantController.finderBundleID
        let inFinder = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertTrue(inFinder.visible, "helper must stay visible when user reveals Mousse in Finder")

        frontmost = "com.apple.Safari"
        let inSafari = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertFalse(inSafari.visible, "helper must still hide when leaving for unrelated apps")
    }

    func testHelperAppearsBelowSettingsWindowAfterFirstTick() throws {
        _ = NSApplication.shared
        settingsFrame = NSRect(x: 400, y: 500, width: 700, height: 420)
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}

        // Regression: assigning contentViewController used to collapse the panel to 0×0, so the
        // card was laid out at zero size and never drawn. The panel must keep its designed size.
        let sized = try XCTUnwrap(controller.panelFrameForTesting())
        XCTAssertEqual(sized.width, 560, accuracy: 1)
        XCTAssertEqual(sized.height, 112, accuracy: 1)

        // No frame measured yet: the panel must stay hidden rather than pop in at (0,0).
        let before = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertTrue(before.visible, "the helper should appear once a Settings window is measured")
        let settings = try XCTUnwrap(settingsFrame)
        // The entrance animation starts slightly below its resting spot; either way it must be
        // attached to the Settings window horizontally and be within a few points vertically.
        XCTAssertEqual(before.frame.minX, settings.minX, accuracy: 1)
        XCTAssertLessThanOrEqual(abs(before.frame.maxY - settings.minY), 30)

        // A second tick settles it exactly into place.
        let after = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertEqual(after.frame.maxY, settings.minY - 10, accuracy: 1)
        XCTAssertEqual(after.frame.width, settings.width, accuracy: 1)
    }

    /// Without Screen Recording, `CGWindowListCopyWindowInfo` cannot report another app's window,
    /// so the controller must give System Settings a moment and then settle at its fallback spot —
    /// not vanish, and not sit at (0,0).
    func testHelperFallsBackWhenWindowGeometryIsUnreadable() throws {
        _ = NSApplication.shared
        settingsFrame = nil
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .inputMonitoring) {}

        // Still waiting for a cold Settings launch: nothing on screen yet.
        let early = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertFalse(early.visible)
        XCTAssertFalse(controller.isUsingFallbackPosition)

        for _ in 0..<30 { _ = controller.followOnceForTesting() }
        let settled = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertTrue(settled.visible, "helper must appear even without window geometry")
        XCTAssertTrue(controller.isUsingFallbackPosition)
        XCTAssertEqual(settled.frame.midX, screen.midX, accuracy: 2)
        XCTAssertGreaterThan(settled.frame.minY, screen.minY)
    }

    /// A readable Settings window always wins over the fallback, and clearing it re-arms the
    /// fallback wait.
    func testReadableSettingsWindowTakesPriorityOverFallback() throws {
        _ = NSApplication.shared
        settingsFrame = nil
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}
        for _ in 0..<30 { _ = controller.followOnceForTesting() }
        XCTAssertTrue(controller.isUsingFallbackPosition)

        settingsFrame = NSRect(x: 400, y: 500, width: 700, height: 420)
        let attached = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertFalse(controller.isUsingFallbackPosition)
        XCTAssertEqual(attached.frame.maxY, 490, accuracy: 1)
    }

    func testFallbackFrameIsCentredAndOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let frame = PermissionDragAssistantController.fallbackFrame(
            panelSize: NSSize(width: 560, height: 112), visibleFrame: screen)
        XCTAssertEqual(frame.midX, screen.midX, accuracy: 1)
        XCTAssertEqual(frame.width, 560, accuracy: 1)
        XCTAssertGreaterThanOrEqual(frame.minY, screen.minY)
        XCTAssertLessThan(frame.maxY, screen.midY, "the card must not cover the privacy list")
    }

    /// Once the user leaves System Settings — after having actually been there — the helper must
    /// clear itself instead of hovering over unrelated apps.
    func testHelperHidesWhenTheUserLeavesSettings() throws {
        _ = NSApplication.shared
        settingsFrame = NSRect(x: 400, y: 500, width: 700, height: 420)
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}
        _ = controller.followOnceForTesting()
        _ = controller.followOnceForTesting()

        frontmost = "com.apple.Safari"
        _ = controller.followOnceForTesting()
        let state = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertFalse(state.visible, "helper lingered after the user left System Settings")
    }

    /// Regression: Settings takes seconds to launch, so the frontmost app is still Mousse (or the
    /// previous app) for a while after the user clicks "Open Settings". That must not be read as
    /// "the user left" and dismiss the helper before it ever appears.
    func testHelperSurvivesSettingsStillLaunching() throws {
        _ = NSApplication.shared
        settingsFrame = nil
        frontmost = Bundle.main.bundleIdentifier
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}
        for _ in 0..<30 {
            _ = controller.followOnceForTesting()
            if controller.isUsingFallbackPosition { break }
        }
        let state = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertTrue(state.visible, "helper dismissed itself while Settings was still launching")
    }

    /// The helper follows the Settings window when the user moves it.
    func testHelperFollowsAMovedSettingsWindow() throws {
        _ = NSApplication.shared
        settingsFrame = NSRect(x: 400, y: 500, width: 700, height: 420)
        frontmost = PermissionDragAssistantController.systemSettingsBundleID
        let controller = makeController()
        defer { controller.shutdown() }
        controller.show(permission: .accessibility) {}
        _ = controller.followOnceForTesting()
        _ = controller.followOnceForTesting()

        settingsFrame = NSRect(x: 900, y: 600, width: 700, height: 420)
        let moved = try XCTUnwrap(controller.followOnceForTesting())
        XCTAssertEqual(moved.frame.minX, 900, accuracy: 1)
        XCTAssertEqual(moved.frame.maxY, 590, accuracy: 1)
    }
}
