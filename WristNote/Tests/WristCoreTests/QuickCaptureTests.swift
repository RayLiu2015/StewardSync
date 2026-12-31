import XCTest
import WristCore

final class QuickCaptureTests: XCTestCase {
    private let now = ContinuousClock.now
    private let ready = QuickCapture.Conditions(state: .idle, enabled: true, authorized: true, application: .active)
    private let waking = QuickCapture.Conditions(state: .idle, enabled: true, authorized: true, application: .inactive)
    private let recording = QuickCapture.Conditions(state: .recording, enabled: true, authorized: true, application: .active)
    private let busy = QuickCapture.Conditions(state: .busy, enabled: true, authorized: true, application: .active)
    private let blocked: [QuickCapture.Conditions] = [
        .init(state: .idle, enabled: false, authorized: true, application: .active),
        .init(state: .idle, enabled: true, authorized: false, application: .active),
        .init(state: .idle, enabled: true, authorized: true, application: .background)
    ]

    private func request(_ gate: inout QuickCapture, _ conditions: QuickCapture.Conditions,
                         at time: ContinuousClock.Instant? = nil, file: StaticString = #filePath,
                         line: UInt = #line) throws -> QuickCapture.Ticket {
        XCTAssertEqual(gate.request(conditions, pressed: 0.5, now: time ?? now), .present, file: file, line: line)
        return try XCTUnwrap(gate.pending, file: file, line: line)
    }

    func testNoRequestForDisabledUnauthorizedBackgroundOrBusy() {
        var gate = QuickCapture()
        for conditions in blocked {
            XCTAssertEqual(gate.request(conditions, pressed: 1, now: now), .manual)
            XCTAssertNil(gate.pending)
        }
        XCTAssertEqual(gate.request(busy, pressed: 2, now: now), .ignore)
        XCTAssertNil(gate.pending)
    }

    func testImmediateOnceAtTheSameInstantAsThePress() throws {
        var gate = QuickCapture()
        let ticket = try request(&gate, ready)
        XCTAssertEqual(ticket.pressed, 0.5)
        XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false, now: now), .perform(.start))
        XCTAssertNil(gate.pending)
        XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false, now: now), .stale)
    }

    func testColdLaunchWaitsForApplicationAndScreenInEitherOrder() throws {
        for (first, screen) in [(waking, QuickCapture.Activation.active), (ready, .inactive), (waking, .inactive)] {
            var gate = QuickCapture()
            let ticket = try request(&gate, first)
            XCTAssertEqual(gate.consume(ticket, conditions: first, screen: screen, dimmed: false, now: now), .wait)
            let active = now + .milliseconds(300)
            XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false, now: active),
                           .perform(.start))
            XCTAssertNil(gate.pending)
        }
    }

    func testRepeatedDeliveriesDoNotReplaceOrExtendWaitingTicket() throws {
        var gate = QuickCapture()
        let ticket = try request(&gate, waking)
        XCTAssertEqual(gate.request(ready, pressed: 2, now: now + .seconds(1)), .ignore)
        XCTAssertEqual(gate.pending, ticket)
        XCTAssertEqual(gate.consume(ticket, conditions: waking, screen: .inactive, dimmed: false,
                                    now: now + .seconds(2)), .wait)
        XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false,
                                    now: now + .seconds(3)), .expired)
        XCTAssertNil(gate.pending)
    }

    func testStartCanProceedImmediatelyUpToOriginalDeadline() throws {
        var gate = QuickCapture()
        let ticket = try request(&gate, waking)
        XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false,
                                    now: ticket.deadline - .milliseconds(1)), .perform(.start))
    }

    func testLateOrInvalidClockNeverReplaysWhenBrightAgain() throws {
        for ms in [-1, 3000, 3001, 60000] {
            var gate = QuickCapture()
            let ticket = try request(&gate, waking)
            XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false,
                                        now: now + .milliseconds(ms)), .expired)
            XCTAssertNil(gate.pending)
            XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false, now: now), .stale)
        }
    }

    func testBackgroundOrDimCancelsWaitingAndCannotReplay() throws {
        for (screen, dimmed) in [(QuickCapture.Activation.background, false), (.active, true), (.inactive, true)] {
            var gate = QuickCapture()
            let ticket = try request(&gate, waking)
            XCTAssertEqual(gate.consume(ticket, conditions: waking, screen: .inactive, dimmed: false, now: now), .wait)
            XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: screen, dimmed: dimmed, now: now), .cancelled)
            XCTAssertEqual(gate.consume(ticket, conditions: ready, screen: .active, dimmed: false, now: now), .stale)
            XCTAssertNil(gate.pending)
        }
    }

    func testCancelRestartAndStalePageCannotConsumeANewerPress() throws {
        var gate = QuickCapture()
        let old = try request(&gate, waking)
        gate.cancel()
        XCTAssertEqual(gate.consume(old, conditions: ready, screen: .active, dimmed: false, now: now), .stale)
        gate = QuickCapture()
        XCTAssertNil(gate.pending)
        let next = try request(&gate, ready)
        XCTAssertEqual(gate.consume(old, conditions: waking, screen: .background, dimmed: true, now: now), .stale)
        XCTAssertEqual(gate.pending, next)
        XCTAssertEqual(gate.consume(next, conditions: ready, screen: .active, dimmed: false, now: now), .perform(.start))
    }

    func testWaitingRechecksPermissionOptInAndDirectionBeforeStarting() throws {
        for invalid in blocked + [busy, recording] {
            var gate = QuickCapture()
            let ticket = try request(&gate, waking)
            XCTAssertEqual(gate.consume(ticket, conditions: invalid, screen: .active, dimmed: false, now: now), .cancelled)
            XCTAssertNil(gate.pending)
        }
    }

    func testSameShortcutStopsOnceAndDebouncesBothTransitions() throws {
        var gate = QuickCapture()
        let start = try request(&gate, ready)
        XCTAssertEqual(gate.consume(start, conditions: ready, screen: .active, dimmed: false, now: now), .perform(.start))
        gate.didTransition(.start, now: now)
        XCTAssertEqual(gate.request(recording, pressed: 1, now: now + .milliseconds(999)), .ignore)
        let stopTime = now + .seconds(1)
        let stop = try request(&gate, recording, at: stopTime)
        XCTAssertEqual(stop.action, .stop)
        XCTAssertEqual(gate.request(recording, pressed: 2, now: stopTime), .ignore)
        XCTAssertEqual(gate.consume(stop, conditions: recording, screen: .active, dimmed: false, now: stopTime),
                       .perform(.stop))
        XCTAssertEqual(gate.consume(stop, conditions: recording, screen: .active, dimmed: false, now: stopTime), .stale)
        XCTAssertEqual(gate.request(busy, pressed: 2, now: stopTime), .ignore)
        let saved = stopTime + .milliseconds(150)
        gate.didTransition(.stop, now: saved)
        XCTAssertEqual(gate.request(ready, pressed: 3, now: saved + .milliseconds(1999)), .ignore)
        XCTAssertNil(gate.pending)
        XCTAssertEqual(gate.request(ready, pressed: 4, now: saved + .seconds(2)), .present)
        XCTAssertEqual(gate.pending?.action, .start)
    }

    func testDelayedStopNeverStartsOrStopsAnUnrelatedSession() throws {
        for invalid in [ready, busy] {
            var gate = QuickCapture()
            let ticket = try request(&gate, recording)
            XCTAssertEqual(gate.consume(ticket, conditions: invalid, screen: .active, dimmed: false, now: now), .cancelled)
            XCTAssertNil(gate.pending)
        }
        var gate = QuickCapture()
        let old = try request(&gate, recording)
        gate.didTransition(.stop, now: now)
        XCTAssertEqual(gate.consume(old, conditions: recording, screen: .active, dimmed: false, now: now), .stale)
    }

    func testStopRequiresOptInAndForegroundButNoNewMicPermission() throws {
        var gate = QuickCapture()
        let disabled = QuickCapture.Conditions(state: .recording, enabled: false, authorized: true, application: .active)
        let background = QuickCapture.Conditions(state: .recording, enabled: true, authorized: true, application: .background)
        for invalid in [disabled, background] {
            XCTAssertEqual(gate.request(invalid, pressed: 1, now: now), .manual)
            XCTAssertNil(gate.pending)
            let ticket = try request(&gate, recording)
            XCTAssertEqual(gate.consume(ticket, conditions: invalid, screen: .active, dimmed: false, now: now), .cancelled)
        }
        let revoked = QuickCapture.Conditions(state: .recording, enabled: true, authorized: false, application: .active)
        let stop = try request(&gate, revoked)
        XCTAssertEqual(gate.consume(stop, conditions: revoked, screen: .active, dimmed: false, now: now), .perform(.stop))
    }

    func testEarlyStopWaitsForActivationWithoutTurningIntoAStart() throws {
        let suspended = QuickCapture.Conditions(state: .recording, enabled: true, authorized: false, application: .inactive)
        for conditions in [recording, ready] {
            var gate = QuickCapture()
            let ticket = try request(&gate, suspended)
            XCTAssertEqual(ticket.action, .stop)
            XCTAssertEqual(gate.consume(ticket, conditions: suspended, screen: .inactive, dimmed: false, now: now), .wait)
            XCTAssertEqual(gate.consume(ticket, conditions: conditions, screen: .active, dimmed: false,
                                        now: now + .milliseconds(400)),
                           conditions.state == .recording ? .perform(.stop) : .cancelled)
            XCTAssertNil(gate.pending)
        }
    }
}
