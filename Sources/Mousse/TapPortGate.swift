import Foundation
import os

/// Serializes every `CGEvent.tapEnable` / `CGEvent.tapIsEnabled` call for the event-tap ports.
///
/// The event-tap thread creates, enables, invalidates and frees its `CFMachPort`s. Touching those
/// ports from the main thread (wake recovery, capture cancellation, watchdog) while the tap thread
/// tore them down raced inside `SLEventTapEnable` and crashed the app. Main-thread callers now only
/// record desired state here; every port operation is queued onto the tap thread, which stays the
/// sole owner of the ports.
final class TapPortGate<Token> {
    enum ReEnableResult: Equatable {
        case noTap
        case alreadyEnabled
        case recovered
        case failed
    }

    struct Snapshot: Equatable {
        var hasMain: Bool
        var hasKeyboard: Bool
        var mainEnabled: Bool
    }

    private let lock = OSAllocatedUnfairLock()
    private let isEnabled: (Token) -> Bool
    private let setEnabled: (Token, Bool) -> Void
    /// Returns false when there is no live tap thread; the work must then not run and
    /// no port may be touched.
    var scheduleOnTapThread: (@escaping () -> Void) -> Bool

    private var mainTap: Token?
    private var keyboardTap: Token?
    private var mainEnabled = false
    private var keyboardEnabled = false

    private var keyboardDesired = false
    private var keyboardGeneration: UInt64 = 0
    private var keyboardPassScheduled = false

    private var reEnableGeneration: UInt64 = 0
    private var reEnablePassScheduled = false
    private var reEnableResultHandler: ((ReEnableResult) -> Void)?

    init(isEnabled: @escaping (Token) -> Bool,
         setEnabled: @escaping (Token, Bool) -> Void,
         scheduleOnTapThread: @escaping (@escaping () -> Void) -> Bool) {
        self.isEnabled = isEnabled
        self.setEnabled = setEnabled
        self.scheduleOnTapThread = scheduleOnTapThread
    }

    // MARK: Cross-thread queries

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(hasMain: mainTap != nil,
                        hasKeyboard: keyboardTap != nil,
                        mainEnabled: mainEnabled)
    }

    // MARK: Tap-thread lifecycle

    /// Tap thread only: the ports exist (main enabled, keyboard disabled).
    func publish(main: Token, keyboard: Token?) {
        lock.lock()
        mainTap = main
        keyboardTap = keyboard
        mainEnabled = true
        keyboardEnabled = false
        keyboardDesired = false
        keyboardGeneration &+= 1
        keyboardPassScheduled = false
        reEnableGeneration &+= 1
        reEnablePassScheduled = false
        reEnableResultHandler = nil
        lock.unlock()
    }

    /// Tap thread only: the ports are about to be invalidated.
    func unpublish() {
        lock.lock()
        mainTap = nil
        keyboardTap = nil
        mainEnabled = false
        keyboardEnabled = false
        keyboardDesired = false
        keyboardGeneration &+= 1
        keyboardPassScheduled = false
        reEnableGeneration &+= 1
        reEnablePassScheduled = false
        reEnableResultHandler = nil
        lock.unlock()
    }

    // MARK: Keyboard capture tap (any thread)

    /// Requests the keyboard-capture tap be enabled or disabled. Safe from any thread; the port
    /// operation itself always runs on the tap thread.
    func setKeyboardDesiredEnabled(_ enabled: Bool) {
        lock.lock()
        keyboardDesired = enabled
        keyboardGeneration &+= 1
        let shouldSchedule = !keyboardPassScheduled
        keyboardPassScheduled = true
        lock.unlock()
        if shouldSchedule {
            let scheduled = scheduleOnTapThread { [weak self] in self?.runKeyboardPass() }
            if !scheduled {
                lock.lock()
                keyboardPassScheduled = false
                lock.unlock()
            }
        }
    }

    /// Tap thread only: flip the keyboard tap immediately (used by the tap callbacks themselves).
    func setKeyboardEnabledNow(_ enabled: Bool) {
        lock.lock()
        keyboardDesired = enabled
        keyboardGeneration &+= 1
        guard let token = keyboardTap else { lock.unlock(); return }
        let current = keyboardEnabled
        lock.unlock()
        guard current != enabled else { return }
        setEnabled(token, enabled)
        lock.lock()
        keyboardEnabled = enabled
        lock.unlock()
    }

    /// Tap thread only: bring the keyboard tap back after the system disabled it.
    func reEnableKeyboardNow(desired: Bool) {
        lock.lock()
        keyboardDesired = desired
        keyboardGeneration &+= 1
        guard let token = keyboardTap else { lock.unlock(); return }
        lock.unlock()
        if desired {
            if !isEnabled(token) { setEnabled(token, true) }
        } else if isEnabled(token) {
            setEnabled(token, false)
        }
        let enabled = desired && isEnabled(token)
        lock.lock()
        keyboardEnabled = enabled
        lock.unlock()
    }

    private func runKeyboardPass() {
        while true {
            lock.lock()
            guard let token = keyboardTap else {
                keyboardPassScheduled = false
                lock.unlock()
                return
            }
            let desired = keyboardDesired
            let current = keyboardEnabled
            let generation = keyboardGeneration
            if desired == current {
                keyboardPassScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()
            setEnabled(token, desired)
            lock.lock()
            keyboardEnabled = desired
            if keyboardGeneration == generation {
                keyboardPassScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()
        }
    }

    // MARK: Main tap recovery (any thread)

    /// Asks the tap thread to re-enable the main tap if the system disabled it. `handler` runs on
    /// the tap thread with the outcome.
    func requestReEnableCheck(_ handler: @escaping (ReEnableResult) -> Void) {
        lock.lock()
        reEnableResultHandler = handler
        reEnableGeneration &+= 1
        let shouldSchedule = !reEnablePassScheduled
        reEnablePassScheduled = true
        lock.unlock()
        if shouldSchedule {
            let scheduled = scheduleOnTapThread { [weak self] in self?.runReEnablePass() }
            if !scheduled {
                lock.lock()
                reEnablePassScheduled = false
                let pending = reEnableResultHandler
                reEnableResultHandler = nil
                lock.unlock()
                pending?(.noTap)
            }
        }
    }

    /// Tap thread only: re-enable the main tap from inside its own callback.
    /// Returns nil when there is no published tap.
    func reEnableMainNow() -> Bool? {
        lock.lock()
        guard let token = mainTap else { lock.unlock(); return nil }
        lock.unlock()
        if !isEnabled(token) { setEnabled(token, true) }
        let enabled = isEnabled(token)
        lock.lock()
        mainEnabled = enabled
        lock.unlock()
        return enabled
    }

    private func runReEnablePass() {
        while true {
            lock.lock()
            guard let token = mainTap else {
                let handler = reEnableResultHandler
                reEnableResultHandler = nil
                reEnablePassScheduled = false
                lock.unlock()
                handler?(.noTap)
                return
            }
            let generation = reEnableGeneration
            lock.unlock()

            let result: ReEnableResult
            if isEnabled(token) {
                result = .alreadyEnabled
            } else {
                setEnabled(token, true)
                result = isEnabled(token) ? .recovered : .failed
            }

            lock.lock()
            mainEnabled = result != .failed
            if reEnableGeneration == generation {
                let handler = reEnableResultHandler
                reEnableResultHandler = nil
                reEnablePassScheduled = false
                lock.unlock()
                handler?(result)
                return
            }
            lock.unlock()
        }
    }
}
