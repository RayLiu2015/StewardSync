import CloudKit
import Foundation
import XCTest
@testable import WristCore

final class AudioRetentionTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let device = UUID()
    private let fm = FileManager.default
    private var feed: Feed { Feed(base:base.appendingPathComponent("output")) }
    private var later: Date { Date().addingTimeInterval(40*86400) }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath:base.path) { try fm.removeItem(at:base) }
    }

    private struct Fixture {
        let store: Archive
        let timeline: AudioTimeline
        let journal: Journal
        var s: Session { timeline.session }
        var parts: [Clip] { timeline.clips }
        var id: UUID { s.id }
        var dir: URL { store.folder(id) }
        var audio: URL { store.audio(parts[0]) }
    }

    private func make(export: Bool = true, cloud: Bool = false, audio: Bool = true) throws -> Fixture {
        let store = try Archive(base.appendingPathComponent(UUID().uuidString))
        let capture = try Slicer(store:store,seconds:1)
        try [Float](repeating:0.01,count:8_120).withUnsafeBufferPointer { try capture.ingest($0,rate:8000) }
        try capture.mark()
        try capture.gap(600,reason:"test")
        try [Float](repeating:0,count:400).withUnsafeBufferPointer { try capture.ingest($0,rate:8000) }
        try capture.finish()
        let s = capture.session
        let dir = store.folder(s.id)
        let parts = store.clips(s.id)
        var journal = Journal()
        for (n,c) in parts.enumerated() { journal.ingest(n == 2 ? "" : "合成 \(n)",clip:c) }
        journal.edit(journal.entries[0],"保留校订的文字")
        journal.put(Event(.mark,"测试标记",parts[1],suffix:"-1"))
        try JSONEncoder().encode(journal).write(to:dir.appendingPathComponent("journal.json"))
        for name in [cloud ? "icloud-source" : "lan","transcribed"] { try Data().write(to:dir.appendingPathComponent(name)) }
        if export { try feed.write(s,journal:journal,archive:store,audio:audio) }
        return Fixture(store:store,timeline:try AudioTimeline(s,parts),journal:journal)
    }

    private func retire(_ f: Fixture, now: Date? = nil, output: Bool = true) async throws -> Bool {
        try await f.store.retireAudio(f.s,feed:feed,output:output,cloud:nil,device:device,now:now ?? later)
    }

    func testCalendarMonthAndLegacyStop() throws {
        let date = ISO8601DateFormatter()
        let zone = try XCTUnwrap(TimeZone(identifier:"Asia/Taipei"))
        for (before,expected) in [("2028-01-31T01:33:29Z","2028-02-29T01:33:29Z"),
                                  ("2027-01-31T01:33:29Z","2027-02-28T01:33:29Z"),
                                  ("2026-12-15T14:21:00Z","2027-01-15T14:21:00Z"),
                                  ("2027-04-30T15:59:59Z","2027-05-30T15:59:59Z")] {
            XCTAssertEqual(AudioRetention.oneMonth(after:try XCTUnwrap(date.date(from:before)),zone:zone),
                           date.date(from:expected))
        }
        let f = try make()
        var old = f.s
        old.finishedAt = nil
        let last = f.parts.last!
        let legacy = try XCTUnwrap(AudioRetention.expires(old,clips:f.parts))
        XCTAssertGreaterThanOrEqual(legacy,AudioRetention.oneMonth(after:last.sealedAt))
        old.finishedAt = later
        XCTAssertEqual(AudioRetention.expires(old,clips:f.parts),AudioRetention.oneMonth(after:old.finishedAt!))
        old.lastSequence = nil
        XCTAssertNil(AudioRetention.expires(old,clips:f.parts))
        XCTAssertNil(AudioRetention.expires(f.s,clips:Array(f.parts.dropLast())))
    }

    func testOnlyManagedAudioExpiresAtDeadlineAndTextIsByteIdentical() async throws {
        let f = try make()
        let exported = feed.folder(f.id)
        let deadline = try XCTUnwrap(AudioRetention.expires(f.s,clips:f.parts))
        let textFiles = ["transcript.md","notes.md","events.jsonl"].map { exported.appendingPathComponent($0) } +
            ["journal.json","session.json"].map { f.dir.appendingPathComponent($0) }
        let text = try textFiles.map { try Data(contentsOf:$0) }
        let userFile = exported.appendingPathComponent("audio/keep.txt")
        try Data("keep".utf8).write(to:userFile)
        let tooSoon = try await retire(f,now:deadline.addingTimeInterval(-0.001))
        XCTAssertFalse(tooSoon)
        XCTAssertTrue(fm.fileExists(atPath:f.audio.path))
        let didClean = try await retire(f,now:deadline)
        XCTAssertTrue(didClean)
        XCTAssertEqual(try textFiles.map { try Data(contentsOf:$0) },text)
        for c in f.parts {
            XCTAssertFalse(fm.fileExists(atPath:f.store.audio(c).path))
            XCTAssertFalse(fm.fileExists(atPath:exported.appendingPathComponent("audio/\(c.sequence)-\(c.filename)").path))
        }
        XCTAssertTrue(fm.fileExists(atPath:userFile.path))
        XCTAssertFalse(fm.fileExists(atPath:exported.appendingPathComponent("audio.json").path))
        let restored = try Archive(f.store.root)
        XCTAssertTrue(restored.audioExpired(f.id))
        XCTAssertEqual(restored.recover(),0)
        XCTAssertEqual(restored.clips(f.id),f.parts)
        XCTAssertTrue(f.s.complete(restored.clips(f.id)))
        let m = try XCTUnwrap(feed.manifest(f.id))
        XCTAssertTrue(m.complete && !m.includesAudio && m.pendingTranscription.isEmpty)
        XCTAssertNotNil(m.audioExpiredAt)
        XCTAssertEqual(m.eventCount,4)
        XCTAssertEqual(m.gaps,f.s.gaps)
        XCTAssertEqual(m.marksMS,f.s.marks)
        let again = try await retire(f)
        XCTAssertFalse(again)
        let retry = try feed.write(f.s,journal:Journal(),archive:restored,audio:true)
        XCTAssertFalse(retry.includesAudio)
        XCTAssertEqual(try textFiles.map { try Data(contentsOf:$0) },text)
        try restored.receive(f.parts[0],from:f.audio)
        XCTAssertFalse(fm.fileExists(atPath:f.audio.path))
    }

    func testOptedOutExportsAndPreviousAudioCopies() async throws {
        let local = try make(export:false)
        let ok = try await retire(local,output:false)
        XCTAssertTrue(ok)
        XCTAssertFalse(fm.fileExists(atPath:feed.folder(local.id).path))
        let converted = try feed.write(local.s,journal:local.journal,archive:local.store,audio:true)
        XCTAssertTrue(converted.complete && !converted.includesAudio && converted.eventCount == 4)
        let silent = try make(audio:false)
        let noFiles = try await retire(silent)
        XCTAssertTrue(noFiles)
        let prior = try make()
        let before = feed.folder(prior.id).appendingPathComponent("audio")
        try feed.write(prior.s,journal:prior.journal,archive:prior.store,audio:false)
        XCTAssertTrue(fm.fileExists(atPath:before.path))
        let cleaned = try await retire(prior,output:false)
        XCTAssertTrue(cleaned)
        XCTAssertFalse(fm.fileExists(atPath:before.path))
    }

    func testNeverDeletesIfUnfinishedOrTranscriptOrExportNotProven() async throws {
        for condition in ["pending","missing","failed","otherSession","text","events","manifest","audio","synthetic","transcribed","offline"] {
            let f = try make(cloud:condition == "offline")
            let exp = feed.folder(f.id)
            switch condition {
            case "pending": try Data().write(to:f.dir.appendingPathComponent("pending-import"))
            case "missing": try fm.removeItem(at:f.store.target(f.parts[2]))
            case "failed": try JSONEncoder().encode(Journal()).write(to:f.dir.appendingPathComponent("journal.json"))
            case "otherSession":
                let other = try make()
                try JSONEncoder().encode(other.journal).write(to:f.dir.appendingPathComponent("journal.json"))
            case "text": try Data().write(to:exp.appendingPathComponent("transcript.md"))
            case "events": try Data().write(to:exp.appendingPathComponent("events.jsonl"))
            case "manifest": try fm.removeItem(at:exp.appendingPathComponent("manifest.json"))
            case "audio": try Data().write(to:f.store.audio(f.parts[1]))
            case "synthetic": try Data().write(to:f.dir.appendingPathComponent("synthetic"))
            case "transcribed": try fm.removeItem(at:f.dir.appendingPathComponent("transcribed"))
            default: break
            }
            let result = try? await retire(f)
            XCTAssertNotEqual(result,true,condition)
            XCTAssertFalse(f.store.retiring(f.id),condition)
            XCTAssertTrue(fm.fileExists(atPath:f.audio.path),condition)
            XCTAssertTrue(fm.fileExists(atPath:exp.appendingPathComponent("audio.json").path),condition)
        }
    }

    func testSymlinksAndUntrustedIndexCannotRedirectDeletion() async throws {
        for name in ["audio","index","source"] {
            let f = try make()
            let exp = feed.folder(f.id)
            let other = base.appendingPathComponent(UUID().uuidString)
            if name == "index" {
                let url = exp.appendingPathComponent("audio.json")
                var rows = try JSONDecoder().decode([[String:String]].self,from:Data(contentsOf:url))
                rows[0]["path"] = "../../unrelated"
                try JSONEncoder().encode(rows).write(to:url)
            } else {
                let url = name == "source" ? f.store.target(f.parts[0]) : exp.appendingPathComponent("audio")
                try fm.moveItem(at:url,to:other)
                try fm.createSymbolicLink(at:url,withDestinationURL:other)
            }
            let result = try? await retire(f)
            XCTAssertNotEqual(result,true)
            XCTAssertTrue(fm.fileExists(atPath:f.audio.path))
            XCTAssertTrue(try XCTUnwrap(feed.manifest(f.id)).includesAudio)
        }
    }

    func testCrashAfterCommitResumesWithoutRestoringAudio() async throws {
        let f = try make()
        let receipt = try AudioRetirement(f.timeline,now:later)
        let exp = try XCTUnwrap(feed.checkedExport(f.timeline,journal:f.journal,required:true))
        try feed.retire(receipt,export:exp)
        try JSONEncoder().encode(receipt).write(to:f.dir.appendingPathComponent("audio-retired.json"))
        try fm.removeItem(at:f.audio)
        XCTAssertEqual(f.store.recover(),0)
        let restored = try await retire(f)
        XCTAssertTrue(restored)
        XCTAssertTrue(f.store.pruned(f.id))
        XCTAssertFalse(fm.fileExists(atPath:f.store.audio(f.parts[1]).path))
    }

    func testDirectWatchNeedsPinnedRouteAndAllReceipts() throws {
        let f = try make()
        try "local".write(to:f.dir.appendingPathComponent("route"),atomically:true,encoding:.utf8)
        XCTAssertThrowsError(try f.store.pruneAcknowledgedDirect(f.timeline,now:later))
        try "direct-pinned".write(to:f.dir.appendingPathComponent("route"),atomically:true,encoding:.utf8)
        try Data().write(to:f.dir.appendingPathComponent("direct-\(f.s.revision)"))
        XCTAssertThrowsError(try f.store.pruneAcknowledgedDirect(f.timeline,now:later))
        for c in f.parts { try f.store.receipt(c,"direct") }
        XCTAssertThrowsError(try f.store.pruneAcknowledgedDirect(f.timeline,now:Date()))
        try f.store.pruneAcknowledgedDirect(f.timeline,now:later)
        XCTAssertFalse(fm.fileExists(atPath:f.audio.path))
    }

    func testCloudProofRestoresMetadataAfterAllAudioIsGone() async throws {
        let f = try make(cloud:true)
        let fresh = try Archive(base.appendingPathComponent("reader"))
        let sender = PrivateSync(store:f.store)
        let reader = PrivateSync(store:fresh)
        let receipt = try AudioRetirement(f.timeline,now:later)
        var proof = try RetirementProof(receipt)
        let file = base.appendingPathComponent("timeline")
        try f.timeline.bytes.write(to:file)
        let partial = try await sender.item(proof,"retired-" + f.id.uuidString)
        partial["asset"] = CKAsset(fileURL:file)
        _ = try await reader.importRecord(partial)
        XCTAssertFalse(fresh.retiring(f.id))
        proof.removed = f.parts.count
        let retired = try await sender.item(proof,"retired-" + f.id.uuidString)
        retired["asset"] = CKAsset(fileURL:file)
        _ = try await reader.importRecord(retired)
        let header = try await sender.item(f.s,"s-\(f.id.uuidString)-\(f.s.revision)")
        _ = try await reader.importRecord(header)
        try fresh.pruneDownloadedCopies()
        XCTAssertFalse(fresh.audioExpired(f.id))
        let shared = PrivateSync.SharedState(id:f.id,lease:Lease(device:device,epoch:1),
                                             snapshot:try JSONEncoder().encode(f.journal),revision:9)
        let owner = try await sender.item(shared,"owner-" + f.id.uuidString)
        _ = try await reader.importRecord(owner)
        try fresh.pruneDownloadedCopies()
        XCTAssertFalse(fresh.pruned(f.id))
        try fresh.pruneDownloadedCopies(now:later)
        XCTAssertTrue(fresh.pruned(f.id))
        XCTAssertEqual(fresh.clips(f.id),f.parts)
        XCTAssertTrue(fresh.hasSharedTranscript(f.timeline))
        let late = try await sender.item(f.parts[0],"c-" + f.parts[0].id)
        late["asset"] = CKAsset(fileURL:f.audio)
        _ = try await reader.importRecord(late)
        XCTAssertFalse(fm.fileExists(atPath:fresh.audio(f.parts[0]).path))
        XCTAssertTrue(f.s.complete(fresh.clips(f.id)))
        let state = await reader.state(f.id)
        XCTAssertEqual(state?.snapshot,shared.snapshot)
    }

    func testOwnerAndTimelineMustMatchBeforeAnyCloudDelete() async throws {
        let f = try make(cloud:true)
        let sync = PrivateSync(store:f.store)
        let other = try make(cloud:true)
        let commit = try AudioRetirement(f.timeline,now:later)
        let proof = try RetirementProof(commit)
        XCTAssertThrowsError(try proof.verified(other.timeline))
        XCTAssertThrowsError(try AudioRetirement(f.timeline,now:Date()))
        let state = PrivateSync.SharedState(id:f.id,lease:Lease(device:device,epoch:1),
                                            snapshot:try JSONEncoder().encode(f.journal),revision:1)
        let owner = try await sync.item(state,"owner-" + f.id.uuidString)
        let header = try await sync.item(f.s,"s-\(f.id.uuidString)-\(f.s.revision)")
        try await sync.verifyOwner(owner,header:header,timeline:f.timeline,journal:f.journal,device:device)
        for (d,j) in [(UUID(),f.journal),(device,other.journal)] {
            do {
                try await sync.verifyOwner(owner,header:header,timeline:f.timeline,journal:j,device:d)
                XCTFail("must reject a different owner or transcript")
            } catch {}
        }
        let wrong = try await sync.item(other.parts[0],"c-" + f.parts[0].id)
        do {
            try await sync.verifyCloudClip(wrong,expected:f.parts[0])
            XCTFail("must reject replaced cloud clip")
        } catch {}
        XCTAssertTrue(fm.fileExists(atPath:f.audio.path))
    }

    func testWatchWithLostReceiptsCannotReuploadExpiredAudio() async throws {
        let f = try make(cloud:true)
        let watch = try Archive(base.appendingPathComponent("watch"))
        try watch.save(f.s)
        try "cloud".write(to:watch.folder(f.id).appendingPathComponent("route"),atomically:true,encoding:.utf8)
        for c in f.parts { try watch.receive(c,from:f.store.audio(c)) }
        let sync = PrivateSync(store:watch)
        let incomplete = await sync.pending()
        XCTAssertEqual(incomplete.1.count,f.parts.count)
        var proof = try RetirementProof(AudioRetirement(f.timeline,now:later))
        proof.removed = 1
        let partial = try await sync.item(proof,"retired-" + f.id.uuidString)
        let suppressed = try await sync.handleRetryProof(partial,for:f.s,now:later)
        XCTAssertTrue(suppressed)
        XCTAssertTrue(fm.fileExists(atPath:watch.audio(f.parts[0]).path))
        proof.removed = proof.count
        let final = try await sync.item(proof,"retired-" + f.id.uuidString)
        _ = try await sync.handleRetryProof(final,for:f.s,now:later)
        let finished = await sync.pending()
        XCTAssertTrue(finished.0.isEmpty && finished.1.isEmpty)
        XCTAssertTrue(watch.pruned(f.id))
        XCTAssertFalse(fm.fileExists(atPath:watch.audio(f.parts[0]).path))
        XCTAssertEqual(watch.clips(f.id),f.parts)
    }

    func testPartialReaderOnlyRemovesLocalAssetsWhenMatchingTranscriptArrives() async throws {
        let f = try make(cloud:true)
        let reader = try Archive(base.appendingPathComponent("incomplete"))
        try reader.save(f.s)
        try reader.receive(f.parts[0],from:f.audio)
        let sync = PrivateSync(store:reader)
        let receipt = try AudioRetirement(f.timeline,now:later)
        var proof = try RetirementProof(receipt)
        proof.removed = proof.count
        let file = base.appendingPathComponent("index")
        try f.timeline.bytes.write(to:file)
        let retired = try await sync.item(proof,"retired-" + f.id.uuidString)
        retired["asset"] = CKAsset(fileURL:file)
        _ = try await sync.importRecord(retired)
        let header = try await sync.item(f.s,"s-\(f.id.uuidString)-\(f.s.revision)")
        _ = try await sync.importRecord(header)
        let other = try make()
        for (index,journal) in [other.journal,f.journal].enumerated() {
            let state = PrivateSync.SharedState(id:f.id,lease:Lease(device:device,epoch:1),
                                                snapshot:try JSONEncoder().encode(journal),revision:index+1)
            try await sync.cache(state)
            try reader.pruneDownloadedCopies(now:later)
            XCTAssertEqual(fm.fileExists(atPath:reader.audio(f.parts[0]).path),index == 0)
        }
        XCTAssertEqual(reader.clips(f.id),f.parts)
        XCTAssertTrue(reader.pruned(f.id))
    }
}
