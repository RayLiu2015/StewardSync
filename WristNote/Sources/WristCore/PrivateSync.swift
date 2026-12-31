import Foundation
import CloudKit

public struct Lease: Codable, Equatable, Sendable {
    public let device: UUID
    public let epoch: Int
    public init(device: UUID, epoch: Int) { self.device = device; self.epoch = epoch }
    public func handoff(_ to: UUID) -> Lease { Lease(device:to,epoch:epoch + 1) }
    public func require(_ expected: Lease) throws { if self != expected { throw Failure.stale } }
}

/// Only affects new sessions. Local recordings and pinned HTTPS queues keep their routes.
public enum CaptureDestination {
    public static func mode(cloud:Bool, pinned:Bool, previous:String?) -> String {
        if cloud { return "cloud" }
        if pinned || previous == "direct" { return "direct" }
        return "local"
    }
}

/// Audio is immutable and append-only. A late clip or a header revision
/// requires work even when the watch has already delivered its stop record.
public struct CloudProgress: Equatable, Sendable {
    private let session: Session
    private let count: Int
    private let lease: Lease
    public init(session:Session, clips:[Clip], lease:Lease) {
        self.session = session; count = clips.count; self.lease = lease
    }
}

public struct CloudUpload: Sendable {
    public let message: String
    public let more: Bool
    public let retryAfter: TimeInterval?
    init(_ message:String, more:Bool = false, retryAfter:TimeInterval? = nil) {
        self.message = message; self.more = more; self.retryAfter = retryAfter
    }
}

public struct CloudPull: Sendable {
    public let message: String
    public let success: Bool
    public let quarantined: Bool
    public let more: Bool
    public let retryAfter: TimeInterval?
    init(_ message:String, success:Bool = false, quarantined:Bool = false, more:Bool = false,
         retryAfter:TimeInterval? = nil) {
        self.retryAfter = retryAfter
        self.message = message; self.success = success; self.quarantined = quarantined; self.more = more
    }
}

// No CKContainer is constructed in the local build.
public actor PrivateSync {
    public static var identifier: String { Bundle.main.object(forInfoDictionaryKey:"WristContainer") as? String ?? "" }
    public static var configured: Bool {
        #if targetEnvironment(simulator)
        if CommandLine.arguments.contains("--synthetic-wrist-retention") { return false }
        #endif
        return identifier.hasPrefix("iCloud.")
    }
    let store: Archive
    let zone: CKRecordZone.ID
    private lazy var container = CKContainer(identifier:Self.identifier)
    var db: CKDatabase { container.privateCloudDatabase }
    private var ready = false
    private var failures = 0
    private var after = Date.distantPast
    private var servicePause = Date.distantPast
    private var pauseFile: URL { store.root.appendingPathComponent("cloud-retry") }
    var busy = false
    public init(store:Archive) {
        self.store = store
        zone = CKRecordZone.ID(zoneName:"WristNoteV1",ownerName:CKCurrentUserDefaultName)
        if let data = try? Data(contentsOf:store.root.appendingPathComponent("cloud-retry")),
           let date = try? JSONDecoder().decode(Date.self,from:data), date > Date() {
            servicePause = date
            after = date
        }
    }
    // A signed development probe uses a separate, disposable zone for every run.
    init(store:Archive, probe:UUID) {
        self.store = store
        zone = Self.probeZone(probe)
    }
    static func probeZone(_ id:UUID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName:"WristNoteTest-" + id.uuidString,ownerName:CKCurrentUserDefaultName)
    }

    public func authorize() async throws { try await connect() }
    func connect() async throws {
        guard Self.configured, Date() >= after else { throw Failure.unavailable }
        if servicePause != .distantPast {
            servicePause = .distantPast
            try? FileManager.default.removeItem(at:pauseFile)
        }
        guard try await container.accountStatus() == .available else { throw Failure.unavailable }
        let owner = try await container.userRecordID()
        let account = Data(digest(Data((Self.identifier + owner.recordName).utf8)).utf8)
        let marker = store.root.appendingPathComponent("account")
        if FileManager.default.fileExists(atPath:marker.path) {
            guard try Data(contentsOf:marker) == account else { throw Failure.stale }
        } else { try account.write(to:marker,options:.withoutOverwriting) }
        if !ready {
            do { _ = try await db.recordZone(for:zone) }
            catch let e as CKError where e.code == .zoneNotFound || e.code == .unknownItem {
                _ = try await db.save(CKRecordZone(zoneID:zone))
            }
            ready = true
        }
    }
    func failed(_ error: Error) -> String {
        if case Failure.stale = error { return "账户或处理权已变化，已隔离" }
        if case Failure.conflict = error { return "片段冲突，请检查" }
        let ck = error as? CKError
        if ck?.code == .zoneNotFound { ready = false }
        // CloudKit can include Retry-After even on a serverRejectedRequest.
        // Preserve that deadline across watch suspension and application relaunch.
        let requested = ck?.retryAfterSeconds ??
            ((error as NSError).userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue ?? 0
        if requested > 0, requested.isFinite {
            let deadline = Date().addingTimeInterval(requested + 1)
            if deadline > servicePause {
                servicePause = deadline
                after = max(after,deadline)
                try? JSONEncoder().encode(deadline).write(to:pauseFile,options:.atomic)
            }
        }
        if servicePause > Date() {
            return "云端暂缓，约 " + servicePause.formatted(date:.omitted,time:.shortened) + " 重试"
        }
        if Date() >= after {
            failures = min(failures+1,8)
            let wait = max(ck?.code == .requestRateLimited ? 60 : 0,pow(2,Double(failures)))
            after = Date().addingTimeInterval(wait + Double.random(in:0...3))
        }
        switch (error as? CKError)?.code {
        case .badContainer, .missingEntitlement: return "云容器未就绪，待重试"
        case .serverRejectedRequest: return "云端请求失败，将自动重试"
        case .quotaExceeded: return "iCloud 空间不足，已保留本机副本"
        case .notAuthenticated: return "请检查 iCloud 登录状态"
        default: return "同步待重试 · 已留在本机"
        }
    }
    func rid(_ key:String) -> CKRecord.ID { .init(recordName:key,zoneID:zone) }
    func item<T:Encodable>(_ value:T,_ key:String) throws -> CKRecord {
        let r = CKRecord(recordType:"VoiceItem",recordID:rid(key))
        r["payload"] = try JSONEncoder().encode(value) as NSData
        return r
    }
    func pending() -> ([Session],[Clip]) {
        let all = store.sessions().filter {
            !store.retiring($0.id) && (try? String(contentsOf:store.folder($0.id).appendingPathComponent("route"),encoding:.utf8)) == "cloud"
        }
        let dirty = all.filter { session in
            !FileManager.default.fileExists(atPath:store.folder(session.id).appendingPathComponent("sent-\(session.revision)").path)
        }
        let clips = all.flatMap { store.clips($0.id) }.filter { !store.has($0,"cloud") }
        return (dirty,BatchPolicy.order(clips))
    }
    public func hasPendingUpload() -> Bool {
        let (headers,clips) = pending()
        return !headers.isEmpty || !clips.isEmpty
    }
    func verifyDuplicate(_ record: CKRecord,_ old: CKRecord) throws {
        guard let a = record["payload"] as? Data, let b = old["payload"] as? Data else { throw Failure.conflict }
        if record.recordID.recordName.hasPrefix("c-") {
            let submitted = try JSONDecoder().decode(Clip.self,from:a)
            guard submitted == (try JSONDecoder().decode(Clip.self,from:b)),
                  let url = (old["asset"] as? CKAsset)?.fileURL else { throw Failure.conflict }
            try store.verify(submitted,url)
        } else {
            guard try JSONDecoder().decode(Session.self,from:a) == JSONDecoder().decode(Session.self,from:b) else { throw Failure.conflict }
        }
    }
    // The watch can be suspended as soon as it releases its audio session.
    // Hand off immutable records to CloudKit, including the final stop header.
    // After a relaunch, pending() still requires a receipt for each record.
    static func uploadOperation(_ records: [CKRecord]) -> CKModifyRecordsOperation {
        let op = CKModifyRecordsOperation(recordsToSave:records)
        op.savePolicy = .ifServerRecordUnchanged
        op.isAtomic = false
        let config = CKOperation.Configuration()
        config.qualityOfService = .userInitiated
        config.isLongLived = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        op.configuration = config
        return op
    }

    private typealias SaveResults = [CKRecord.ID:Result<CKRecord,Error>]
    // CloudKit serializes a single operation's per-record and completion blocks.
    private final class BatchResults: @unchecked Sendable {
        var saved: SaveResults = [:]
    }

    private func submit(_ records:[CKRecord]) async throws -> SaveResults {
        let op = Self.uploadOperation(records)
        let batch = BatchResults()
        return try await withCheckedThrowingContinuation { continuation in
            op.perRecordSaveBlock = { id, result in batch.saved[id] = result }
            op.modifyRecordsResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume(returning:batch.saved)
                case .failure(let error):
                    // A lost receipt causes serverRecordChanged on replay. Do
                    // not discard successful siblings or trust a collision.
                    guard (error as? CKError)?.code == .partialFailure else {
                        continuation.resume(throwing:error)
                        return
                    }
                    for record in records where batch.saved[record.recordID] == nil {
                        let detail = (error as? CKError)?.partialErrorsByItemID?[record.recordID]
                        batch.saved[record.recordID] = .failure(detail ?? error)
                    }
                    continuation.resume(returning:batch.saved)
                }
            }
            db.add(op)
        }
    }

    // Keep only the most recent stage on development watches, even if the
    // process is suspended. Never store IDs, content, or error descriptions.
    private enum UploadStage: String {
        case account, validating, submitting, verifying, finished, deferred, conflict
    }
    private func stage(_ value: UploadStage) {
        #if os(watchOS) && DEBUG
        try? Data(value.rawValue.utf8).write(to:URL.cachesDirectory.appendingPathComponent("wrist-upload-stage"),options:.atomic)
        #endif
    }

    public func upload() async -> CloudUpload {
        guard !busy else { return CloudUpload("iCloud 同步中",retryAfter:3) }
        busy = true; defer { busy = false }
        let (sessions,clips) = pending()
        guard !sessions.isEmpty || !clips.isEmpty else { return CloudUpload("私人 iCloud · 无待传") }
        do {
            stage(.account)
            try await connect()
            stage(.validating)
            // Immutable records, so a lost receipt can only create an identical conflict.
            let selected = Array(sessions.prefix(8))
            let selectedClips = Array(clips.prefix(24))
            // A watch may wake up weeks after losing an upload acknowledgement.
            // A finalized proof is stronger than the missing individual receipts.
            let suppress = try await checkExpiredRetries(selected,clips:selectedClips,now:Date())
            let headers = selected.filter { !suppress.contains($0.id) }
            let group = selectedClips.filter { !suppress.contains($0.session) }
            if headers.isEmpty && group.isEmpty {
                stage(.finished)
                return CloudUpload("已核对到期原声",more:sessions.count > selected.count || clips.count > selectedClips.count)
            }
            var records = try headers.map { try item($0,"s-\($0.id.uuidString)-\($0.revision)") }
            for clip in group {
                try store.verify(clip,store.audio(clip))
                let r = try item(clip,"c-" + clip.id)
                r["asset"] = CKAsset(fileURL:store.audio(clip))
                records.append(r)
            }
            stage(.submitting)
            let values = try await submit(records)
            stage(.verifying)
            var problem: Error?
            for (i,r) in records.enumerated() {
                do {
                    guard let result = values[r.recordID] else { throw Failure.unavailable }
                    do { _ = try result.get() }
                    catch let error as CKError where error.code == .serverRecordChanged {
                        let old = try await db.record(for:r.recordID)
                        try verifyDuplicate(r,old)
                    }
                    if i < headers.count {
                        let h = headers[i]
                        try Data().write(to:store.folder(h.id).appendingPathComponent("sent-\(h.revision)"),options:.atomic)
                    } else { try store.receipt(group[i-headers.count],"cloud") }
                } catch { problem = error }
            }
            if let problem { throw problem }
            failures = 0
            stage(.finished)
            return CloudUpload("iCloud 已收 \(group.count) 段",
                               more:sessions.count > selected.count || clips.count > selectedClips.count)
        } catch {
            let message = failed(error)
            if let failure = error as? Failure, failure == .stale || failure == .conflict {
                stage(.conflict)
                return CloudUpload(message)
            }
            stage(.deferred)
            return CloudUpload("iCloud · " + message,retryAfter:max(3,after.timeIntervalSinceNow))
        }
    }

    /// Only records actually imported from this zone can initiate automatic
    /// transcription. Absence of a LAN marker is not proof of a cloud origin.
    private func noteSource(_ id:UUID) throws {
        try Data().write(to:store.folder(id).appendingPathComponent("icloud-source"),options:.atomic)
    }

    /// Commit a downloaded record before advancing the cursor. Returns true
    /// for audio. A record replayed after a crash must not duplicate a clip.
    func importRecord(_ record:CKRecord) throws -> Bool {
        let key = record.recordID.recordName
        guard record.recordType == "VoiceItem", record.recordID.zoneID == zone,
              let payload = record["payload"] as? Data else { throw Failure.invalid }
        if key.hasPrefix("s-") {
            let s = try JSONDecoder().decode(Session.self,from:payload)
            guard key == "s-\(s.id.uuidString)-\(s.revision)" else { throw Failure.invalid }
            if !store.deleted(s.id) { try store.save(s); try noteSource(s.id) }
        } else if key.hasPrefix("c-") {
            let c = try JSONDecoder().decode(Clip.self,from:payload)
            guard key == "c-" + c.id else { throw Failure.invalid }
            if store.deleted(c.session) { return false }
            guard let url = (record["asset"] as? CKAsset)?.fileURL else { throw Failure.invalid }
            try store.receive(c,from:url)
            try noteSource(c.session)
            return true
        } else if key.hasPrefix("retired-") {
            try acceptRetirement(record)
        } else if key.hasPrefix("owner-") {
            try cache(readState(record))
        }
        return false
    }

    public func pull() async -> CloudPull {
        guard !busy else { return CloudPull("同步中") }
        busy = true; defer { busy = false }
        let file = store.root.appendingPathComponent("cursor")
        do {
            try await connect()
            var token: CKServerChangeToken?
            if let data = try? Data(contentsOf:file) {
                token = try NSKeyedUnarchiver.unarchivedObject(ofClass:CKServerChangeToken.self,from:data)
            }
            var n = 0, more = false
            for _ in 0..<4 {
                let page = try await db.recordZoneChanges(inZoneWith:zone,since:token,resultsLimit:40)
                for value in page.modificationResultsByID.values {
                    if try importRecord(value.get().record) { n += 1 }
                }
                token = page.changeToken
                try NSKeyedArchiver.archivedData(withRootObject:page.changeToken,requiringSecureCoding:true).write(to:file,options:.atomic)
                more = page.moreComing
                if !more { break }
            }
            #if os(iOS)
            try store.pruneDownloadedCopies()
            #endif
            failures = 0
            return CloudPull(n == 0 ? "已核对私人 iCloud" : "iCloud 新收到 \(n) 段",success:true,more:more)
        } catch {
            if (error as? CKError)?.code == .changeTokenExpired { try? FileManager.default.removeItem(at:file) }
            let message = failed(error)
            return CloudPull(message,quarantined:(error as? Failure) == .stale,
                             retryAfter:max(15,after.timeIntervalSinceNow))
        }
    }
    public struct SharedState: Codable, Sendable {
        public let id: UUID
        public var lease: Lease
        public var snapshot: Data?
        public var revision: Int
    }
    func cache(_ value:SharedState) throws {
        if store.deleted(value.id) { return }
        let file = store.folder(value.id).appendingPathComponent("shared.json")
        try privateDirectory(store.folder(value.id))
        if let old = state(value.id), old.revision > value.revision { return }
        try JSONEncoder().encode(value).write(to:file,options:.atomic)
    }
    public func state(_ id:UUID) -> SharedState? {
        try? JSONDecoder().decode(SharedState.self,from:Data(contentsOf:store.folder(id).appendingPathComponent("shared.json")))
    }
    func readState(_ record:CKRecord) throws -> SharedState {
        guard let payload = record["payload"] as? Data else { throw Failure.invalid }
        var state = try JSONDecoder().decode(SharedState.self,from:payload)
        guard record.recordID == rid("owner-" + state.id.uuidString) else { throw Failure.invalid }
        if let asset = record["asset"] as? CKAsset {
            guard let url = asset.fileURL else { throw Failure.invalid }
            state.snapshot = try Data(contentsOf:url)
        }
        return state
    }

    // One change tag protects ownership and the corresponding result in the same record.
    public func update(_ id:UUID, device:UUID, submitting expected:Lease? = nil, snapshot:Data? = nil, onlyIfUnowned:Bool = false) async throws -> SharedState {
        do {
            return try await changeOwnerRecord(id,device:device,submitting:expected,
                                               snapshot:snapshot,onlyIfUnowned:onlyIfUnowned)
        } catch {
            _ = failed(error)
            throw error
        }
    }
    private func changeOwnerRecord(_ id:UUID, device:UUID, submitting expected:Lease?, snapshot:Data?, onlyIfUnowned:Bool) async throws -> SharedState {
        try await connect()
        guard !store.deleted(id), !store.retiring(id) else { throw Failure.deleted }
        let key = rid("owner-"+id.uuidString)
        let record: CKRecord
        var current: SharedState
        do {
            let found = try await db.record(for:key)
            current = try readState(found)
            // Polling may discover an owner record after the session header.
            // Never hand off an existing lease unless explicitly requested.
            if onlyIfUnowned {
                try cache(current)
                return current
            }
            record = found
        } catch let error as CKError where error.code == .unknownItem && expected == nil {
            record = CKRecord(recordType:"VoiceItem",recordID:key)
            current = SharedState(id:id,lease:Lease(device:device,epoch:0),revision:0)
        }
        if let expected {
            try current.lease.require(expected)
            guard device == expected.device else { throw Failure.stale }
            current.snapshot = snapshot
        } else { current.lease = current.lease.handoff(device) }
        current.revision += 1
        // A long recording can exceed CloudKit's inline record size. Keep
        // the asset in the same conditional write as its ownership revision.
        var header = current
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at:temporary) } }
        if let bytes = current.snapshot, bytes.count > 600_000 {
            let file = store.root.appendingPathComponent(".snapshot-" + UUID().uuidString)
            temporary = file
            try bytes.write(to:file, options:.atomic)
            record["asset"] = CKAsset(fileURL:file)
            header.snapshot = nil
        } else if record["asset"] != nil {
            record["asset"] = nil
        }
        record["payload"] = try JSONEncoder().encode(header) as NSData
        let response = try await db.modifyRecords(saving:[record],deleting:[],savePolicy:.ifServerRecordUnchanged,atomically:true)
        guard let result = response.saveResults[key] else { throw Failure.stale }
        _ = try result.get()
        try cache(current)
        return current
    }
}
