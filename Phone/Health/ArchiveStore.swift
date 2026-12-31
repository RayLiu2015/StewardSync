import Foundation
import CryptoKit

actor ArchiveStore {
    static let shared = ArchiveStore()
    let root: URL
    private var cached: ArchiveState?
    // Versions are in-memory only. The record version also covers edits that do
    // not affect the evidence revision, e.g. repeated intake of one original.
    private var generation = 0
    private var recordsGeneration = 0

    func snapshot(after previous: Int) throws -> (generation: Int, recordsGeneration: Int, state: ArchiveState)? {
        guard generation > previous else { return nil }
        return (generation, recordsGeneration, try snapshot())
    }

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VitaArchive", isDirectory: true)
    }

    func snapshot() throws -> ArchiveState {
        if let cached { return cached }
        let file = root.appendingPathComponent("archive.json")
        if !FileManager.default.fileExists(atPath: file.path) {
            cached = ArchiveState()
            return cached!
        }
        do {
            let decoded = try JSONDecoder().decode(ArchiveState.self, from: Data(contentsOf: file))
            guard decoded.schemaVersion == 1 else { throw ArchiveError.corruptedArchive }
            cached = decoded
            return decoded
        } catch { throw ArchiveError.corruptedArchive }
    }

    private func persist(_ next: ArchiveState, changesEvidence: Bool = true, changesIntake: Bool = false) throws {
        var next = next
        if changesEvidence { next.revision += 1 }
        try prepareDirectory(root)
        let data = try JSONEncoder().encode(next)
        try data.write(to: root.appendingPathComponent("archive.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cached = next // Only publish after the atomic disk write succeeds.
        generation += 1
        if changesEvidence || changesIntake { recordsGeneration = generation }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .vitaArchiveChanged, object: nil) }
    }

    private func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    func saveBlob(_ data: Data) throws -> String {
        guard data.count <= 32 * 1_024 * 1_024 else { throw ArchiveError.oversizedFile }
        let hash = Self.hash(data)
        let directory = root.appendingPathComponent("originals", isDirectory: true)
        try prepareDirectory(directory)
        let target = directory.appendingPathComponent(hash)
        if !FileManager.default.fileExists(atPath: target.path) {
            try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return hash
    }

    func blob(_ hash: String) throws -> Data {
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw ArchiveError.missingRecord }
        let data = try Data(contentsOf: root.appendingPathComponent("originals").appendingPathComponent(hash))
        guard Self.hash(data) == hash else { throw ArchiveError.corruptedArchive }
        return data
    }

    @discardableResult
    func importMaterial(data: Data, mime: String, channel: ArchiveChannel, batchID: UUID? = nil) throws -> ArchiveRecord {
        var state = try snapshot()
        let hash = try saveBlob(data)
        // Identical bytes share one original and one material record, regardless of intake channel.
        if let index = state.records.firstIndex(where: { $0.sourceID == "material:\(hash)" }) {
            var occurrences = state.records[index].intakeOccurrences ?? []
            occurrences.append(IntakeOccurrence(channel: channel, at: Date()))
            state.records[index].intakeOccurrences = occurrences
            try persist(state, changesEvidence: false, changesIntake: true)
            return state.records[index]
        }
        let now = Date()
        let record = ArchiveRecord(channel: channel, sourceID: "material:\(hash)", sourceName: channel.title,
                                   title: "新资料", categories: [.other], occurredAt: nil, occurredOn: nil,
                                   timeZoneIdentifier: TimeZone.current.identifier, importedAt: now, updatedAt: now,
                                   originalBlob: hash, mimeType: mime, text: "", batchID: batchID,
                                   intakeOccurrences: [IntakeOccurrence(channel: channel, at: now)])
        state.records.append(record)
        try persist(state)
        return record
    }

    func setOCR(id: UUID, text: String) throws {
        var state = try snapshot()
        guard let index = state.records.firstIndex(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        guard state.records[index].text != text else { return }
        state.records[index].checkpoint("本机文字识别")
        state.records[index].text = text
        try persist(state)
    }

    func classify(id: UUID, result: ImageClassification, expectedUpdate: Date) throws {
        var state = try snapshot()
        guard let index = state.records.firstIndex(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        guard state.records[index].updatedAt == expectedUpdate else { throw ArchiveError.changedDuringAnalysis }
        let result = try result.validated(ocr: state.records[index].text)
        state.records[index].checkpoint("AI 分类与提取")
        state.records[index].classification = result
        state.records[index].title = result.title
        state.records[index].categories = result.categories
        state.records[index].occurredOn = result.occurredOn
        state.records[index].facts = result.facts
        state.records[index].verified = false
        if result.categories.contains(where: \.isMedical), let number = result.documentNumber,
           let institution = result.institution, let day = result.occurredOn, result.confidence >= 0.9 {
            state.records[index].groupID = Self.hash(Data("\(institution)|\(day)|\(number)".utf8))
        }
        try persist(state)
    }

    func edit(id: UUID, title: String, category: ArchiveCategory, day: String?, text: String, facts: [ArchiveFact], verified: Bool) throws {
        if let day, !ArchiveDate.isValidDay(day) { throw ArchiveError.invalidModelResult }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ArchiveError.invalidModelResult }
        guard Set(facts.map(\.id)).count == facts.count,
              facts.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw ArchiveError.invalidModelResult
        }
        var state = try snapshot()
        guard let index = state.records.firstIndex(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        state.records[index].checkpoint("本人更正或核对")
        state.records[index].title = title
        state.records[index].categories = [category]
        state.records[index].occurredOn = day
        state.records[index].text = text
        state.records[index].facts = facts
        state.records[index].verified = state.records[index].evidenceRole == .historicalAdvice ? false : verified
        state.records[index].verificationBasis = nil
        state.records[index].groupID = nil // A correction never silently retains an inferred grouping.
        try persist(state)
    }

    /// A migration may correct the role of its own history, while preserving its source and contents.
    func markImportedHistoricalAdvice(sourceID: String, originalBlob: String) throws {
        var state = try snapshot()
        guard let index = state.records.firstIndex(where: { $0.sourceID == sourceID }),
              state.records[index].originalBlob == originalBlob else { throw ArchiveError.changedDuringAnalysis }
        guard state.records[index].evidenceRole != .historicalAdvice else { return }
        state.records[index].checkpoint("来源标记：历史建议")
        state.records[index].evidenceRole = .historicalAdvice
        state.records[index].verified = false
        try persist(state)
    }

    func addNote(title: String, text: String, category: ArchiveCategory, occurredAt: Date?) throws {
        var state = try snapshot()
        let now = Date()
        let sourceID = "manual:\(UUID().uuidString)"
        let raw = try saveBlob(Data(text.utf8))
        state.records.append(ArchiveRecord(channel: .manual, sourceID: sourceID, sourceName: "本人记录",
                                           title: title, categories: [category], occurredAt: occurredAt, occurredOn: nil,
                                           timeZoneIdentifier: TimeZone.current.identifier, importedAt: now, updatedAt: now,
                                           originalBlob: raw, mimeType: "text/plain", text: text, verified: true))
        try persist(state)
    }

    func merge(records: [ArchiveRecord], deletedSourceIDs: Set<String> = [], anchors: [String: Data] = [:], channel: ArchiveChannel) throws {
        var state = try snapshot()
        var changed = false
        var bySource: [String: Int] = [:]
        if !records.isEmpty {
            bySource.reserveCapacity(state.records.count + records.count)
            for (index, existing) in state.records.enumerated() where bySource[existing.sourceID] == nil {
                bySource[existing.sourceID] = index
            }
        }
        for incoming in records where !state.suppressedSourceIDs.contains(incoming.sourceID) {
            if let index = bySource[incoming.sourceID] {
                let old = state.records[index]
                guard old.originalBlob != incoming.originalBlob || old.sourceDeleted else { continue }
                var replacement = incoming
                replacement.id = old.id
                replacement.importedAt = old.importedAt
                if old.hasCurrentPlanningAssessment && old.planningFingerprint == incoming.planningFingerprint {
                    replacement.planningAssessment = old.planningAssessment
                }
                replacement.revisions = old.revisions
                var checkpoint = old
                checkpoint.checkpoint("来源更新")
                replacement.revisions = checkpoint.revisions
                state.records[index] = replacement
            } else {
                bySource[incoming.sourceID] = state.records.count
                state.records.append(incoming)
            }
            changed = true
        }
        for index in state.records.indices where deletedSourceIDs.contains(state.records[index].sourceID) && !state.records[index].sourceDeleted {
            state.records[index].checkpoint("来源明确删除")
            state.records[index].sourceDeleted = true
            changed = true
        }
        state.healthAnchors.merge(anchors) { _, new in new }
        state.syncDates[channel.rawValue] = Date()
        try persist(state, changesEvidence: changed)
    }

    func remove(id: UUID) throws {
        var state = try snapshot()
        guard let item = state.records.first(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        if item.channel.isConnected { state.suppressedSourceIDs.insert(item.sourceID) }
        state.records.removeAll { $0.id == id }
        // Reports may quote deleted information. Delete those reports as well.
        state.advice.removeAll { $0.recordIDs.contains(id) }
        try persist(state)
        try clearExports()
        try garbageCollect()
    }

    func applyPlanningDecisions(records: [ArchiveRecord], decisions: [String: PlanningDecision]) throws {
        var state = try snapshot()
        var changed = false
        let positions = Dictionary(state.records.indices.map { (state.records[$0].id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        for expected in records {
            let fingerprint = expected.planningFingerprint
            guard expected.isSystemPlan, let decision = decisions[fingerprint],
                  let index = positions[expected.id],
                  !state.records[index].sourceDeleted,
                  state.records[index].updatedAt == expected.updatedAt,
                  state.records[index].planningFingerprint == fingerprint else { continue }
            if state.records[index].planningAssessment?.fingerprint == fingerprint,
               state.records[index].planningAssessment?.decision == decision { continue }
            state.records[index].planningAssessment = PlanningAssessment(fingerprint: fingerprint, decision: decision)
            changed = true
        }
        if changed { try persist(state) }
    }

    private func garbageCollect() throws {
        let state = try snapshot()
        let referenced = Set(state.records.flatMap { item in
            ([item.originalBlob] + item.revisions.map(\.rawBlob)).compactMap { $0 }
        })
        let directory = root.appendingPathComponent("originals")
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where !referenced.contains(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func exportRecord(id: UUID) throws -> URL {
        let state = try snapshot()
        guard let record = state.records.first(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        let directory = root.appendingPathComponent("exports")
        try prepareDirectory(directory)
        let file = directory.appendingPathComponent("vita-record-\(id.uuidString.prefix(8)).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: file, options: [.atomic, .completeFileProtection])
        return file
    }

    func clearExports() throws {
        let directory = root.appendingPathComponent("exports")
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    func resetHealthAnchors() throws {
        var state = try snapshot()
        state.healthAnchors = [:]
        try persist(state, changesEvidence: false)
    }

    func exportArchive() throws -> URL {
        let state = try snapshot()
        let hashes = Set(state.records.flatMap { ([$0.originalBlob] + $0.revisions.map(\.rawBlob)).compactMap { $0 } })
        var originals: [String: Data] = [:]
        var size = 0
        for hash in hashes {
            let data = try blob(hash)
            size += data.count
            guard size <= 256 * 1_024 * 1_024 else { throw ArchiveError.oversizedFile }
            originals[hash] = data
        }
        let directory = root.appendingPathComponent("exports")
        try prepareDirectory(directory)
        let file = directory.appendingPathComponent("vita-private-backup.json")
        try JSONEncoder().encode(ArchiveBackup(state: state, originals: originals)).write(to: file, options: [.atomic, .completeFileProtection])
        return file
    }

    func restoreBackup(_ data: Data) throws -> Int {
        guard data.count <= 384 * 1_024 * 1_024 else { throw ArchiveError.oversizedFile }
        let backup = try JSONDecoder().decode(ArchiveBackup.self, from: data)
        guard backup.format == "vita-native-backup-v1", backup.state.schemaVersion == 1,
              Set(backup.state.records.map(\.id)).count == backup.state.records.count,
              Set(backup.state.records.map(\.sourceID)).count == backup.state.records.count else { throw ArchiveError.corruptedArchive }
        let required = Set(backup.state.records.flatMap { ([$0.originalBlob] + $0.revisions.map(\.rawBlob)).compactMap { $0 } })
        for hash in required {
            guard let original = backup.originals[hash], Self.hash(original) == hash,
                  original.count <= 32 * 1_024 * 1_024 else { throw ArchiveError.corruptedArchive }
        }
        var state = try snapshot()
        let sources = Set(state.records.map(\.sourceID))
        let ids = Set(state.records.map(\.id))
        let incoming = backup.state.records.filter { !sources.contains($0.sourceID) && !state.suppressedSourceIDs.contains($0.sourceID) }
        guard incoming.allSatisfy({ !ids.contains($0.id) }) else { throw ArchiveError.corruptedArchive }
        // Validate the entire backup before any write; keep current local versions on conflicts.
        for hash in required { _ = try saveBlob(backup.originals[hash]!) }
        state.records.append(contentsOf: incoming)
        let restoredIDs = Set(state.records.map(\.id))
        let reportIDs = Set(state.advice.map(\.id))
        for var report in backup.state.advice where !reportIDs.contains(report.id) && Set(report.recordIDs).isSubset(of: restoredIDs) {
            report.archiveRevision = -1 // Imported advice is historical; it must never masquerade as current.
            report.contextFingerprint = nil
            state.advice.append(report)
        }
        state.suppressedSourceIDs.formUnion(backup.state.suppressedSourceIDs.subtracting(Set(state.records.map(\.sourceID))))
        // HealthKit query anchors belong to the original device and are intentionally not restored.
        try persist(state)
        return incoming.count
    }

    nonisolated static func hash(_ data: Data) -> String { Storage.hex(SHA256.hash(data: data)) }
}

extension Notification.Name {
    static let vitaArchiveChanged = Notification.Name("vita.archive.changed")
}
