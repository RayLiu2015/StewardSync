import Foundation
import HealthKit

enum ArchiveOverviewDate {
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = .shanghai
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = Calendar.shanghai.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }()

    static func date(_ record: ArchiveRecord) -> Date? {
        if let day = record.occurredOn {
            guard day.count == 10, let date = dayParser.date(from: day), dayParser.string(from: date) == day else { return nil }
            return date
        }
        return record.occurredAt
    }

    static func label(_ date: Date, time: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = Calendar.shanghai.timeZone
        formatter.dateFormat = time ? "yyyy年M月d日 HH:mm" : "yyyy年M月d日"
        return formatter.string(from: date)
    }

    static func label(_ record: ArchiveRecord) -> String {
        guard let date = date(record) else { return "发生日期待确认" }
        return label(date, time: record.occurredOn == nil)
    }

    static func newest(_ records: [ArchiveRecord], now: Date, allowTodayFuture: Bool = false) -> [ArchiveRecord] {
        var parsed = [String: Date]()
        func resolved(_ record: ArchiveRecord) -> Date? {
            guard let day = record.occurredOn else { return record.occurredAt }
            if let date = parsed[day] { return date }
            let date = date(record)
            parsed[day] = date
            return date
        }
        return records.compactMap { record -> (record: ArchiveRecord, date: Date)? in
            guard let date = resolved(record), date <= now || (allowTodayFuture && Calendar.shanghai.isDate(date, inSameDayAs: now)) else { return nil }
            return (record, date)
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.record.updatedAt != $1.record.updatedAt { return $0.record.updatedAt > $1.record.updatedAt }
            return $0.record.id.uuidString < $1.record.id.uuidString
        }.map(\.record)
    }

    static func latestDay(_ records: [ArchiveRecord], now: Date) -> [ArchiveRecord] {
        let sorted = newest(records, now: now)
        guard let latest = sorted.first, let day = date(latest) else { return [] }
        return sorted.filter { Calendar.shanghai.isDate(date($0)!, inSameDayAs: day) }
    }
}

struct ArchiveRecentMetric: Identifiable {
    var id: String
    var title: String
    var facts: [ArchiveFact]
    var record: ArchiveRecord
    var isDailyTotal: Bool
    var value: String {
        if id == ArchiveMeasurement.bloodPressure.id, facts.count == 2,
           let systolic = facts.first(where: { $0.name == "收缩压" }),
           let diastolic = facts.first(where: { $0.name == "舒张压" }), systolic.unit == diastolic.unit {
            var top = systolic, bottom = diastolic
            top.unit = nil; bottom.unit = nil
            return Self.value(top) + " / " + Self.value(bottom) + (systolic.unit.map { " " + $0 } ?? "")
        }
        return facts.map { fact in
            let name = facts.count > 1 || (id == ArchiveMeasurement.bloodPressure.id && fact.name != "血压") ? fact.name + " " : ""
            return name + Self.value(fact)
        }.joined(separator: " / ")
    }

    static func value(_ fact: ArchiveFact) -> String {
        let value: String
        if let number = Double(fact.value), number.isFinite {
            value = number.formatted(.number.precision(.fractionLength(0...3)).locale(Locale(identifier: "zh_CN")))
        } else { value = fact.value }
        return value + (fact.unit.map { " " + $0 } ?? "")
    }
}

struct ArchiveRecentOverview {
    let records: [ArchiveRecord]
    let measurements: [ArchiveRecentMetric]
    let exercise: [ArchiveRecord]
    let plans: [ArchivePlanOccurrence]
    let examination: ArchiveRecord?
    let visit: ArchiveRecord?
    let sleepRecords: [ArchiveRecord]

    init(records: [ArchiveRecord], now: Date = Date(), planningCalendar: Calendar = .current) {
        // Use the same visibility policy as the archive, with deleted and historical advice excluded from highlights.
        let usable = records.filter { $0.isRelevantToHealth && !$0.sourceDeleted && $0.evidenceRole != .historicalAdvice }
        self.records = usable
        let measured = ArchiveOverviewDate.newest(usable.filter { $0.browseCollection == .measurements && !$0.isPlan }, now: now)
        var metrics: [ArchiveRecentMetric] = []
        let known = ArchiveMeasurement.allCases.filter { $0 != .other }
        for metric in known {
            let names = metric.factNames
            if let record = measured.first(where: { $0.facts.contains { names.contains($0.name) } }) {
                let facts = record.facts.filter { names.contains($0.name) }
                metrics.append(ArchiveRecentMetric(id: metric.id, title: metric.title, facts: facts, record: record,
                    isDailyTotal: record.channel == .health && record.occurredOn != nil && [.steps, .activeEnergy, .exerciseMinutes].contains(metric)))
            }
        }
        let knownNames = Set(known.flatMap(\.factNames))
        var otherNames: Set<String> = []
        for record in measured {
            for fact in record.facts where !knownNames.contains(fact.name) && otherNames.insert(fact.id).inserted {
                metrics.append(ArchiveRecentMetric(id: "other:" + fact.id, title: fact.name, facts: [fact], record: record, isDailyTotal: false))
            }
        }
        measurements = metrics
        exercise = ArchiveOverviewDate.latestDay(usable.filter { $0.browseCollection == .lifestyle && $0.categories.contains(.exercise) && !$0.isPlan }, now: now)
        let planning = usable.filter { $0.isPlan && $0.browseCollection == .planning }
        plans = ArchivePlanOccurrence.today(records: planning, now: now, calendar: planningCalendar)
        func latestMedical(_ categories: Set<ArchiveCategory>) -> ArchiveRecord? {
            let candidates = usable.filter { !$0.isPlan && !Set($0.categories).isDisjoint(with: categories) }
            return ArchiveOverviewDate.newest(candidates, now: now).first ?? candidates
                .filter { ArchiveOverviewDate.date($0) == nil }
                .sorted { $0.updatedAt > $1.updatedAt }.first
        }
        examination = latestMedical([.examination])
        visit = latestMedical([.visit, .discharge])
        sleepRecords = usable.filter { $0.categories.contains(.sleep) && !$0.isPlan }
    }

    static func excerpt(_ record: ArchiveRecord) -> String {
        let facts = record.facts.map { "\($0.name)：\(ArchiveRecentMetric.value($0))" }.joined(separator: " · ")
        if !facts.isEmpty { return facts }
        let summary = record.classification?.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return (summary?.isEmpty == false ? summary! : record.text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ArchiveSleepInterval {
    var recordID: UUID
    var start: Date
    var end: Date
    var stage: Int
    var asleep: Bool {
        guard let value = HKCategoryValueSleepAnalysis(rawValue: stage) else { return false }
        return [.asleepUnspecified, .asleepCore, .asleepDeep, .asleepREM].contains(value)
    }
}

struct ArchiveRecentSleep {
    var intervals: [ArchiveSleepInterval] = []
    var unreadableCount = 0

    static func load(records: [ArchiveRecord], isolation: isolated ArchiveStore? = nil, readBlob: (String) async throws -> Data) async throws -> Self {
        var result = Self()
        struct Raw: Decodable { var start: String; var end: String; var stage: Int }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let fallback = ISO8601DateFormatter()
        let decoder = JSONDecoder()
        func timestamp(_ value: String) -> Date? {
            if value.utf8.count == 24, value.hasSuffix("Z"),
               let parsed = try? fractional.parse(value) { return parsed }
            return VitaDate.iso8601.date(from: value) ?? fallback.date(from: value)
        }
        for record in records where record.channel == .health && record.facts.contains(where: { $0.name == "片段时长" }) {
            try Task.checkCancellation()
            do {
                guard let blob = record.originalBlob else { throw ArchiveError.missingRecord }
                let raw = try decoder.decode(Raw.self, from: await readBlob(blob))
                guard let start = timestamp(raw.start),
                      let end = timestamp(raw.end),
                      end > start, HKCategoryValueSleepAnalysis(rawValue: raw.stage) != nil else { throw ArchiveError.corruptedArchive }
                result.intervals.append(ArchiveSleepInterval(recordID: record.id, start: start, end: end, stage: raw.stage))
            } catch is CancellationError { throw CancellationError() }
            catch { result.unreadableCount += 1 }
        }
        return result
    }

    struct Summary {
        var start: Date
        var end: Date
        var asleepSeconds: TimeInterval?
        var inBedSeconds: TimeInterval?
        var recordIDs: Set<UUID>
    }

    func summary(now: Date) -> Summary? {
        let valid = intervals.filter { $0.end <= now }
        guard let end = valid.map(\.end).max() else { return nil }
        let start = end.addingTimeInterval(-24 * 60 * 60)
        let recent = valid.filter { $0.end > start && $0.start < end }
        func duration(_ selected: [ArchiveSleepInterval]) -> TimeInterval? {
            guard !selected.isEmpty, unreadableCount == 0 else { return nil }
            let spans = selected.map { (max(start, $0.start), min(end, $0.end)) }.sorted { $0.0 < $1.0 }
            var total: TimeInterval = 0
            var current = spans[0]
            for span in spans.dropFirst() {
                if span.0 <= current.1 { current.1 = max(current.1, span.1) }
                else { total += current.1.timeIntervalSince(current.0); current = span }
            }
            return total + current.1.timeIntervalSince(current.0)
        }
        return Summary(start: start, end: end, asleepSeconds: duration(recent.filter(\.asleep)),
                       inBedSeconds: duration(recent.filter { $0.stage == HKCategoryValueSleepAnalysis.inBed.rawValue }), recordIDs: Set(recent.map(\.recordID)))
    }

    static func durationLabel(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60)小时\(minutes % 60)分钟" : "\(minutes)分钟"
    }
}
