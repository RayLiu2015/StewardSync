import XCTest
import CoreLocation
@testable import StewardPhone

@MainActor private final class FakeSource: AreaSource {
    var status: CLAuthorizationStatus = .notDetermined
    var reduced = false
    weak var tracker: AreaTracker?
    var asks = 0, upgrades = 0, requests = 0, stops = 0
    var observing = false
    func connect(to tracker: AreaTracker) { self.tracker = tracker }
    func askForAccess() { asks += 1 }
    func askForAlways() { upgrades += 1 }
    func observeMovement(_ on: Bool) { observing = on }
    func request() { requests += 1 }
    func cancelRequest() {}
    func stop() { observing = false; stops += 1 }
    func permission(_ status: CLAuthorizationStatus) {
        self.status = status
        tracker?.permissionsChanged()
    }
}

@MainActor private final class FakeSchedule: AreaScheduling {
    var registrations = 0
    var due: Date?
    var available = true
    func register(_ tracker: AreaTracker) { registrations += 1 }
    func schedule(_ due: Date) -> Bool { self.due = due; return available }
    func cancel() { due = nil }
}

@MainActor private final class AreaRig {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("AreaTests-" + UUID().uuidString)
    let suite = UUID().uuidString
    let source = FakeSource()
    let scheduler = FakeSchedule()
    let key = Parcel.RecipientIdentity()
    let prefs: UserDefaults
    let queue: AreaQueue
    let cloud: URL
    var creates = 0
    var offline = false

    init() throws {
        prefs = UserDefaults(suiteName: suite)!
        _ = try Storage.directory(root, create: true)
        cloud = try Storage.directory(root.appendingPathComponent("cloud"), create: true)
        queue = AreaQueue(folder: try Storage.directory(root.appendingPathComponent("phone"), create: true),
                          recipient: key.publicKey)
    }

    func clean() {
        prefs.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func make() -> AreaTracker {
        let cloud = cloud, queue = queue, disconnected = offline
        let courier = AreaCourier(setup: { queue }, destination: {
            if disconnected { throw ParcelIssue.unavailable }
            return cloud
        }, hasQueue: { true })
        let instance = AreaTracker(defaults: prefs, courier: courier, scheduler: scheduler, makeSource: {
            self.creates += 1
            return self.source
        })
        instance.onProgress = { [prefs] progress in
            _ = AreaWidgetStatus(progress: progress).save(to: prefs)
        }
        instance.launch()
        instance.foreground(true)
        return instance
    }

    func synthetic(_ seconds: Double = 0, accuracy: Double = 304) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: -0.00012345, longitude: 1.00098765), altitude: 12,
                   horizontalAccuracy: accuracy, verticalAccuracy: 12, timestamp: Date().addingTimeInterval(seconds))
    }

    func deliveredFix() throws -> AreaFix {
        let files = try FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let encrypted = try XCTUnwrap(files.first)
        return try AreaWire.open(Data(contentsOf: encrypted), id: encrypted.deletingPathExtension().lastPathComponent,
                                 secret: key, now: Date()).0
    }

    func wait(_ block: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<150 {
            if block() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("等待合成定位状态超时", file: file, line: line)
    }
}

final class AreaPhoneTests: XCTestCase {
    func testWidgetShowsOnlyVerifiedReceiptAndDeduplicatesReloads() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AreaWidgetStatus.read(from: prefs).phase, .unknown)
        let sample = Date(timeIntervalSince1970: 1_800_000_000)
        let receipt = sample.addingTimeInterval(125)
        var state = AreaProgress(sampledAt: sample, receivedAt: receipt, pending: 1)
        XCTAssertEqual(AreaWidgetStatus(progress: state), AreaWidgetStatus(.pending))
        state.confirmedSample = sample
        state.pending = 0
        let confirmed = AreaWidgetStatus(progress: state)
        XCTAssertEqual(confirmed, AreaWidgetStatus(.confirmed, receivedAt: receipt))
        XCTAssertTrue(confirmed.save(to: prefs))
        XCTAssertFalse(confirmed.save(to: prefs))
        state.sampledAt = sample.addingTimeInterval(600)
        state.pending = 1
        XCTAssertEqual(AreaWidgetStatus(progress: state), AreaWidgetStatus(.pending, receivedAt: receipt))
        state.issue = "private diagnostic"
        XCTAssertTrue(AreaWidgetStatus(progress: state).save(to: prefs))
        XCTAssertEqual(AreaWidgetStatus.read(from: prefs), AreaWidgetStatus(.issue, receivedAt: receipt))
        let fields = try XCTUnwrap(prefs.persistentDomain(forName: suite))
        XCTAssertEqual(fields.count, 1)
        let data = try XCTUnwrap(fields.values.first as? Data)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["phase", "receivedAt"])
        XCTAssertTrue(AreaWidgetStatus(progress: nil).save(to: prefs))
        XCTAssertEqual(AreaWidgetStatus.read(from: prefs), AreaWidgetStatus(.off))
    }

    @MainActor func testNoOptInNoService() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        let t = rig.make()
        t.foreground(false)
        t.unlocked()
        t.foreground(true)
        t.retry()
        t.accept(rig.synthetic(), oneShot: false)
        let completion = await t.refreshInBackground()
        XCTAssertTrue(completion)
        XCTAssertEqual(rig.scheduler.registrations, 1)
        XCTAssertNil(rig.scheduler.due)
        XCTAssertEqual(rig.creates, 0)
        XCTAssertFalse(t.enabled)
        XCTAssertEqual(try rig.queue.progress().pending, 0)
        XCTAssertNil(rig.prefs.object(forKey: AreaTracker.preference))
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.off))
    }

    @MainActor func testTwoStageConsentStopAndRejectLateCallbacks() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        let t = rig.make()
        t.enable()
        XCTAssertEqual(rig.source.asks, 1)
        XCTAssertEqual(rig.source.requests, 0)
        XCTAssertNil(rig.prefs.object(forKey: AreaTracker.preference))
        rig.source.permission(.authorizedWhenInUse)
        try await rig.wait { t.reading }
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.waiting))
        XCTAssertEqual(rig.source.upgrades, 0)
        XCTAssertFalse(rig.source.observing)
        t.foreground(false)
        t.accept(rig.synthetic(), oneShot: false)
        XCTAssertFalse(t.reading)
        XCTAssertNil(t.progress.sampledAt)
        t.foreground(true)
        t.askForBackground()
        XCTAssertEqual(rig.source.upgrades, 1)
        rig.source.reduced = true
        rig.source.permission(.authorizedAlways)
        XCTAssertTrue(t.reduced && rig.source.observing)
        XCTAssertNotNil(rig.scheduler.due)
        t.foreground(false)
        t.accept(rig.synthetic(), oneShot: false)
        try await rig.wait { t.progress.pending == 1 && !t.sending }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.cloud.path).count, 1)
        t.accept(rig.synthetic(), oneShot: false)
        XCTAssertEqual(try rig.queue.progress().pending, 1)
        rig.source.permission(.authorizedWhenInUse)
        XCTAssertFalse(rig.source.observing)
        XCTAssertNil(rig.scheduler.due)
        t.pause()
        XCTAssertEqual(rig.source.stops, 1)
        XCTAssertNil(rig.prefs.object(forKey: AreaTracker.preference))
        t.accept(rig.synthetic(), oneShot: true)
        t.foreground(true)
        t.retry()
        XCTAssertFalse(t.enabled || t.sending || t.reading)
        let paused = rig.make()
        XCTAssertFalse(paused.enabled)
        await paused.inspectPaused()
        XCTAssertEqual(paused.progress.pending, 1)
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.off))
        XCTAssertFalse(paused.reading || paused.sending)
    }

    @MainActor func testWhenInUseOnlyAcceptsFreshForegroundFixes() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = .authorizedWhenInUse
        let t = rig.make()
        t.enable()
        defer { t.pause() }
        try await rig.wait { t.reading }
        t.foreground(false)
        let cached = rig.synthetic(accuracy: 20)
        t.accept(cached, oneShot: true)
        t.accept(cached, oneShot: false)
        _ = await t.refreshInBackground()
        XCTAssertFalse(t.reading || rig.source.observing)
        XCTAssertNil(rig.scheduler.due)
        XCTAssertEqual(rig.source.requests, 1)
        XCTAssertEqual(try rig.queue.progress().pending, 0)

        try await Task.sleep(for: .milliseconds(10))
        t.foreground(true)
        XCTAssertTrue(t.reading)
        t.accept(cached, oneShot: true)
        XCTAssertFalse(t.reading)
        XCTAssertNil(t.progress.sampledAt)
        t.retry()
        t.accept(rig.synthetic(accuracy: 12), oneShot: true)
        try await rig.wait { t.progress.pending == 1 && !t.sending }
        let fix = try rig.deliveredFix()
        XCTAssertEqual(fix.schema, .hundredMeters)
        XCTAssertEqual(fix.uncertainty, .m100)
        t.foreground(false)
        t.foreground(true)
        XCTAssertFalse(t.reading)
        XCTAssertEqual(rig.source.asks + rig.source.upgrades, 0)
        XCTAssertEqual(try rig.queue.progress().pending, 1)
    }

    @MainActor func testDowngradeToWhenInUseCancelsBackgroundFix() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = .authorizedAlways
        let t = rig.make()
        t.enable()
        defer { t.pause() }
        try await rig.wait { t.reading }
        t.foreground(false)
        t.accept(rig.synthetic(accuracy: 300), oneShot: false)
        rig.source.permission(.authorizedWhenInUse)
        t.accept(rig.synthetic(accuracy: 30), oneShot: true)
        t.requestFailed()
        XCTAssertNil(rig.scheduler.due)
        XCTAssertFalse(t.reading || rig.source.observing)
        XCTAssertEqual(try rig.queue.progress().pending, 0)
        XCTAssertEqual(rig.source.upgrades, 0)
    }

    @MainActor func testHundredMeterMovementCommitsWithoutWaitingForFinerReading() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = .authorizedAlways
        let t = rig.make()
        t.enable()
        defer { t.pause() }
        try await rig.wait { t.reading }
        t.accept(rig.synthetic(accuracy: 100), oneShot: false)
        XCTAssertFalse(t.reading)
        t.accept(rig.synthetic(accuracy: 20), oneShot: true)
        try await rig.wait { t.progress.pending == 1 && !t.sending }
        let fix = try rig.deliveredFix()
        XCTAssertEqual(fix.schema, .hundredMeters)
        XCTAssertEqual(fix.uncertainty, .m100)
        XCTAssertEqual(rig.source.requests, 1)
    }

    @MainActor func testCoarseMovementWaitsForFreshHundredMeterFix() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = .authorizedAlways
        let t = rig.make()
        t.enable()
        defer { t.pause() }
        try await rig.wait { t.reading }
        t.foreground(false)
        for _ in 0..<50 { t.accept(rig.synthetic(accuracy: 101), oneShot: false) }
        XCTAssertEqual(rig.source.requests, 1)
        XCTAssertTrue(t.reading)
        XCTAssertEqual(try rig.queue.progress().pending, 0)
        t.accept(rig.synthetic(accuracy: 90), oneShot: true)
        try await rig.wait { t.progress.pending == 1 && !t.sending }
        let fix = try rig.deliveredFix()
        XCTAssertEqual(fix.schema, .hundredMeters)
        XCTAssertEqual(fix.uncertainty, .m100)
        XCTAssertEqual(fix.cell, AreaCell(latitude: -0.00012345, longitude: 1.00098765, grid: .hundredMeters))
        XCTAssertFalse(t.reading)
    }

    @MainActor func testCoarseFallbackKeepsActualUncertaintyOnFailureOrWorseFix() async throws {
        for failed in [true, false] {
            let rig = try AreaRig()
            defer { rig.clean() }
            rig.source.status = .authorizedAlways
            let t = rig.make()
            t.enable()
            defer { t.pause() }
            try await rig.wait { t.reading }
            t.accept(rig.synthetic(accuracy: 1450), oneShot: false)
            t.accept(rig.synthetic(accuracy: 3100), oneShot: false)
            XCTAssertTrue(t.reading)
            if failed { t.requestFailed() }
            else { t.accept(rig.synthetic(accuracy: 4500), oneShot: true) }
            try await rig.wait { t.progress.pending == 1 && !t.sending }
            let fix = try rig.deliveredFix()
            XCTAssertEqual(fix.schema, .hundredMeters)
            XCTAssertEqual(fix.uncertainty, .km3)
            XCTAssertFalse(t.reading)
        }
    }

    @MainActor func testReducedPermissionUsesProvidedFixWithoutExtraRequest() async throws {
        for permission: CLAuthorizationStatus in [.authorizedWhenInUse, .authorizedAlways] {
            try await checkReducedFix(permission)
        }
    }

    @MainActor private func checkReducedFix(_ permission: CLAuthorizationStatus) async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = permission
        rig.source.reduced = true
        let t = rig.make()
        t.enable()
        defer { t.pause() }
        try await rig.wait { t.reading }
        t.accept(rig.synthetic(accuracy: 3600), oneShot: permission == .authorizedWhenInUse)
        try await rig.wait { t.progress.pending == 1 && !t.sending }
        XCTAssertFalse(t.reading)
        XCTAssertEqual(try rig.deliveredFix().uncertainty, .km10)
        XCTAssertEqual(rig.source.requests, 1)
        XCTAssertEqual(rig.source.asks + rig.source.upgrades, 0)
    }

    @MainActor func testFallbackClearedByPrecisionChangePauseOrRevocation() async throws {
        for change in 0...2 {
            let rig = try AreaRig()
            defer { rig.clean() }
            rig.source.status = .authorizedAlways
            let t = rig.make()
            t.enable()
            defer { t.pause() }
            try await rig.wait { t.reading }
            t.accept(rig.synthetic(accuracy: 1870), oneShot: false)
            XCTAssertTrue(t.reading)
            switch change {
            case 0:
                rig.source.reduced = true
                t.permissionsChanged()
            case 1: t.pause()
            default: rig.source.permission(.denied)
            }
            XCTAssertFalse(t.reading)
            t.accept(rig.synthetic(accuracy: 200), oneShot: true)
            t.requestFailed()
            await Task.yield()
            XCTAssertFalse(t.reading)
            XCTAssertEqual(try rig.queue.progress().pending, 0)
            XCTAssertNil(t.progress.sampledAt)
        }
    }

    @MainActor func testExpiredOneTimePermissionDoesNotRestartOrPrompt() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.prefs.set(Date().timeIntervalSince1970, forKey: AreaTracker.preference)
        let restored = rig.make()
        XCTAssertFalse(restored.enabled)
        XCTAssertNil(rig.prefs.object(forKey: AreaTracker.preference))
        XCTAssertEqual(rig.source.asks, 0)
        XCTAssertEqual(rig.source.requests, 0)
        XCTAssertFalse(rig.source.observing)
    }

    @MainActor func testFreshStationaryReadingHonorsIntervalWhileBackgrounded() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.source.status = .authorizedAlways
        let initial = Date().addingTimeInterval(-605)
        let first = try XCTUnwrap(AreaFix(latitude: -0.00012345, longitude: 1.00098765, accuracy: 100,
                                         at: initial, now: initial, enabledSince: initial, previous: nil))
        _ = try rig.queue.enqueue(first)
        rig.prefs.set(initial.timeIntervalSince1970, forKey: AreaTracker.preference)
        let t = rig.make()
        defer { t.pause() }
        try await rig.wait { t.reading && !t.sending }
        t.foreground(false)
        t.accept(rig.synthetic(-20, accuracy: 90), oneShot: false)
        XCTAssertEqual(t.progress.pending, 1)
        t.accept(rig.synthetic(accuracy: 304), oneShot: false)
        XCTAssertTrue(t.reading)
        XCTAssertEqual(try rig.queue.progress().pending, 1)
        t.accept(rig.synthetic(accuracy: 90), oneShot: false)
        try await rig.wait { t.progress.pending == 2 && !t.sending }
        for _ in 0..<500 { t.accept(rig.synthetic(accuracy: 90), oneShot: false) }
        XCTAssertEqual(try rig.queue.progress().pending, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.cloud.path).count, 2)
    }

    @MainActor func testDeniedAndRevokedFailClosed() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        let t = rig.make()
        t.enable()
        rig.source.permission(.denied)
        XCTAssertFalse(t.enabled)
        XCTAssertFalse(t.notice.isEmpty)
        XCTAssertEqual(rig.source.requests, 0)
        rig.source.status = .authorizedAlways
        t.enable()
        try await rig.wait { t.reading }
        rig.source.permission(.restricted)
        XCTAssertNil(rig.scheduler.due)
        XCTAssertFalse(t.enabled || t.reading || rig.source.observing)
        t.accept(rig.synthetic(), oneShot: true)
        XCTAssertEqual(try rig.queue.progress().pending, 0)
    }

    @MainActor func testOfflineRestartAndBackgroundCompletion() async throws {
        let rig = try AreaRig()
        defer { rig.clean() }
        rig.offline = true
        rig.source.status = .authorizedAlways
        let t = rig.make()
        t.enable()
        try await rig.wait { t.reading }
        t.accept(rig.synthetic(-300), oneShot: true)
        XCTAssertNil(t.progress.sampledAt)
        XCTAssertFalse(t.notice.isEmpty)
        t.retry()
        t.accept(rig.synthetic(), oneShot: true)
        try await rig.wait { !t.progress.issue.isEmpty && !t.sending }
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.issue))
        let measured = try XCTUnwrap(t.progress.sampledAt)
        XCTAssertEqual(try rig.queue.progress().pending, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.cloud.path).count, 0)
        let saved = rig.prefs.double(forKey: AreaTracker.preference)
        t.pause()
        rig.prefs.set(saved, forKey: AreaTracker.preference)
        rig.offline = false
        let count = rig.source.requests
        let restarted = rig.make()
        defer { restarted.pause() }
        try await rig.wait { restarted.progress.sampledAt != nil && !restarted.sending }
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.pending))
        XCTAssertEqual(restarted.progress.sampledAt, measured)
        XCTAssertEqual(rig.source.requests, count)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.cloud.path).count, 1)
        let response = await restarted.refreshInBackground()
        XCTAssertTrue(response)
        XCTAssertNotNil(rig.scheduler.due)
        XCTAssertEqual(rig.source.asks, 0)
        let pending = try FileManager.default.contentsOfDirectory(at: rig.cloud, includingPropertiesForKeys: nil).first!
        let (_, key) = try AreaWire.open(Data(contentsOf: pending), id: pending.deletingPathExtension().lastPathComponent,
                                         secret: rig.key, now: Date())
        let ack = AreaWire.Ack(id: pending.deletingPathExtension().lastPathComponent,
                               at: measured.addingTimeInterval(93), key: key)
        try Storage.write(AreaWire.encode(ack), pending.deletingPathExtension().appendingPathExtension("ack"))
        restarted.retry()
        try await rig.wait { restarted.progress.pending == 0 }
        XCTAssertEqual(restarted.progress.confirmedSample, measured)
        XCTAssertNotNil(restarted.progress.receivedAt)
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.confirmed, receivedAt: ack.receivedAt))
        rig.source.permission(.denied)
        XCTAssertEqual(AreaWidgetStatus.read(from: rig.prefs), AreaWidgetStatus(.off))
    }
}
