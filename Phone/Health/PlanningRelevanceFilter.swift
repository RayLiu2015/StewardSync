import Foundation

@MainActor
enum PlanningRelevanceFilter {
    static let batchSize = 24

    static func refresh(store: ArchiveStore, force: Bool = false,
                        canAnalyze: () -> Bool,
                        progress: (Int, Int) -> Void = { _, _ in },
                        classify: ([PlanningInput]) async throws -> [PlanningDecision]) async throws {
        let snapshot = try await store.snapshot()
        typealias Batch = ([ArchiveRecord], [String: PlanningDecision], [String: [ArchiveRecord]], [String])
        let prepared = await Task.detached(priority: .utility) { () -> Batch? in
            let records = snapshot.records.filter { $0.isSystemPlan && !$0.sourceDeleted }
            let pending = records.filter { force || !$0.hasCurrentPlanningAssessment }
            guard !pending.isEmpty else { return nil }

            // Repeated events with the same content share a decision, including excluded events.
            var cached: [String: PlanningDecision] = [:]
            if !force {
                for record in records where record.hasCurrentPlanningAssessment {
                    if let assessment = record.planningAssessment { cached[assessment.fingerprint] = assessment.decision }
                }
            }
            let groups = Dictionary(grouping: pending, by: \.planningFingerprint)
            let fingerprints = groups.keys.sorted()
            // Never silently truncate away context that could change a relevance decision.
            for fingerprint in fingerprints {
                let record = groups[fingerprint]![0]
                if record.title.count + record.text.count > 8_000 {
                    cached[fingerprint] = PlanningDecision(topic: .uncertain, confidence: 1)
                }
            }
            return (pending, cached, groups, fingerprints)
        }.value
        try Task.checkCancellation()
        guard let (pending, cached, groups, fingerprints) = prepared else { return }
        let known = fingerprints.filter { cached[$0] != nil }
        if !known.isEmpty {
            try await store.applyPlanningDecisions(records: pending, decisions: cached)
        }
        let unknown = fingerprints.filter { cached[$0] == nil }
        var completed = known.count
        for offset in stride(from: 0, to: unknown.count, by: batchSize) {
            guard canAnalyze() else { throw ArchiveError.consentRequired }
            try Task.checkCancellation()
            let batch = Array(unknown[offset..<min(offset + batchSize, unknown.count)])
            let inputs = batch.enumerated().map { index, fingerprint in
                let record = groups[fingerprint]![0]
                return PlanningInput(id: String(index), title: record.title, text: record.text)
            }
            progress(completed, fingerprints.count)
            let decisions = try await classify(inputs)
            guard canAnalyze() else { throw ArchiveError.consentRequired }
            try Task.checkCancellation()
            guard decisions.count == batch.count,
                  decisions.allSatisfy({ $0.confidence.isFinite && (0...1).contains($0.confidence) }) else {
                throw ArchiveError.invalidModelResult
            }
            let results = Dictionary(uniqueKeysWithValues: zip(batch, decisions))
            try await store.applyPlanningDecisions(records: batch.flatMap { groups[$0]! }, decisions: results)
            completed += batch.count
            progress(completed, fingerprints.count)
        }
    }
}
