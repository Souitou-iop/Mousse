import AppKit
import SwiftUI

/// Hosts the permission page in a fixed-size window: shown automatically on first launch while a
/// grant is missing, and on demand from the menu afterwards.
@MainActor
final class PermissionGuideWindowController: NSObject, NSWindowDelegate {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("com.mousse.permissionGuide")
    private static let size = NSSize(width: 560, height: 420)

    let model: PermissionGuideModel
    private let hosting: NSHostingController<PermissionGuideView>
    private let windowController: NSWindowController
    private let dragAssistant: PermissionDragAssistantController
    private var activationObserver: NSObjectProtocol?
    private var onFinished: (() -> Void)?
    private var isManual = false

    init(model: PermissionGuideModel? = nil) {
        let model = model ?? PermissionGuideModel()
        self.model = model
        dragAssistant = PermissionDragAssistantController(guidanceStyle: model.guidanceStyle)
        hosting = NSHostingController(
            rootView: PermissionGuideView(model: model, onContinue: {}, onOpenSettings: { _ in }))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        windowController = NSWindowController(window: window)
        super.init()
        window.identifier = Self.windowIdentifier
        window.title = "Mousse"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        hosting.sizingOptions = []
        window.contentViewController = hosting
        // Assigning `contentViewController` resizes the window to the view's *current* fitting
        // size, which is zero before the first layout pass. Pin the intended size explicitly or
        // the page opens as a 0×1 sliver.
        window.setContentSize(Self.size)
        window.setFrame(NSRect(origin: window.frame.origin, size: Self.size), display: false)
        window.delegate = self
        rebuildContent()
    }

    var window: NSWindow? { windowController.window }
    var isVisible: Bool { windowController.window?.isVisible == true }

    /// Shows the page. `manual` (opened from the menu) adds a close button and never
    /// auto-dismisses; the first-launch presentation closes itself once the user continues.
    func present(manual: Bool, onFinished: (() -> Void)? = nil) {
        guard let window = windowController.window else { return }
        self.onFinished = onFinished
        isManual = manual
        model.refresh()
        rebuildContent()
        if !window.isVisible { center(window) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        model.startPolling()
        observeActivation()
    }

    func dismiss() {
        stopObserving()
        model.stopPolling()
        dragAssistant.hide()
        let window = windowController.window
        window?.orderOut(nil)
        if let appDelegate = AppDelegate.shared {
            appDelegate.dropDockPresenceIfIdle(closing: window)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func shutdown() {
        dismiss()
        dragAssistant.shutdown()
        windowController.window?.contentViewController = nil
        windowController.close()
    }

    private func rebuildContent() {
        hosting.rootView = PermissionGuideView(
            model: model,
            onContinue: { [weak self] in self?.continueTapped() },
            onOpenSettings: { [weak self] kind in self?.openSettings(kind) },
            onClose: isManual ? { [weak self] in self?.dismiss() } : nil)
    }

    private func continueTapped() {
        guard model.allGranted else { return }
        let finished = onFinished
        dismiss()
        finished?()
    }

    private func openSettings(_ kind: MoussePermissionKind) {
        model.openSettings(for: kind)
        dragAssistant.show(permission: kind) { [weak self] in
            // A drop was accepted: System Settings may now show an admin sheet. Move our window
            // behind it and hand activation over, or the secure field swallows keystrokes.
            self?.windowController.window?.orderBack(nil)
            PermissionDragAssistantController.activateSystemSettings()
        }
        rebuildContent()
    }

    private func observeActivation() {
        stopObserving()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.applicationDidBecomeActive()
                self.dragAssistant.hide()
                self.rebuildContent()
            }
        }
    }

    private func stopObserving() {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        activationObserver = nil
    }

    private func center(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? window.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        var frame = window.frame
        frame.origin = NSPoint(x: visible.midX - frame.width / 2,
                               y: visible.midY - frame.height / 2)
        window.setFrame(frame.integral, display: false)
    }

    func windowWillClose(_ notification: Notification) {
        stopObserving()
        model.stopPolling()
        dragAssistant.hide()
        let window = notification.object as? NSWindow
        if let appDelegate = AppDelegate.shared {
            appDelegate.dropDockPresenceIfIdle(closing: window)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
