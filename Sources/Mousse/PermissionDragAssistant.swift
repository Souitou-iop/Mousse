import AppKit
import SwiftUI

/// Lets the user drag Mousse's own bundle into the System Settings privacy list. macOS only adds
/// an app to the Accessibility / Input Monitoring list through a real drag (or a fresh request
/// prompt), so an app that was moved after first launch otherwise shows up missing — and
/// re-dragging it is the only fix the user can perform.
struct DraggableAppIcon: NSViewRepresentable {
    let applicationURL: URL
    var onDragEnded: ((Bool) -> Void)?

    func makeNSView(context: Context) -> AppBundleDragView {
        AppBundleDragView(applicationURL: applicationURL, onDragEnded: onDragEnded ?? { _ in })
    }

    func updateNSView(_ nsView: AppBundleDragView, context: Context) {
        nsView.applicationURL = applicationURL
        nsView.onDragEnded = onDragEnded ?? { _ in }
    }
}

final class AppBundleDragView: NSView, NSDraggingSource {
    var applicationURL: URL {
        didSet {
            guard oldValue != applicationURL else { return }
            icon = NSWorkspace.shared.icon(forFile: applicationURL.path)
            needsDisplay = true
        }
    }
    var onDragEnded: (Bool) -> Void
    private var icon: NSImage
    private var isDragging = false

    init(applicationURL: URL, onDragEnded: @escaping (Bool) -> Void) {
        self.applicationURL = applicationURL
        self.onDragEnded = onDragEnded
        icon = NSWorkspace.shared.icon(forFile: applicationURL.path)
        super.init(frame: .zero)
        setAccessibilityRole(.button)
        setAccessibilityLabel(Localized.text("permissionGuide.dragIconLabel"))
        setAccessibilityHelp(Localized.text("permissionGuide.dragIconHelp"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        icon.draw(in: bounds.insetBy(dx: 8, dy: 8), from: .zero, operation: .sourceOver,
                  fraction: 1, respectFlipped: true,
                  hints: [.interpolation: NSImageInterpolation.high])
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragging else { return }
        isDragging = true
        let item = NSDraggingItem(pasteboardWriter: applicationURL as NSURL)
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        isDragging = false
        onDragEnded(operation != [])
    }
}

/// The floating helper shown beside System Settings while the user authorizes. Matches the drag
/// assistant in dogsc: a dark card with the app icon on the left and a "can't find it?" line that
/// tells the user to drag the icon into the privacy list. The panel owns the motion so the card
/// rises out of the Settings window's edge the moment it appears.
struct PermissionDragAssistantView: View {
    /// Product name shown in the "can't find it?" line (the dev build is "Mousse Dev").
    private static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Mousse"
    }

    let permission: MoussePermissionKind
    let applicationURL: URL
    var guidanceStyle: PermissionGuidanceStyle = .current
    var onDragEnded: ((Bool) -> Void)?
    var onRevealInFinder: (() -> Void)?
    /// Drives the entrance: the card rises and fades in, and the icon gets one nudge so the drag
    /// affordance is unmistakable.
    var isPresented = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringIcon = false
    @State private var nudge = false
    @State private var copiedPath = false

    private var paneTitle: String {
        Localized.text(permission.settingsListKey(for: guidanceStyle))
    }

    private var titleText: String {
        if guidanceStyle.usesPlusButtonFlow {
            return Localized.format("permissionGuide.plusTitle", Self.appName, paneTitle)
        }
        return Localized.format("permissionGuide.dragTitle", Self.appName)
    }

    private var instructionText: String {
        let key = permission.helperInstructionKey(for: guidanceStyle)
        if guidanceStyle.usesPlusButtonFlow {
            return Localized.text(key)
        }
        return Localized.format(key, paneTitle)
    }

    var body: some View {
        HStack(spacing: 18) {
            iconWell
            VStack(alignment: .leading, spacing: 6) {
                Text(titleText)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(instructionText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                if guidanceStyle.usesPlusButtonFlow {
                    HStack(spacing: 8) {
                        helperActionButton(
                            title: Localized.text("permissionGuide.revealInFinder"),
                            systemImage: "folder") {
                                onRevealInFinder?()
                                NSWorkspace.shared.activateFileViewerSelecting([applicationURL])
                            }
                        helperActionButton(
                            title: Localized.text(copiedPath
                                                  ? "permissionGuide.pathCopied"
                                                  : "permissionGuide.copyPath"),
                            systemImage: copiedPath ? "checkmark" : "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(applicationURL.path, forType: .string)
                                copiedPath = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    copiedPath = false
                                }
                            }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(card)
        .opacity(isPresented ? 1 : 0)
        .offset(y: isPresented ? 0 : -12)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82),
                   value: isPresented)
        .onAppear {
            guard !reduceMotion else { return }
            // A single nudge toward the Settings list, repeated once — not a loop.
            withAnimation(.easeInOut(duration: 0.28).delay(0.45)) { nudge = true }
            withAnimation(.easeInOut(duration: 0.28).delay(0.73)) { nudge = false }
        }
    }

    private func helperActionButton(title: String, systemImage: String,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var iconWell: some View {
        DraggableAppIcon(applicationURL: applicationURL, onDragEnded: onDragEnded)
            .frame(width: 56, height: 56)
            .background(Color.white.opacity(isHoveringIcon ? 0.14 : 0.07),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(isHoveringIcon ? 0.42 : 0.14),
                              lineWidth: 1))
            .offset(y: nudge ? -3 : 0)
            .onHover { hovering in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    isHoveringIcon = hovering
                }
            }
            .accessibilityLabel(Localized.text("permissionGuide.dragIconLabel"))
            .accessibilityHint(Localized.text("permissionGuide.dragIconHelp"))
    }

    /// Dark, slightly translucent card — it sits over the desktop next to a light Settings window,
    /// so it reads as a separate floating aid rather than part of that window.
    private var card: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(white: 0.13))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10)))
            .shadow(color: .black.opacity(0.34), radius: 18, y: 8)
    }
}

/// Owns the floating helper panel shown while the user authorizes in System Settings.
///
/// It prefers to sit directly under the System Settings window, read via
/// `CGWindowListCopyWindowInfo`. That read needs Screen Recording permission, which Mousse
/// deliberately does not ask for — so on a normal install the lookup returns nil and the panel
/// falls back to a predictable resting place at the bottom of the active display, where it stays
/// clear of the privacy list the user is dragging onto.
@MainActor
final class PermissionDragAssistantController {
    nonisolated static func panelSize(for style: PermissionGuidanceStyle) -> NSSize {
        NSSize(width: 560, height: style.usesPlusButtonFlow ? 136 : 112)
    }
    nonisolated private static let gap: CGFloat = 10
    nonisolated private static let screenInset: CGFloat = 12
    /// ~3 seconds at the 120 ms tick: enough for a cold System Settings launch, short enough that
    /// the helper is not late when window geometry is simply unreadable.
    nonisolated private static let settingsLaunchSamples = 25
    static let systemSettingsBundleID = "com.apple.systempreferences"
    static let finderBundleID = "com.apple.finder"

    private let guidanceStyle: PermissionGuidanceStyle
    private var panel: NSPanel?
    private var hosting: NSHostingController<PermissionDragAssistantView>?
    private var followTask: Task<Void, Never>?
    private var hasSeenSettingsWindow = false
    private var missingSamples = 0
    private var hasAnimatedIn = false
    /// Set once System Settings has actually been the frontmost app; only after that does leaving
    /// it count as "the user is done here".
    private var hasSeenSettingsFrontmost = false
    /// Set when the user clicks "Reveal in Finder" on the helper card so switching to Finder to
    /// drag the highlighted bundle into System Settings' `+` file picker does not dismiss it.
    private var allowFinderFrontmost = false
    /// True once the window-geometry read has failed: from then on the panel rests at the
    /// fallback spot rather than retrying a permission it will never have. Exposed for tests.
    private(set) var isUsingFallbackPosition = false
    private(set) var permission: MoussePermissionKind?
    private var onAcceptedDrop: (() -> Void)?
    /// Injected in tests so the follow loop can be driven without System Settings on screen.
    private let settingsWindowFrame: () -> NSRect?
    private let frontmostBundleID: () -> String?
    /// Injected in tests so placement assertions do not depend on the CI display's resolution.
    private let screenVisibleFrame: (NSRect) -> NSRect?
    private let fallbackVisibleFrame: () -> NSRect?

    init(guidanceStyle: PermissionGuidanceStyle = .current,
         settingsWindowFrame: (() -> NSRect?)? = nil,
         frontmostBundleID: (() -> String?)? = nil,
         screenVisibleFrame: ((NSRect) -> NSRect?)? = nil,
         fallbackVisibleFrame: (() -> NSRect?)? = nil) {
        self.guidanceStyle = guidanceStyle
        self.settingsWindowFrame = settingsWindowFrame ?? { Self.systemSettingsWindowFrame() }
        self.frontmostBundleID = frontmostBundleID ?? {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        self.screenVisibleFrame = screenVisibleFrame ?? { frame in
            Self.screen(containingMostOf: frame)?.visibleFrame
        }
        self.fallbackVisibleFrame = fallbackVisibleFrame ?? {
            (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        }
    }

    /// Test hook: simulate the user clicking "Reveal in Finder" on the helper card.
    func allowFinderForTesting() {
        allowFinderFrontmost = true
    }

    /// Test hook: run one follow tick and report the panel's current state.
    func followOnceForTesting() -> (visible: Bool, frame: NSRect)? {
        followOnce()
        guard let panel else { return nil }
        return (panel.isVisible, panel.frame)
    }

    /// Test hook: the panel's frame before any tick runs. Guards against the panel being
    /// collapsed to a zero-size window by `contentViewController` assignment.
    func panelFrameForTesting() -> NSRect? { panel?.frame }

    func show(permission: MoussePermissionKind, onAcceptedDrop: @escaping () -> Void) {
        self.permission = permission
        self.onAcceptedDrop = onAcceptedDrop
        allowFinderFrontmost = false
        let designedSize = Self.panelSize(for: guidanceStyle)
        let root = PermissionDragAssistantView(
            permission: permission,
            applicationURL: Bundle.main.bundleURL,
            guidanceStyle: guidanceStyle,
            onDragEnded: { [weak self] accepted in
                guard accepted else { return }
                // The helper's only job is done; remove it before System Settings shows an
                // administrator sheet, whose secure field rejects typing while another window is
                // layered above it.
                self?.hide()
                self?.onAcceptedDrop?()
            },
            onRevealInFinder: { [weak self] in
                self?.allowFinderFrontmost = true
            })

        let host: NSHostingController<PermissionDragAssistantView>
        if let hosting {
            hosting.rootView = root
            host = hosting
        } else {
            host = NSHostingController(rootView: root)
            hosting = host
        }
        host.sizingOptions = []

        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
        } else {
            panel = NSPanel(contentRect: NSRect(origin: .zero, size: designedSize),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.tabbingMode = .disallowed
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            self.panel = panel
        }
        panel.contentViewController = host
        // Assigning `contentViewController` collapses the panel to the view's pre-layout fitting
        // size (0×0), which would make every later frame computation zero-sized and the card
        // invisible. Pin the designed size explicitly.
        panel.setContentSize(designedSize)
        panel.setFrame(NSRect(origin: panel.frame.origin, size: designedSize), display: false)
        // Invisible until a real Settings window is measured; the first measured frame plays the
        // entrance, so the card never pops in at a stale position.
        panel.alphaValue = 0
        panel.orderOut(nil)
        hasAnimatedIn = false
        startFollowing()
    }

    func hide() {
        followTask?.cancel()
        followTask = nil
        hasSeenSettingsWindow = false
        missingSamples = 0
        hasAnimatedIn = false
        hasSeenSettingsFrontmost = false
        allowFinderFrontmost = false
        isUsingFallbackPosition = false
        permission = nil
        panel?.orderOut(nil)
    }

    func shutdown() {
        hide()
        panel?.contentViewController = nil
        panel?.close()
        panel = nil
        hosting = nil
    }

    /// Brings System Settings forward — needed after a drag is accepted so the secure
    /// authorization sheet actually receives keystrokes.
    static func activateSystemSettings() {
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == systemSettingsBundleID }?
            .activate(options: [.activateAllWindows])
    }

    private func startFollowing() {
        followTask?.cancel()
        hasSeenSettingsWindow = false
        missingSamples = 0
        followTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.followOnce()
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func followOnce() {
        guard let panel, permission != nil else { return }

        // Leaving System Settings dismisses the helper — but only once Settings has actually been
        // in front. During launch (or while our own page is still key) the frontmost app is not
        // Settings yet, and treating that as "left" would dismiss the helper immediately.
        if panel.isVisible, hasAnimatedIn, hasSeenSettingsFrontmost,
           let frontmost = frontmostBundleID(),
           frontmost != Self.systemSettingsBundleID,
           frontmost != Bundle.main.bundleIdentifier,
           !(allowFinderFrontmost && frontmost == Self.finderBundleID) {
            hide()
            return
        }
        if frontmostBundleID() == Self.systemSettingsBundleID { hasSeenSettingsFrontmost = true }

        let target: NSRect
        if let settingsFrame = settingsWindowFrame(),
           let visibleFrame = screenVisibleFrame(settingsFrame) {
            hasSeenSettingsWindow = true
            missingSamples = 0
            isUsingFallbackPosition = false
            target = Self.attachedFrame(to: settingsFrame, panelSize: panel.frame.size,
                                        visibleFrame: visibleFrame)
        } else {
            missingSamples += 1
            // Settings can take a few seconds to launch on a cold Mac. Give it that long, then
            // settle into the fallback: without Screen Recording, window geometry is unreadable
            // no matter how long we wait.
            guard missingSamples >= Self.settingsLaunchSamples else { return }
            isUsingFallbackPosition = true
            guard let visibleFrame = fallbackVisibleFrame() else { return }
            target = Self.fallbackFrame(panelSize: panel.frame.size,
                                        visibleFrame: visibleFrame)
        }
        guard !hasAnimatedIn else {
            if panel.frame != target { panel.setFrame(target, display: true) }
            if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }
        hasAnimatedIn = true
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.setFrame(target, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            return
        }
        // Slide out from under the Settings window while fading up.
        var from = target
        from.origin.y += 14
        panel.setFrame(from, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.30
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
    }

    nonisolated static func attachedFrame(to reference: NSRect, panelSize: NSSize,
                                          visibleFrame: NSRect) -> NSRect {
        // Match the Settings window's width, but never below a readable minimum or past the
        // screen edge — a narrow Settings window must not squeeze the instruction into a sliver.
        let width = min(max(reference.width, 320), visibleFrame.width - screenInset * 2)
        let minX = visibleFrame.minX + screenInset
        let maxX = max(visibleFrame.maxX - width - screenInset, minX)
        let x = min(max(reference.minX, minX), maxX)
        let belowY = reference.minY - panelSize.height - gap
        let aboveY = reference.maxY + gap
        let y: CGFloat
        if belowY >= visibleFrame.minY + screenInset {
            y = belowY
        } else {
            y = min(aboveY, visibleFrame.maxY - panelSize.height - screenInset)
        }
        return NSRect(x: x, y: y, width: width, height: panelSize.height).integral
    }

    /// Resting place when the Settings window cannot be located: bottom-centre of the display,
    /// just above the Dock. The privacy list lives in the upper half of the Settings window, so a
    /// short, centred card at the bottom edge stays out of the drag path.
    nonisolated static func fallbackFrame(panelSize: NSSize, visibleFrame: NSRect) -> NSRect {
        let width = min(panelSize.width, visibleFrame.width - screenInset * 2)
        let x = visibleFrame.midX - width / 2
        let y = visibleFrame.minY + screenInset + 8
        return NSRect(x: x, y: y, width: width, height: panelSize.height).integral
    }

    static func systemSettingsWindowFrame() -> NSRect? {
        guard let application = NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == systemSettingsBundleID }),
              let windowInfo = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID) as? [[String: Any]] else { return nil }

        let candidate = windowInfo.compactMap { info -> CGRect? in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                    == application.processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width >= 480, frame.height >= 320 else { return nil }
            return frame
        }
        .max { $0.width * $0.height < $1.width * $1.height }
        guard let candidate else { return nil }

        // CGWindow bounds use a top-left global origin; AppKit uses bottom-left. The primary
        // display's top edge is the bridge between them.
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return NSRect(x: candidate.minX, y: primaryTop - candidate.maxY,
                      width: candidate.width, height: candidate.height).integral
    }

    nonisolated static func screen(containingMostOf frame: NSRect) -> NSScreen? {
        NSScreen.screens.max { lhs, rhs in
            let left = lhs.frame.intersection(frame)
            let right = rhs.frame.intersection(frame)
            return left.width * left.height < right.width * right.height
        }
    }
}
