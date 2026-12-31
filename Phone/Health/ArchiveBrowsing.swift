import Foundation

/// Presentation only: every visible record has one home, without changing its saved categories.
enum ArchiveCollection: String, CaseIterable, Identifiable {
    case medical, lifestyle, measurements, personal, planning, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .medical: "报告与就医"
        case .lifestyle: "生活记录"
        case .measurements: "身体测量"
        case .personal: "身体感受与背景"
        case .planning: "日程与待办"
        case .other: "待整理资料"
        }
    }
    var subtitle: String {
        switch self {
        case .medical: "体检、化验、影像、医嘱与处方"
        case .lifestyle: "饮食、睡眠与运动"
        case .measurements: "按心率、体重等指标查看"
        case .personal: "身体感受与健康背景"
        case .planning: "健康相关的安排与提醒"
        case .other: "尚未归类的材料"
        }
    }
    var symbol: String {
        switch self {
        case .medical: "cross.case"
        case .lifestyle: "leaf"
        case .measurements: "waveform.path.ecg"
        case .personal: "heart.text.square"
        case .planning: "calendar"
        case .other: "tray"
        }
    }
    var categories: [ArchiveCategory] {
        switch self {
        case .medical: [.examination, .lab, .imaging, .visit, .prescription, .discharge]
        case .lifestyle: [.diet, .sleep, .exercise]
        case .measurements: [.measurement]
        case .personal: [.symptom, .profile]
        case .planning: [.plan]
        case .other: [.other]
        }
    }
}

enum ArchiveMeasurement: String, CaseIterable, Identifiable {
    case restingHeartRate, heartRateVariability, bodyMass, bloodPressure, vo2Max, steps, activeEnergy, exerciseMinutes, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .restingHeartRate: "静息心率"
        case .heartRateVariability: "心率变异性"
        case .bodyMass: "体重"
        case .bloodPressure: "血压"
        case .vo2Max: "VO₂ max"
        case .steps: "步数"
        case .activeEnergy: "活动能量"
        case .exerciseMinutes: "锻炼时长"
        case .other: "其他与综合测量"
        }
    }
    var factNames: Set<String> {
        switch self {
        case .heartRateVariability: ["心率变异性 SDNN", "心率变异性"]
        case .bloodPressure: ["血压", "收缩压", "舒张压"]
        case .other: []
        default: [title]
        }
    }
}

extension ArchiveRecord {
    var browseCollection: ArchiveCollection {
        if isSystemPlan { return .planning }
        if categories.contains(where: \.isMedical) { return .medical }
        switch category {
        case .diet, .sleep, .exercise: return .lifestyle
        case .measurement: return .measurements
        case .symptom, .profile: return .personal
        case .plan: return .planning
        default: return .other
        }
    }
    var browseCategory: ArchiveCategory {
        if isSystemPlan { return .plan }
        return categories.first(where: { browseCollection.categories.contains($0) }) ?? .other
    }
    var browseMeasurement: ArchiveMeasurement {
        let names = Set(facts.map(\.name))
        let matches = ArchiveMeasurement.allCases.filter { !$0.factNames.isDisjoint(with: names) }
        // Multiple metrics stay together as a complete source record; no invented split or total.
        return matches.count == 1 ? matches[0] : .other
    }
}

struct ArchiveBrowseFilter: Equatable {
    var search = ""
    var channel: ArchiveChannel?
    var category: ArchiveCategory?
    var onlyPending = false

    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isEmpty: Bool { channel == nil && category == nil && !onlyPending && query.isEmpty }

    func matches(_ record: ArchiveRecord, query: String) -> Bool {
        if let channel, channel != record.channel { return false }
        if let category, !record.categories.contains(category) { return false }
        if onlyPending && !record.needsReview { return false }
        if query.isEmpty { return true }
        return [record.title, record.text, record.sourceName, record.channel.title]
            .contains { $0.localizedCaseInsensitiveContains(query) }
            || record.categories.contains { $0.title.localizedCaseInsensitiveContains(query) }
            || record.displayDate.localizedCaseInsensitiveContains(query)
    }

    func apply(to records: [ArchiveRecord]) -> [ArchiveRecord] {
        let query = self.query
        return records.filter { matches($0, query: query) }
    }
}

struct ArchiveBrowseGroup: Identifiable {
    var id: String
    var title: String
    var symbol: String
    var records: [ArchiveRecord]
    var category: ArchiveCategory?
    var measurement: ArchiveMeasurement?

    static func make(collection: ArchiveCollection, records: [ArchiveRecord]) -> [Self] {
        let scoped = records.filter { $0.browseCollection == collection }
        if collection == .measurements {
            let buckets = Dictionary(grouping: scoped, by: \.browseMeasurement)
            return ArchiveMeasurement.allCases.compactMap { metric in
                guard let members = buckets[metric], !members.isEmpty else { return nil }
                return Self(id: metric.id, title: metric.title, symbol: collection.symbol, records: members, measurement: metric)
            }
        }
        let buckets = Dictionary(grouping: scoped, by: \.browseCategory)
        return collection.categories.compactMap { category in
            guard let members = buckets[category], !members.isEmpty else { return nil }
            return Self(id: category.id, title: category.title, symbol: category.symbol, records: members, category: category)
        }
    }
}
