import Foundation
import CryptoKit

enum PlanningTopic: String, Codable, Sendable {
    case routine, diet, health, unrelated, uncertain
}

struct PlanningDecision: Codable, Equatable, Sendable {
    var topic: PlanningTopic
    var confidence: Double

    var included: Bool {
        [.routine, .diet, .health].contains(topic) && confidence.isFinite && (0.8...1).contains(confidence)
    }
}

struct PlanningAssessment: Codable, Sendable {
    var fingerprint: String
    var decision: PlanningDecision
}

struct PlanningInput: Codable, Sendable {
    var id: String
    var title: String
    var text: String
}

struct PlanningModelResult: Decodable {
    struct Item: Decodable {
        var id: String
        var topic: PlanningTopic
        var confidence: Double
    }
    var items: [Item]

    func validated(for inputs: [PlanningInput]) throws -> [PlanningDecision] {
        guard items.count == inputs.count, Set(items.map(\.id)).count == items.count,
              Set(items.map(\.id)) == Set(inputs.map(\.id)),
              items.allSatisfy({ $0.confidence.isFinite && (0...1).contains($0.confidence) }) else {
            throw ArchiveError.invalidModelResult
        }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return inputs.map { input in
            let item = byID[input.id]!
            return PlanningDecision(topic: item.topic, confidence: item.confidence)
        }
    }
}

extension ArchiveRecord {
    var isSystemPlan: Bool { channel == .calendar || channel == .reminder }
    var planningFingerprint: String {
        // A policy change invalidates prior decisions. Length delimiters avoid ambiguous concatenation.
        let content = "vita-health-planning-v1|\(title.utf8.count):\(title)|\(text.utf8.count):\(text)"
        return Storage.hex(SHA256.hash(data: Data(content.utf8)))
    }
    var hasCurrentPlanningAssessment: Bool {
        guard let planningAssessment else { return false }
        return planningAssessment.fingerprint == planningFingerprint
    }
    var isRelevantToHealth: Bool {
        !isSystemPlan || (hasCurrentPlanningAssessment && planningAssessment?.decision.included == true)
    }
}

extension ArchiveState {
    var visibleRecords: [ArchiveRecord] { records.filter(\.isRelevantToHealth) }
    var visibleAdvice: [AdviceReport] {
        let visibleIDs = Set(visibleRecords.map(\.id))
        return advice.filter { Set($0.recordIDs).isSubset(of: visibleIDs) }
    }
    var pendingPlanningCount: Int {
        records.filter { $0.isSystemPlan && !$0.hasCurrentPlanningAssessment && !$0.sourceDeleted }.count
    }
}
