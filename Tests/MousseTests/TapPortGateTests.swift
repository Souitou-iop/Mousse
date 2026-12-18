import XCTest
@testable import Mousse

/// Guards the serialization that fixed the wake-recovery crash: main-thread callers never touch
/// the tap ports directly — every enable/disable runs on the tap thread, and once the tap thread
/// unpublishes its ports no queued work can reach a freed port.
final class TapPortGateTests: XCTestCase {

    private final class FakePort {
        var enabled: Bool
        init(_ enabled: Bool) { self.enabled = enabled }
    }

    private final class Harness {
        fileprivate final class State {
            var queue: [() -> Void] = []
            var canSchedule = true
            var enabledCalls: [(FakePort, Bool)] = []
            let main = FakePort(true)
            let keyboard = FakePort(false)
        }
        private let state = State()
        let gate: TapPortGate<FakePort>

        var main: FakePort { state.main }
        var keyboard: FakePort { state.keyboard }
        var enabledCalls: [(FakePort, Bool)] { state.enabledCalls }
        var queue: [() -> Void] { state.queue }
        var canSchedule: Bool {
            get { state.canSchedule }
            set { state.canSchedule = newValue }
        }

        init() {
            let state = self.state
            gate = TapPortGate<FakePort>(
                isEnabled: { $0.enabled },
                setEnabled: { port, enabled in
                    state.enabledCalls.append((port, enabled))
                    port.enabled = enabled
                },
                scheduleOnTapThread: { work in
                    guard state.canSchedule else { return false }
                    state.queue.append(work)
                    return true
                })
        }

        func drain() {
            while !state.queue.isEmpty {
                let work = state.queue.removeFirst()
                work()
            }
        }
    }

    func testKeyboardRequestNeverTouchesPortInline() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)

        h.gate.setKeyboardDesiredEnabled(true)

        XCTAssertTrue(h.enabledCalls.isEmpty, "the requesting thread must not call tapEnable itself")
        h.drain()
        XCTAssertTrue(h.keyboard.enabled)
        XCTAssertEqual(h.enabledCalls.count, 1)
    }

    func testKeyboardRequestsCoalesceToLatestDesiredState() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)

        h.gate.setKeyboardDesiredEnabled(true)
        h.gate.setKeyboardDesiredEnabled(false)
        h.gate.setKeyboardDesiredEnabled(true)
        h.drain()

        XCTAssertTrue(h.keyboard.enabled)
        XCTAssertEqual(h.enabledCalls.count, 1, "intermediate toggles before the pass should collapse")
    }

    func testKeyboardPassStopsWhenUnpublishedBeforeItRuns() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        h.gate.setKeyboardDesiredEnabled(true)

        // The tap thread tears down before the queued pass executes.
        h.gate.unpublish()
        h.drain()

        XCTAssertTrue(h.enabledCalls.isEmpty, "must not touch the port after unpublish")
        XCTAssertFalse(h.keyboard.enabled)
    }

    func testKeyboardRequestWithoutTapThreadDoesNotCallPort() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        h.canSchedule = false

        h.gate.setKeyboardDesiredEnabled(true)

        XCTAssertTrue(h.enabledCalls.isEmpty)
        XCTAssertFalse(h.keyboard.enabled)
    }

    func testReEnableCheckReportsRecovered() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        h.main.enabled = false
        var result: TapPortGate<FakePort>.ReEnableResult?
        h.gate.requestReEnableCheck { result = $0 }

        XCTAssertNil(result)
        h.drain()
        XCTAssertEqual(result, .recovered)
        XCTAssertTrue(h.main.enabled)
    }

    func testReEnableCheckSkipsEnabledTap() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        var result: TapPortGate<FakePort>.ReEnableResult?
        h.gate.requestReEnableCheck { result = $0 }
        h.drain()

        XCTAssertEqual(result, .alreadyEnabled)
        XCTAssertTrue(h.enabledCalls.isEmpty)
    }

    func testReEnableCheckReportsFailedWhenEnableDoesNotStick() {
        let h = Harness()
        let sticky = FakePort(true)
        let gate = TapPortGate<FakePort>(
            isEnabled: { _ in false },
            setEnabled: { _, _ in },
            scheduleOnTapThread: { work in work(); return true })
        gate.publish(main: sticky, keyboard: h.keyboard)
        var result: TapPortGate<FakePort>.ReEnableResult?
        gate.requestReEnableCheck { result = $0 }
        XCTAssertEqual(result, .failed)
    }

    func testReEnableCheckReportsNoTapWithoutPublishing() {
        let h = Harness()
        var result: TapPortGate<FakePort>.ReEnableResult?
        h.gate.requestReEnableCheck { result = $0 }
        h.drain()
        XCTAssertEqual(result, .noTap)
        XCTAssertTrue(h.enabledCalls.isEmpty)
    }

    func testReEnableCheckWhenNoTapThreadReportsNoTapWithoutTouchingPort() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        h.main.enabled = false
        h.canSchedule = false
        var result: TapPortGate<FakePort>.ReEnableResult?
        h.gate.requestReEnableCheck { result = $0 }

        XCTAssertEqual(result, .noTap)
        XCTAssertTrue(h.enabledCalls.isEmpty)
        XCTAssertFalse(h.main.enabled)
    }

    func testSnapshotReflectsPublishedState() {
        let h = Harness()
        XCTAssertEqual(h.gate.snapshot(),
                       .init(hasMain: false, hasKeyboard: false, mainEnabled: false))
        h.gate.publish(main: h.main, keyboard: h.keyboard)
        XCTAssertEqual(h.gate.snapshot(),
                       .init(hasMain: true, hasKeyboard: true, mainEnabled: true))
        h.gate.unpublish()
        XCTAssertEqual(h.gate.snapshot(),
                       .init(hasMain: false, hasKeyboard: false, mainEnabled: false))
    }

    func testCallbackReEnableHelpersRunInlineOnTapThread() {
        let h = Harness()
        h.gate.publish(main: h.main, keyboard: h.keyboard)

        h.gate.setKeyboardEnabledNow(true)
        XCTAssertTrue(h.keyboard.enabled)
        h.keyboard.enabled = false
        h.gate.reEnableKeyboardNow(desired: true)
        XCTAssertTrue(h.keyboard.enabled)
        h.gate.reEnableKeyboardNow(desired: false)
        XCTAssertFalse(h.keyboard.enabled)
        h.gate.setKeyboardEnabledNow(false)
        XCTAssertFalse(h.keyboard.enabled)

        h.main.enabled = false
        XCTAssertEqual(h.gate.reEnableMainNow(), true)
        XCTAssertTrue(h.main.enabled)
        h.gate.unpublish()
        XCTAssertNil(h.gate.reEnableMainNow())
    }

    /// The crash scenario in miniature: requests from another thread while the tap thread
    /// publishes and unpublishes must never reach a port outside publish→unpublish.
    func testConcurrentRequestsNeverReachUnpublishedPort() {
        let stateLock = NSLock()
        var live = false
        var touchedWhileDead = false
        let mainPort = FakePort(true)
        let keyboardPort = FakePort(false)
        let gate = TapPortGate<FakePort>(
            isEnabled: { port in
                stateLock.lock(); defer { stateLock.unlock() }
                if !live { touchedWhileDead = true }
                return port.enabled
            },
            setEnabled: { port, enabled in
                stateLock.lock()
                if !live { touchedWhileDead = true }
                port.enabled = enabled
                stateLock.unlock()
            },
            scheduleOnTapThread: { work in
                DispatchQueue.global().async(execute: work)
                return true
            })

        for round in 0..<200 {
            stateLock.lock()
            gate.publish(main: mainPort, keyboard: keyboardPort)
            live = true
            stateLock.unlock()

            let done = DispatchGroup()
            done.enter()
            DispatchQueue.global().async {
                gate.setKeyboardDesiredEnabled(round % 2 == 0)
                gate.requestReEnableCheck { _ in }
                done.leave()
            }
            done.enter()
            DispatchQueue.global().async {
                Thread.sleep(forTimeInterval: 0.0005)
                stateLock.lock()
                live = false
                gate.unpublish()
                stateLock.unlock()
                done.leave()
            }
            done.wait()
        }
        XCTAssertFalse(touchedWhileDead)
    }
}
