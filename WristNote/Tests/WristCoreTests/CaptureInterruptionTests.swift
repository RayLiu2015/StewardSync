import XCTest
import WristCore

final class CaptureInterruptionTests: XCTestCase {
    private let now = ContinuousClock.now

    func testResumeRequiresBothEventsInEitherOrderAndOnlyOnce() {
        for firstIsSeal in [true, false] {
            var recovery = CaptureInterruption(now: now)
            let id = recovery.id
            let seal = CaptureInterruption.Event.sealed(success:true)
            let allow = CaptureInterruption.Event.recommendation(resume:true)
            XCTAssertEqual(recovery.receive(firstIsSeal ? seal : allow, for:id, now:now), .wait)
            XCTAssertEqual(recovery.receive(firstIsSeal ? seal : allow, for:id, now:now), .wait)
            XCTAssertEqual(recovery.receive(firstIsSeal ? allow : seal, for:id, now:now), .resume)
            XCTAssertEqual(recovery.receive(allow, for:id, now:now), .ignore)
            XCTAssertEqual(recovery.receive(.timeout, for:id, now:now), .ignore)
        }
    }

    func testDeniedOrUnsealedRecordingsStayPaused() {
        for event: CaptureInterruption.Event in [.sealed(success:false), .recommendation(resume:false), .timeout] {
            var recovery = CaptureInterruption(now:now)
            let id = recovery.id
            XCTAssertEqual(recovery.receive(event, for:id, now:now), .pause)
            XCTAssertEqual(recovery.receive(.sealed(success:true), for:id, now:now), .ignore)
            XCTAssertEqual(recovery.receive(.recommendation(resume:true), for:id, now:now), .ignore)
        }
    }

    func testDelayedNotificationAfterSuspensionCannotResume() {
        var recovery = CaptureInterruption(now:now)
        let id = recovery.id
        XCTAssertEqual(recovery.receive(.sealed(success:true), for:id, now:now), .wait)
        XCTAssertEqual(recovery.receive(.recommendation(resume:true), for:id,
                                         now:now + CaptureInterruption.limit), .pause)
    }

    func testOldWriterAndTimeoutCannotAffectNextInterruption() {
        let old = CaptureInterruption(now:now)
        var current = CaptureInterruption(now:now)
        let id = current.id
        XCTAssertEqual(current.receive(.sealed(success:true), for:old.id, now:now), .ignore)
        XCTAssertEqual(current.receive(.timeout, for:old.id, now:now), .ignore)
        XCTAssertEqual(current.receive(.recommendation(resume:true), for:id, now:now), .wait)
        XCTAssertEqual(current.receive(.sealed(success:true), for:id, now:now), .resume)
    }
}
