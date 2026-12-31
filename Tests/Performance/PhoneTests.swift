import XCTest
import CryptoKit
@testable import StewardPhone

final class PhoneArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneTests-" + UUID().uuidString)
    private lazy var store = ArchiveStore(root: root)
    private let now = Date(timeIntervalSinceReferenceDate: 802_335_600)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func item(_ id: Int, _ channel: ArchiveChannel = .manual, _ category: ArchiveCategory = .symptom) -> ArchiveRecord {
        ArchiveRecord(channel: channel, sourceID: "synthetic-\(id)", sourceName: "合成记录",
                      title: "Test \(id)", categories: [category], occurredAt: now.addingTimeInterval(Double(-id)),
                      timeZoneIdentifier: "Asia/Taipei", importedAt: now, updatedAt: now, text: "合成内容 \(id)")
    }

    func testDigestsAndVisibilityStayCompatible() throws {
        func old(_ input: String) -> String {
            SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        for text in ["", "abc", "核对🙂 䶮", String(repeating:"合成内容",count:2_049)] {
            XCTAssertEqual(ArchiveStore.hash(Data(text.utf8)), old(text))
            XCTAssertEqual(Transfer.digest(Data(text.utf8)), old(text))
        }
        var kept = item(7, .calendar, .plan)
        let digest = old("vita-health-planning-v1|\(kept.title.utf8.count):\(kept.title)|\(kept.text.utf8.count):\(kept.text)")
        kept.planningAssessment = .init(fingerprint: digest, decision: .init(topic: .routine, confidence: 0.95))
        var stale = item(8, .reminder, .plan)
        stale.planningAssessment = kept.planningAssessment
        var unrelated = item(9, .calendar, .plan)
        unrelated.planningAssessment = .init(fingerprint: unrelated.planningFingerprint, decision: .init(topic:.unrelated, confidence:1))
        var state = ArchiveState()
        state.records = [stale, kept, item(4), unrelated, item(11, .reminder, .plan), item(2)]
        let index = PhoneArchiveIndex(state, version: 1, now: now)
        XCTAssertEqual(index.pendingPlans, 2)
        XCTAssertEqual(index.sorted.map(\.sourceID), ["synthetic-2","synthetic-4","synthetic-7"])
        XCTAssertEqual(index.pending.map(\.sourceID), ["synthetic-2","synthetic-4"])
        XCTAssertNil(index.record(stale.id))
        XCTAssertNil(index.record(unrelated.id))
        XCTAssertEqual(index.folders[.planning]?.count,1)
        XCTAssertEqual(index.recent.overview.records.count,3)
    }

    func testSnapshotVersioningEditMergeAndDelete() async throws {
        let reader = PhoneArchiveReader()
        let initial = try await reader.read(store, after: -1)
        XCTAssertEqual(initial?.index.version,0)
        let first = item(1)
        try await store.merge(records: [first, first, item(2)], channel: .manual)
        let read = try await reader.read(store, after: 0)
        let base = try XCTUnwrap(read)
        XCTAssertEqual(base.index.sorted.count,2)
        let unchanged = try await reader.read(store, after:base.generation)
        XCTAssertNil(unchanged)
        try await store.merge(records: [first], anchors: ["anchor":Data([1])], channel: .health)
        let metadata = try await reader.read(store, after:base.generation)
        XCTAssertEqual(metadata?.index.version,base.index.version)
        XCTAssertEqual(metadata?.state.healthAnchors["anchor"],Data([1]))
        XCTAssertNotEqual(metadata?.generation,base.generation)
        try await store.edit(id:first.id, title:"Edited", category:.exercise, day:"2026-01-07",
                             text:"Updated",facts:[],verified:true)
        async let a = reader.read(store, after:base.generation)
        async let b = reader.read(store, after:base.generation)
        let copies = try await [a,b]
        for result in copies {
            XCTAssertEqual(result?.index.record(first.id)?.title,"Edited")
            XCTAssertEqual(result?.index.pending.count,1)
            XCTAssertEqual(result?.index.folders[.lifestyle]?.count,1)
            XCTAssertEqual(result?.index.record(first.id)?.revisions.count,1)
        }
        try await store.remove(id:first.id)
        let removed = try await reader.read(store, after:base.generation)
        XCTAssertNil(removed?.index.record(first.id))
        XCTAssertEqual(removed?.index.sorted.count,1)
    }

    func testRepeatedIntakeInvalidatesIndexWithoutChangingEvidence() async throws {
        let reader = PhoneArchiveReader()
        let data = Data("identical".utf8)
        let first = try await store.importMaterial(data:data, mime:"text/plain", channel:.file)
        let original = try await reader.read(store, after:-1)
        _ = try await store.importMaterial(data:data, mime:"text/plain", channel:.share)
        let next = try await reader.read(store, after:original?.generation ?? -1)
        XCTAssertEqual(next?.state.revision, original?.state.revision)
        XCTAssertNotEqual(next?.index.version, original?.index.version)
        XCTAssertEqual(next?.index.record(first.id)?.intakeOccurrences?.count,2)
        let backup = try await store.exportArchive()
        let bytes = try await PhoneFiles.read(backup, limit:1_048_576)
        let restored = ArchiveStore(root:root.appendingPathComponent("restored"))
        let restoredCount = try await restored.restoreBackup(bytes)
        XCTAssertEqual(restoredCount,1)
        let snapshot = try await PhoneArchiveReader().read(restored, after:-1)
        XCTAssertEqual(snapshot?.index.record(first.id)?.intakeOccurrences?.count,2)
        do { _ = try await PhoneFiles.read(backup, limit:1); XCTFail() }
        catch ArchiveError.oversizedFile {}
    }

    func testCombinedFiltersAndGroupedResultsRespectOriginalPredicate() throws {
        var records = (0..<150).map { item($0, $0.isMultiple(of:2) ? .health : .manual, $0.isMultiple(of:3) ? .exercise : .measurement) }
        for n in records.indices {
            records[n].verified = n.isMultiple(of: 7)
            if n.isMultiple(of:5) { records[n].occurredOn = "2026-09-17" }
            if n.isMultiple(of:2) { records[n].facts = [.init(name:"体重",value:"8",unit:"kg",evidence:"sample")] }
        }
        var state = ArchiveState()
        state.records = records.reversed()
        let index = PhoneArchiveIndex(state,version:7,now:now)
        for query in ["", "   ", " TEST 1 ", "2026-09", "合成内容", "Apple", "运动","missing",records[1].displayDate] {
            for pending in [false,true] {
                let filter = ArchiveBrowseFilter(search:query,channel:pending ? .health : nil,onlyPending:pending)
                let expected = records.filter { row in
                    (filter.channel == nil || filter.channel == row.channel) &&
                    (!pending || row.needsReview) &&
                    (filter.query.isEmpty || ([row.title,row.text,row.sourceName,row.channel.title,row.displayDate]+row.categories.map(\.title))
                      .contains { $0.localizedCaseInsensitiveContains(filter.query) })
                }
                let all = ArchiveRequest(version:7,filter:filter,scope:.all)
                let page = try all.immediate(index) ?? all.evaluate(index)
                XCTAssertEqual(page.records.map(\.id), expected.map(\.id))
                let grouped = ArchiveRequest(version:7,filter:filter,scope:.collection(.measurements))
                let metrics = try grouped.evaluate(index)
                XCTAssertEqual(metrics.records.map(\.id),expected.filter { $0.browseCollection == .measurements }.map(\.id))
                if filter.query.isEmpty {
                    XCTAssertEqual(page.folders.values.map(\.count).reduce(0,+), expected.count)
                    XCTAssertEqual(page.folders.values.map(\.pending).reduce(0,+), expected.count(where:\.needsReview))
                } else {
                    XCTAssertEqual(page.collections.values.map(\.count).reduce(0,+), expected.count)
                }
                let details = ArchiveRequest(version:7,filter:filter,scope:.records(.measurements,nil,.bodyMass))
                let values = try details.evaluate(index)
                XCTAssertEqual(values.records.map(\.id),metrics.records.filter { $0.browseMeasurement == .bodyMass }.map(\.id))
            }
        }
    }

    func testSleepChangesRetryOverlapsAndTimeAdvance() async throws {
        let reader = SleepReader()
        func data(_ start: Double, _ end: Double) throws -> Data {
            try JSONSerialization.data(withJSONObject:["start":VitaDate.string(now.addingTimeInterval(start)),
                "end":VitaDate.string(now.addingTimeInterval(end)),"stage":3], options:.sortedKeys)
        }
        var a = item(1,.health,.sleep)
        var b = item(2,.health,.sleep)
        a.facts = [.init(name:"片段时长",value:"30",unit:"分钟",evidence:"sample")]
        b.facts = a.facts
        a.originalBlob = try await store.saveBlob(data(-3600,-1800))
        let raw = try data(-2400,0)
        b.originalBlob = ArchiveStore.hash(raw)
        let incomplete = try await reader.load([a,b],now:now,store:store)
        XCTAssertEqual(incomplete.unreadableCount,1)
        XCTAssertNil(incomplete.summary?.asleepSeconds)
        _ = try await store.saveBlob(raw)
        let complete = try await reader.load([b,a],now:now,store:store)
        XCTAssertEqual(complete.summary?.asleepSeconds,3600)
        XCTAssertEqual(complete.records.map(\.id),[b.id,a.id])
        b.originalBlob = try await store.saveBlob(data(300,900))
        let replaced = try await reader.load([a,b],now:now,store:store)
        XCTAssertEqual(replaced.summary?.asleepSeconds,1800)
        let later = try await reader.load([a,b],now:now.addingTimeInterval(901),store:store)
        XCTAssertEqual(later.summary?.asleepSeconds,2400)
        let deleted = try await reader.load([b],now:now.addingTimeInterval(901),store:store)
        XCTAssertEqual(deleted.summary?.asleepSeconds,600)
        let removed = try await reader.load([],now:now,store:store)
        XCTAssertNil(removed.summary)
    }

    func testSleepFormatsAndBatchBoundaries() async throws {
        let reader = SleepReader()
        var records = [ArchiveRecord]()
        let start = now.addingTimeInterval(-3600)
        for n in 0..<113 {
            var record = item(n,.health,.sleep)
            record.facts = [.init(name:"片段时长",value:"1",unit:"分钟",evidence:"sample")]
            let t = start.addingTimeInterval(Double(n * 10))
            let bytes = try JSONSerialization.data(withJSONObject:[
                "start":VitaDate.string(t),"end":VitaDate.string(t.addingTimeInterval(10)),"stage":3])
            record.originalBlob = try await store.saveBlob(bytes)
            records.append(record)
        }
        let loaded = try await reader.load(records, now:now, store:store)
        XCTAssertEqual(loaded.unreadableCount,0)
        XCTAssertEqual(loaded.summary?.asleepSeconds,1130)
        XCTAssertEqual(loaded.records.map(\.id),records.map(\.id))
        for (a,b) in [("2025-10-03T01:00:00.200Z","2025-10-03T01:00:10.400Z"),
                       ("2025-10-03T08:00:00+08:00","2025-10-03T08:00:10+08:00"),
                       ("2025-10-03T08:00:00.200+08:00","2025-10-03T08:00:10.400+08:00")] {
            let bytes = try JSONSerialization.data(withJSONObject:["start":a,"end":b,"stage":3])
            let sleep = try await ArchiveRecentSleep.load(records:[records[0]]) { _ in bytes }
            let fallback = ISO8601DateFormatter()
            let oldStart = try XCTUnwrap(VitaDate.iso8601.date(from:a) ?? fallback.date(from:a))
            let oldEnd = try XCTUnwrap(VitaDate.iso8601.date(from:b) ?? fallback.date(from:b))
            let row = try XCTUnwrap(sleep.intervals.first)
            XCTAssertEqual(row.start.timeIntervalSince(oldStart),0,accuracy:0.000001)
            XCTAssertEqual(row.end.timeIntervalSince(oldEnd),0,accuracy:0.000001)
        }
    }
}
