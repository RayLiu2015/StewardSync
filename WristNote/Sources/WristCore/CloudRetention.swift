import CloudKit
import Foundation

/// The private zone already supports VoiceItem.payload and VoiceItem.asset.
/// Retire only c-* records. A retired-* record holds a compact proof and a
/// metadata-only timeline for new readers. Never rewrite or delete owner-* (text).
struct RetirementProof: Codable, Equatable {
    static let pageSize = 100
    let version: Int
    let id: UUID
    let sha256: String
    let count: Int
    let retiredAt: Date
    let zone: TimeZone
    var removed: Int
    var finished: Bool { removed == count }
    func page(limit: Int = Self.pageSize) -> Range<Int> { removed..<min(removed + limit,count) }

    init(_ receipt: AudioRetirement) throws {
        guard receipt.valid else { throw Failure.invalid }
        version = 1
        id = receipt.id
        sha256 = try digest(receipt.timeline.bytes)
        count = receipt.timeline.clips.count
        retiredAt = receipt.retiredAt
        zone = receipt.zone
        removed = 0
    }

    func verified(_ timeline: AudioTimeline) throws -> AudioRetirement {
        guard version == 1, id == timeline.id, count == timeline.clips.count, removed >= 0, removed <= count,
              sha256 == (try digest(timeline.bytes)) else { throw Failure.conflict }
        return try AudioRetirement(timeline,now:retiredAt,zone:zone)
    }
}

extension PrivateSync {
    func proof(_ record: CKRecord) throws -> RetirementProof {
        guard record.recordType == "VoiceItem", let bytes = record["payload"] as? Data else { throw Failure.invalid }
        let value = try JSONDecoder().decode(RetirementProof.self,from:bytes)
        guard record.recordID == rid("retired-" + value.id.uuidString) else { throw Failure.invalid }
        return value
    }

    func acceptRetirement(_ record: CKRecord) throws {
        let header = try proof(record)
        guard header.finished, !store.deleted(header.id), !store.pruned(header.id) else { return }
        guard let url = (record["asset"] as? CKAsset)?.fileURL else { throw Failure.invalid }
        let timeline = try JSONDecoder().decode(AudioTimeline.self,from:Data(contentsOf:url))
        let receipt = try header.verified(timeline)
        guard !store.flag(header.id,"lan"), !store.flag(header.id,"synthetic"), !store.flag(header.id,"route"),
              store.session(header.id).map({ $0.source == timeline.session.source }) ?? true
        else { throw Failure.conflict }
        // Arrival order is arbitrary. Defer unlinking until both the matching
        // stop header and the committed transcript snapshot are present.
        try privateDirectory(store.folder(header.id))
        try JSONEncoder().encode(receipt).write(to:store.folder(header.id).appendingPathComponent("remote-retirement.json"),
                                                options:.atomic)
    }

    #if os(macOS)
    func verifyOwner(_ owner: CKRecord, header: CKRecord, timeline: AudioTimeline, journal: Journal, device: UUID) throws {
        let s = timeline.session
        let current = try readState(owner)
        guard owner.recordType == "VoiceItem", current.id == s.id, current.lease.device == device,
              let snapshot = current.snapshot, timeline.recognizes(journal),
              try JSONDecoder().decode(Journal.self,from:snapshot).sourceEvents == journal.sourceEvents,
              header.recordType == "VoiceItem", header.recordID == rid("s-\(s.id.uuidString)-\(s.revision)"),
              let bytes = header["payload"] as? Data, try JSONDecoder().decode(Session.self,from:bytes) == s
        else { throw Failure.stale }
    }

    func verifyCloudClip(_ record: CKRecord, expected: Clip) throws {
        guard record.recordID == rid("c-" + expected.id), record.recordType == "VoiceItem",
              let bytes = record["payload"] as? Data,
              try JSONDecoder().decode(Clip.self,from:bytes) == expected else { throw Failure.conflict }
    }

    func retireCloud(_ timeline: AudioTimeline, journal: Journal, device: UUID, now: Date) async throws -> AudioRetirement {
        guard !busy else { throw Failure.unavailable }
        busy = true
        defer { busy = false }
        do {
            var receipt = try AudioRetirement(timeline,now:now)
            try await connect()
            let s = timeline.session
            let id = rid("retired-" + s.id.uuidString)
            let stop = try await db.record(for:rid("s-\(s.id.uuidString)-\(s.revision)"))
            let temporary = store.root.appendingPathComponent(".timeline-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:temporary) }
            var record: CKRecord
            var header: RetirementProof
            do {
                record = try await db.record(for:id)
                header = try proof(record)
                receipt = try header.verified(timeline)
                guard let url = (record["asset"] as? CKAsset)?.fileURL,
                      try JSONDecoder().decode(AudioTimeline.self,from:Data(contentsOf:url)) == timeline
                else { throw Failure.invalid }
            } catch let error as CKError where error.code == .unknownItem {
                header = try RetirementProof(receipt)
                record = try item(header,id.recordName)
                try timeline.bytes.write(to:temporary,options:.withoutOverwriting)
                record["asset"] = CKAsset(fileURL:temporary)
            }

            // Each page is one conditional, atomic transaction in the same
            // custom zone. A lost reply resumes from the server's saved cursor.
            repeat {
                try Task.checkCancellation()
                guard store.session(s.id) == s, !store.flag(s.id,"pending-import"),
                      !store.flag(s.id,"lan"), store.flag(s.id,"icloud-source") else { throw Failure.stale }
                let owner = try await db.record(for:rid("owner-" + s.id.uuidString))
                try verifyOwner(owner,header:stop,timeline:timeline,journal:journal,device:device)
                if header.finished { break }
                // Exercise multi-page recovery with just two synthetic clips in the test zone.
                let page = header.page(limit:zone.zoneName.hasPrefix("WristNoteTest-") ? 1 : RetirementProof.pageSize)
                let clips = timeline.clips[page]
                let keys = clips.map { rid("c-" + $0.id) }
                let existing = try await db.records(for:keys,desiredKeys:["payload"])
                for (key,clip) in zip(keys,clips) {
                    guard let result = existing[key] else { throw Failure.unavailable }
                    try verifyCloudClip(result.get(),expected:clip)
                }
                try Task.checkCancellation()
                header.removed = page.upperBound
                record["payload"] = try JSONEncoder().encode(header) as NSData
                let change = try await db.modifyRecords(saving:[record],deleting:keys,
                                                       savePolicy:.ifServerRecordUnchanged,atomically:true)
                guard let saved = change.saveResults[id] else { throw Failure.unavailable }
                record = try saved.get()
                guard try proof(record) == header else { throw Failure.invalid }
                for key in keys {
                    guard let result = change.deleteResults[key] else { throw Failure.unavailable }
                    try result.get()
                }
            } while !header.finished
            return receipt
        } catch {
            if error is CKError { _ = failed(error) }
            throw error
        }
    }
    #endif

    // Only an identical, stopped cloud recording can consume a retirement proof.
    // A partially committed cloud page also blocks retransmission of removed clips.
    func handleRetryProof(_ record: CKRecord, for s: Session, now: Date) throws -> Bool {
        let header = try proof(record)
        let route = try String(contentsOf:store.folder(s.id).appendingPathComponent("route"),encoding:.utf8)
        guard header.id == s.id, route == "cloud", store.session(s.id) == s,
              !store.flag(s.id,"synthetic") else { throw Failure.conflict }
        let timeline = try AudioTimeline(s,store.recordedClips(s.id))
        let receipt = try header.verified(timeline)
        if header.finished && receipt.retiredAt <= now { try store.pruneLocal(receipt) }
        return true
    }

    func checkExpiredRetries(_ headers: [Session], clips: [Clip], now: Date) async throws -> Set<UUID> {
        let ids = Set(headers.map(\.id) + clips.map(\.session))
        let expired = ids.compactMap { store.session($0) }.filter { store.due($0,now:now) }
        guard !expired.isEmpty else { return [] }
        let keys = expired.map { rid("retired-" + $0.id.uuidString) }
        let records = try await db.records(for:keys,desiredKeys:["payload"])
        var skip = Set<UUID>()
        for (session,key) in zip(expired,keys) {
            guard let value = records[key] else { throw Failure.unavailable }
            do {
                if try handleRetryProof(value.get(),for:session,now:now) { skip.insert(session.id) }
            } catch let e as CKError where e.code == .unknownItem { continue }
        }
        return skip
    }

    // Cached iPhone sessions may have been downloaded only in part. Fetch
    // metadata for these IDs alone, never opt the phone into new recordings.
    public func refreshCachedRetirements(now: Date = Date()) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        let candidates = store.sessions().filter {
            !store.pruned($0.id) && store.flag($0.id,"icloud-source") && !store.flag($0.id,"route") &&
            !store.flag($0.id,"lan") && !store.flag($0.id,"synthetic") &&
            now >= AudioRetention.oneMonth(after:$0.started)
        }
        guard !candidates.isEmpty else { return }
        do {
            try await connect()
            for start in stride(from:0,to:candidates.count,by:50) {
                try Task.checkCancellation()
                let keys = candidates[start..<min(start+50,candidates.count)].map { rid("retired-" + $0.id.uuidString) }
                let results = try await db.records(for:keys)
                for key in keys {
                    guard let record = try? results[key]?.get(), let header = try? proof(record),
                          header.finished, header.retiredAt <= now else { continue }
                    try acceptRetirement(record)
                    guard let receipt = store.remoteRetirement(header.id) ?? store.retirement(header.id) else { continue }
                    let s = receipt.timeline.session
                    if store.session(s.id) != s {
                        let stop = try await db.record(for:rid("s-\(s.id.uuidString)-\(s.revision)"))
                        _ = try importRecord(stop)
                    }
                    if !store.hasSharedTranscript(receipt.timeline) {
                        _ = try importRecord(try await db.record(for:rid("owner-" + s.id.uuidString)))
                    }
                }
                try store.pruneDownloadedCopies(now:now)
            }
        } catch {
            if error is CKError { _ = failed(error) }
        }
    }

    /// The watch reads only small proofs, never transcripts or audio assets.
    public func pruneConfirmedWatchCopies(now: Date = Date()) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let candidates = store.sessions().filter { store.due($0,now:now) }
        var pending = [CKRecord.ID:AudioTimeline]()
        for session in candidates {
            let id = session.id
            if Task.isCancelled { return }
            guard !store.flag(id,"lan") else { continue }
            if let receipt = store.retirement(id) {
                try? store.pruneLocal(receipt,remote:true)
                continue
            }
            guard let timeline = try? AudioTimeline(session,store.recordedClips(id)),
                  (try? AudioRetirement(timeline,now:now)) != nil else { continue }
            let route = try? String(contentsOf:store.folder(id).appendingPathComponent("route"),encoding:.utf8)
            if route?.hasPrefix("direct-") == true {
                // A pinned LAN session must never be sent to iCloud.
                try? store.pruneAcknowledgedDirect(timeline,now:now)
                continue
            }
            guard route == "cloud", store.flag(id,"sent-\(session.revision)"),
                  timeline.clips.allSatisfy({ store.has($0,"cloud") }) else { continue }
            pending[rid("retired-" + id.uuidString)] = timeline
        }
        guard !pending.isEmpty else { return }
        do {
            try await connect()
            while !pending.isEmpty {
                try Task.checkCancellation()
                let keys = Array(pending.keys.prefix(50))
                let records = try await db.records(for:keys,desiredKeys:["payload"])
                for key in keys {
                    guard let timeline = pending.removeValue(forKey:key), let record = try? records[key]?.get(),
                          let header = try? proof(record), header.finished,
                          let receipt = try? header.verified(timeline), now >= receipt.retiredAt else { continue }
                    try store.pruneLocal(receipt)
                }
            }
        } catch {
            if error is CKError { _ = failed(error) }
        }
    }
}

extension Archive {
    func hasSharedTranscript(_ timeline: AudioTimeline) -> Bool {
        let id = timeline.id
        guard flag(id,"icloud-source"), !flag(id,"lan"), !flag(id,"route"),
              let data = try? Data(contentsOf:folder(id).appendingPathComponent("shared.json")),
              let state = try? JSONDecoder().decode(PrivateSync.SharedState.self,from:data),
              state.id == id, let snapshot = state.snapshot,
              let journal = try? JSONDecoder().decode(Journal.self,from:snapshot)
        else { return false }
        return timeline.recognizes(journal)
    }

    func pruneDownloadedCopies(now: Date = Date()) throws {
        for s in sessions() where !pruned(s.id) && retiring(s.id) {
            guard let receipt = retirement(s.id) ?? remoteRetirement(s.id),
                  receipt.timeline.session == s, now >= receipt.retiredAt, hasSharedTranscript(receipt.timeline) else { continue }
            try pruneLocal(receipt,remote:true)
        }
    }

    public func pruneDirectWatchCopies(now: Date = Date()) {
        for s in retentionCandidates(now:now) {
            guard let timeline = try? AudioTimeline(s,recordedClips(s.id)) else { continue }
            try? pruneAcknowledgedDirect(timeline,now:now)
        }
    }

    func pruneAcknowledgedDirect(_ timeline: AudioTimeline, now: Date) throws {
        let s = timeline.session
        let route = try String(contentsOf:folder(s.id).appendingPathComponent("route"),encoding:.utf8)
        guard route.hasPrefix("direct-"), flag(s.id,"direct-\(s.revision)"),
              timeline.clips.allSatisfy({ has($0,"direct") }) else { throw Failure.unavailable }
        try pruneLocal(AudioRetirement(timeline,now:now))
    }
}
