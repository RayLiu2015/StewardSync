import Foundation
import CloudKit
import XCTest
@testable import WristCore

final class CloudSyncTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:base.path) { try FileManager.default.removeItem(at:base) }
    }

    private func session(_ store:Archive, route:String?) throws -> Slicer {
        let capture = try Slicer(store:store,seconds:1)
        if let route {
            try route.write(to:store.folder(capture.session.id).appendingPathComponent("route"),
                            atomically:true,encoding:.utf8)
        }
        try [Float](repeating:0.01,count:8_201).withUnsafeBufferPointer { try capture.ingest($0,rate:8000) }
        return capture
    }

    func testCloudBuildOverridesOldPairingOnlyForNewSessions() {
        for previous in ["direct","local","cloud",nil] {
            XCTAssertEqual(CaptureDestination.mode(cloud:true,pinned:true,previous:previous),"cloud")
            XCTAssertEqual(CaptureDestination.mode(cloud:true,pinned:false,previous:previous),"cloud")
        }
        XCTAssertEqual(CaptureDestination.mode(cloud:false,pinned:true,previous:"cloud"),"direct")
        XCTAssertEqual(CaptureDestination.mode(cloud:false,pinned:false,previous:"cloud"),"local")
    }

    func testOldRoutesAndMissingRoutesAreNotUploaded() async throws {
        let store = try Archive(base)
        for route in ["local","direct-pinned","direct-old",nil] {
            try session(store,route:route).finish()
        }
        let active = try session(store,route:"cloud")
        let sync = PrivateSync(store:store)
        let (headers,clips) = await sync.pending()
        XCTAssertEqual(headers,[active.session])
        XCTAssertEqual(clips,store.clips(active.session.id))
        XCTAssertEqual(clips.count,1)
        let clip = try XCTUnwrap(clips.first)
        try store.receipt(clip,"direct")
        let (_,afterLAN) = await sync.pending()
        XCTAssertEqual(afterLAN,[clip])
        XCTAssertFalse(store.has(clip,"cloud"))
    }

    func testSealedTailAndHeaderSurviveRelaunchUntilConfirmedSeparately() async throws {
        let store = try Archive(base)
        let capture = try session(store,route:"cloud")
        let id = capture.session.id
        let dir = store.folder(id)
        let clip = try XCTUnwrap(store.clips(id).first)
        try store.receipt(clip,"cloud")
        try Data().write(to:dir.appendingPathComponent("sent-0"))
        try capture.mark()
        try capture.gap(1000,reason:"synthetic")
        try capture.finish()
        let sync = PrivateSync(store:try Archive(base))
        let (headers,tail) = await sync.pending()
        XCTAssertEqual(headers,[capture.session])
        XCTAssertEqual(tail.map(\.frames),[201])
        try store.receipt(XCTUnwrap(tail.first),"cloud")
        let (pending,received) = await sync.pending()
        XCTAssertTrue(received.isEmpty)
        XCTAssertEqual(pending,[capture.session])
        try Data().write(to:dir.appendingPathComponent("sent-\(capture.session.revision)"))
        let (complete,_) = await sync.pending()
        XCTAssertTrue(complete.isEmpty)
    }

    func testSecondShortSessionStillQueuesEveryClipAndStopOnRelaunch() async throws {
        let a = try Archive(base)
        let first = try session(a,route:"cloud")
        try first.finish()
        for part in a.clips(first.session.id) { try a.receipt(part,"cloud") }
        try Data().write(to:a.folder(first.session.id).appendingPathComponent("sent-\(first.session.revision)"))
        let second = try Slicer(store:a)
        try "cloud".write(to:a.folder(second.session.id).appendingPathComponent("route"),atomically:true,encoding:.utf8)
        let signal = [Float](repeating:0.015,count:48_000)
        for _ in 0..<37 { try signal.withUnsafeBufferPointer { try second.ingest($0,rate:48_000) } }
        try signal.prefix(38_400).withUnsafeBufferPointer { try second.ingest($0,rate:48_000) }
        try second.finish()
        let sync = PrivateSync(store:try Archive(base))
        let (headers,clips) = await sync.pending()
        XCTAssertEqual(headers,[second.session])
        XCTAssertEqual(clips.map(\.sequence).sorted(),Array(0...4))
        XCTAssertTrue(second.session.complete(clips))
        for part in clips { try a.receipt(part,"cloud") }
        let missingHeader = await sync.hasPendingUpload()
        XCTAssertTrue(missingHeader)
        try Data().write(to:a.folder(second.session.id).appendingPathComponent("sent-\(second.session.revision)"))
        let pending = await sync.hasPendingUpload()
        XCTAssertFalse(pending)
    }

    func testUploadSurvivesAppExitWithoutOverwritingRemoteRecords() {
        let record = CKRecord(recordType:"VoiceItem")
        let operation = PrivateSync.uploadOperation([record])
        XCTAssertEqual(operation.recordsToSave?.map(\.recordID),[record.recordID])
        XCTAssertEqual(operation.savePolicy,.ifServerRecordUnchanged)
        XCTAssertFalse(operation.isAtomic)
        XCTAssertTrue(operation.configuration.isLongLived)
        XCTAssertEqual(operation.configuration.qualityOfService,.userInitiated)
        XCTAssertGreaterThan(operation.configuration.timeoutIntervalForRequest,0)
        XCTAssertGreaterThan(operation.configuration.timeoutIntervalForResource,operation.configuration.timeoutIntervalForRequest)
    }

    func testLateAudioAndChangedLeaseAreProcessed() throws {
        let store = try Archive(base)
        let capture = try session(store,route:"cloud")
        let lease = Lease(device:UUID(),epoch:1)
        let head = store.clips(capture.session.id)
        let open = CloudProgress(session:capture.session,clips:head,lease:lease)
        try capture.finish()
        let closed = CloudProgress(session:capture.session,clips:head,lease:lease)
        let clips = store.clips(capture.session.id)
        XCTAssertNotEqual(open,closed)
        XCTAssertNotEqual(closed,CloudProgress(session:capture.session,clips:clips,lease:lease))
        XCTAssertNotEqual(closed,CloudProgress(session:capture.session,clips:head,lease:lease.handoff(lease.device)))
        XCTAssertEqual(closed,CloudProgress(session:capture.session,clips:head,lease:lease))
    }

    func testUnconfiguredBuildKeepsEverythingPending() async throws {
        XCTAssertFalse(PrivateSync.configured)
        let store = try Archive(base)
        let capture = try session(store,route:"cloud")
        try capture.finish()
        let result = await PrivateSync(store:store).upload()
        XCTAssertNotNil(result.retryAfter)
        let (headers,clips) = await PrivateSync(store:store).pending()
        XCTAssertEqual(headers,[capture.session])
        XCTAssertEqual(clips.count,2)
    }

    func testRejectsDifferentZoneAndAudioWithWrongDigest() async throws {
        let source = try Archive(base.appendingPathComponent("source"))
        let destination = try Archive(base.appendingPathComponent("destination"))
        let capture = try session(source,route:"cloud")
        try capture.finish()
        let id = capture.session.id
        let clips = source.clips(id)
        let probe = UUID()
        let sender = PrivateSync(store:source,probe:probe)
        let receiver = PrivateSync(store:destination)
        let record = try await sender.item(clips[0],"c-" + clips[0].id)
        record["asset"] = CKAsset(fileURL:source.audio(clips[0]))
        XCTAssertEqual(record.recordID.zoneID,PrivateSync.probeZone(probe))
        do {
            _ = try await receiver.importRecord(record)
            XCTFail("A probe must never enter the recording zone")
        } catch Failure.invalid {}
        XCTAssertNil(destination.session(id))

        let collision = try await sender.item(clips[0],"c-" + clips[0].id)
        collision["asset"] = CKAsset(fileURL:source.audio(clips[1]))
        do {
            try await sender.verifyDuplicate(record,collision)
            XCTFail("A matching header must not acknowledge different audio")
        } catch Failure.invalid {}
        XCTAssertFalse(source.has(clips[0],"cloud"))
    }

    func testServerDelaySurvivesNewBatchesAndRelaunch() async throws {
        let archive = try Archive(base)
        let first = PrivateSync(store:archive)
        let limit = NSError(domain:CKErrorDomain,code:CKError.Code.serverRejectedRequest.rawValue,
                            userInfo:[CKErrorRetryAfterKey:1700])
        let message = await first.failed(limit)
        XCTAssertTrue(message.contains("暂缓"))
        let capture = try session(archive,route:"cloud")
        try capture.finish()
        let second = PrivateSync(store:try Archive(base))
        let result = await second.upload()
        XCTAssertGreaterThan(result.retryAfter ?? 0,1690)
        let pull = await second.pull()
        XCTAssertGreaterThan(pull.retryAfter ?? 0,1690)
        XCTAssertEqual(pull.message,message)
        let (headers,parts) = await second.pending()
        XCTAssertEqual(headers,[capture.session])
        XCTAssertEqual(parts.count,2)
    }

    func testCloudKitRecordsToFeedWithReorderedDuplicateAndDeletedAudio() async throws {
        let watch = try Archive(base.appendingPathComponent("watch"))
        let mac = try Archive(base.appendingPathComponent("mac"))
        let feed = Feed(base:base.appendingPathComponent("demo"))
        let capture = try session(watch,route:"cloud")
        try capture.mark()
        try capture.gap(900,reason:"synthetic")
        try capture.finish()
        let id = capture.session.id
        let parts = watch.clips(id)
        let sender = PrivateSync(store:watch)
        let receiver = PrivateSync(store:mac)
        let header = try await sender.item(capture.session,"s-\(id.uuidString)-\(capture.session.revision)")
        let tail = try await sender.item(parts[1],"c-" + parts[1].id)
        tail["asset"] = CKAsset(fileURL:watch.audio(parts[1]))
        let first = try await sender.item(parts[0],"c-" + parts[0].id)
        first["asset"] = CKAsset(fileURL:watch.audio(parts[0]))
        _ = try await receiver.importRecord(tail)
        _ = try await receiver.importRecord(header)
        _ = try await receiver.importRecord(tail)
        XCTAssertEqual(mac.session(id)?.missing(mac.clips(id)),[0])
        _ = try await receiver.importRecord(first)
        try await sender.verifyDuplicate(first,first)
        XCTAssertEqual(mac.clips(id),parts)
        XCTAssertTrue(FileManager.default.fileExists(atPath:mac.folder(id).appendingPathComponent("icloud-source").path))
        var journal = Journal()
        for c in parts { journal.ingest("合成样本",clip:c) }
        let report = try feed.write(XCTUnwrap(mac.session(id)),journal:journal,archive:mac,audio:true,clips:mac.clips(id))
        XCTAssertTrue(report.complete && report.includesAudio)
        XCTAssertEqual(report.marksMS,capture.session.marks)
        XCTAssertEqual(report.gaps,capture.session.gaps)
        try mac.remove(id)
        _ = try await receiver.importRecord(first)
        _ = try await receiver.importRecord(header)
        XCTAssertNil(mac.session(id))
    }
}
