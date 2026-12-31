import Foundation
import EventKit

/// Source scheduling metadata, separate from evidence of actual execution.
struct ArchivePlanningSchedule: Codable, Sendable {
    var start: Date?
    var end: Date?
    var allDay: Bool
    var calendar: Calendar
    var recurrenceRules: [ArchivePlanningRecurrence] = []
    var completed: Bool? = nil
    var cancelled = false

    static func event(_ event: EKEvent) -> Self {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = event.timeZone ?? .current
        return Self(start: event.startDate, end: event.endDate, allDay: event.isAllDay, calendar: calendar,
                    recurrenceRules: (event.recurrenceRules ?? []).map(ArchivePlanningRecurrence.init),
                    cancelled: event.status == .canceled)
    }

    static func reminder(_ reminder: EKReminder) -> Self {
        let components = reminder.dueDateComponents
        var calendar = components?.calendar ?? Calendar.current
        calendar.timeZone = components?.timeZone ?? calendar.timeZone
        return Self(start: components.flatMap { calendar.date(from: $0) },
                    allDay: components?.hour == nil && components?.minute == nil && components?.second == nil,
                    calendar: calendar, recurrenceRules: (reminder.recurrenceRules ?? []).map(ArchivePlanningRecurrence.init),
                    completed: reminder.isCompleted)
    }

    var recurrenceLabel: String? {
        guard !recurrenceRules.isEmpty else { return nil }
        return Array(Set(recurrenceRules.map(\.label))).sorted().joined(separator: "；")
    }
}

/// Keep every EventKit selector so custom rules survive archive/backup round trips.
struct ArchivePlanningRecurrence: Codable, Sendable {
    struct Weekday: Codable, Sendable { var day: Int; var ordinal: Int }
    var frequency: Int
    var interval: Int
    var calendarIdentifier: String
    var firstWeekday: Int
    var weekdays: [Weekday]
    var monthDays: [Int]
    var months: [Int]
    var weeks: [Int]
    var yearDays: [Int]
    var positions: [Int]
    var endDate: Date?
    var occurrenceCount: Int?

    init(_ rule: EKRecurrenceRule) {
        frequency = rule.frequency.rawValue
        interval = rule.interval
        calendarIdentifier = rule.calendarIdentifier
        firstWeekday = rule.firstDayOfTheWeek == 0 ? 2 : rule.firstDayOfTheWeek
        weekdays = (rule.daysOfTheWeek ?? []).map { Weekday(day: $0.dayOfTheWeek.rawValue, ordinal: $0.weekNumber) }
        monthDays = (rule.daysOfTheMonth ?? []).map(\.intValue)
        months = (rule.monthsOfTheYear ?? []).map(\.intValue)
        weeks = (rule.weeksOfTheYear ?? []).map(\.intValue)
        yearDays = (rule.daysOfTheYear ?? []).map(\.intValue)
        positions = (rule.setPositions ?? []).map(\.intValue)
        endDate = rule.recurrenceEnd?.endDate
        occurrenceCount = rule.recurrenceEnd.flatMap { $0.occurrenceCount > 0 ? $0.occurrenceCount : nil }
    }

    var label: String {
        let unit: String
        switch EKRecurrenceFrequency(rawValue: frequency) {
        case .daily: unit = "天"
        case .weekly: unit = "周"
        case .monthly: unit = "月"
        case .yearly: unit = "年"
        default: return "按自定义规则重复"
        }
        var result = interval == 1 ? "每\(unit)重复" : "每\(interval)\(unit)重复"
        if frequency == EKRecurrenceFrequency.weekly.rawValue, !weekdays.isEmpty {
            let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            result += " · " + weekdays.compactMap { (1...7).contains($0.day) ? names[$0.day - 1] : nil }.joined(separator: "、")
        } else if frequency == EKRecurrenceFrequency.monthly.rawValue, !monthDays.isEmpty {
            result += " · " + monthDays.map { $0 > 0 ? "\($0)日" : "倒数\(-$0)日" }.joined(separator: "、")
        }
        return result
    }

    func occurrences(from start: Date, in range: Range<Date>, calendar sourceCalendar: Calendar) -> [Date] {
        guard interval > 0, start < range.upperBound else { return [] }
        let identifiers: [String: Calendar.Identifier] = [
            "gregorian": .gregorian, "buddhist": .buddhist, "chinese": .chinese, "coptic": .coptic,
            "ethiopic": .ethiopicAmeteMihret, "ethioaa": .ethiopicAmeteAlem, "hebrew": .hebrew,
            "iso8601": .iso8601, "indian": .indian, "islamic": .islamic, "islamic-civil": .islamicCivil,
            "japanese": .japanese, "persian": .persian, "roc": .republicOfChina,
            "islamic-tbla": .islamicTabular, "islamic-umalqura": .islamicUmmAlQura]
        guard let identifier = identifiers[calendarIdentifier] else { return [] }
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = sourceCalendar.timeZone
        calendar.firstWeekday = firstWeekday
        calendar.minimumDaysInFirstWeek = 4
        let component: Calendar.Component
        switch EKRecurrenceFrequency(rawValue: frequency) {
        case .daily: component = .day
        case .weekly: component = .weekOfYear
        case .monthly: component = .month
        case .yearly: component = .year
        default: return []
        }
        guard let anchorPeriod = calendar.dateInterval(of: component, for: start) else { return [] }
        let anchor = calendar.dateComponents([.month, .day, .weekday, .hour, .minute, .second, .isLeapMonth], from: start)
        var periodStart = anchorPeriod.start
        // Count-limited rules must count from the source occurrence, not from today's query range.
        if occurrenceCount == nil {
            let distance = calendar.dateComponents([component], from: periodStart, to: range.lowerBound).value(for: component) ?? 0
            guard let first = calendar.date(byAdding: component, value: max(0, distance / interval) * interval, to: periodStart) else { return [] }
            periodStart = first
        }
        func matchesOrdinal(_ value: Int, _ selectors: [Int], count: Int) -> Bool {
            selectors.contains { ($0 > 0 ? $0 : count + $0 + 1) == value }
        }
        func matchesWeekday(_ date: Date, in scope: Calendar.Component) -> Bool {
            guard !weekdays.isEmpty else { return true }
            let weekday = calendar.component(.weekday, from: date)
            guard let bounds = calendar.dateInterval(of: scope, for: date) else { return false }
            let offset = calendar.dateComponents([.day], from: bounds.start, to: date).day ?? 0
            let count = calendar.dateComponents([.day], from: bounds.start, to: bounds.end).day ?? 0
            return weekdays.contains {
                guard $0.day == weekday else { return false }
                return $0.ordinal == 0 || (scope == .weekOfYear) ||
                    ($0.ordinal > 0 ? offset / 7 + 1 == $0.ordinal : -((count - 1 - offset) / 7 + 1) == $0.ordinal)
            }
        }
        func matchesDay(_ day: Date) -> Bool {
            let parts = calendar.dateComponents([.month, .day, .weekday, .isLeapMonth], from: day)
            switch component {
            case .day: return true
            case .weekOfYear:
                return weekdays.isEmpty ? parts.weekday == anchor.weekday : matchesWeekday(day, in: .weekOfYear)
            case .month:
                if !monthDays.isEmpty {
                    guard let count = calendar.range(of: .day, in: .month, for: day)?.count,
                          matchesOrdinal(parts.day!, monthDays, count: count) else { return false }
                } else if weekdays.isEmpty && parts.day != anchor.day { return false }
                return matchesWeekday(day, in: .month)
            case .year:
                if !months.isEmpty && !months.contains(parts.month!) { return false }
                if !yearDays.isEmpty {
                    guard let ordinal = calendar.ordinality(of: .day, in: .year, for: day),
                          let count = calendar.range(of: .day, in: .year, for: day)?.count,
                          matchesOrdinal(ordinal, yearDays, count: count) else { return false }
                }
                if !weeks.isEmpty {
                    guard let year = calendar.dateInterval(of: .year, for: day),
                          let lastWeekDay = calendar.date(byAdding: .day, value: -4, to: year.end) else { return false }
                    let weekCount = calendar.component(.weekOfYear, from: lastWeekDay)
                    guard matchesOrdinal(calendar.component(.weekOfYear, from: day), weeks, count: weekCount) else { return false }
                    if weekdays.isEmpty && parts.weekday != anchor.weekday { return false }
                }
                if yearDays.isEmpty && weeks.isEmpty && weekdays.isEmpty {
                    if parts.day != anchor.day { return false }
                    if months.isEmpty && (parts.month != anchor.month || parts.isLeapMonth != anchor.isLeapMonth) { return false }
                }
                return matchesWeekday(day, in: months.isEmpty ? .year : .month)
            default: return false
            }
        }
        var result: [Date] = []
        var seen = 0
        while periodStart < range.upperBound {
            if let endDate, periodStart > endDate { break }
            guard let period = calendar.dateInterval(of: component, for: periodStart) else { break }
            var candidates: [Date] = []
            var day = period.start
            // Evaluate a whole recurrence period before applying ordinal positions, e.g. last weekday.
            while day < period.end {
                if matchesDay(day), let candidate = calendar.date(bySettingHour: anchor.hour ?? 0, minute: anchor.minute ?? 0,
                    second: anchor.second ?? 0, of: day, matchingPolicy: .strict, repeatedTimePolicy: .first),
                    calendar.isDate(candidate, inSameDayAs: day) {
                    candidates.append(candidate)
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
                day = next
            }
            if !positions.isEmpty {
                candidates = candidates.enumerated().filter { matchesOrdinal($0.offset + 1, positions, count: candidates.count) }.map(\.element)
            }
            for candidate in candidates where candidate >= start {
                if let endDate, candidate > endDate { return result }
                seen += 1
                if let occurrenceCount, seen > occurrenceCount { return result }
                if range.contains(candidate) { result.append(candidate) }
            }
            guard let next = calendar.date(byAdding: component, value: interval, to: periodStart), next > periodStart else { break }
            periodStart = next
        }
        return result
    }
}

struct ArchivePlanOccurrence: Identifiable {
    var record: ArchiveRecord
    var start: Date
    var end: Date?
    var allDay: Bool
    var projected: Bool
    var id: UUID { record.id }
    var recurrenceLabel: String? { record.planningSchedule?.recurrenceLabel }
    var statusLabel: String? {
        guard record.channel == .reminder else { return nil }
        if projected { return "按重复规则安排 · 本次完成情况待确认" }
        if let completed = record.planningSchedule?.completed { return completed ? "已勾选完成" : "未完成" }
        return record.text.hasPrefix("待办状态：") ? record.text.components(separatedBy: "。").first : nil
    }

    func timeLabel(now: Date, calendar: Calendar = .current) -> String {
        if allDay { return "全天" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        func label(_ date: Date) -> String {
            if calendar.isDate(date, inSameDayAs: now) { return formatter.string(from: date) }
            let day = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day
            if day == -1 { return "昨天 " + formatter.string(from: date) }
            if day == 1 { return "明天 " + formatter.string(from: date) }
            formatter.dateFormat = "M月d日 HH:mm"
            defer { formatter.dateFormat = "HH:mm" }
            return formatter.string(from: date)
        }
        return label(start) + (end.flatMap { $0 > start ? "–" + label($0) : nil } ?? "")
    }

    static func today(records: [ArchiveRecord], now: Date, calendar: Calendar) -> [Self] {
        guard let day = calendar.dateInterval(of: .day, for: now) else { return [] }
        let range = day.start..<day.end
        return records.compactMap { record -> Self? in
            guard record.isPlan, record.isRelevantToHealth, !record.sourceDeleted,
                  record.evidenceRole != .historicalAdvice else { return nil }
            let schedule = record.planningSchedule
            guard schedule?.cancelled != true else { return nil }
            let start: Date?
            if let day = record.occurredOn {
                // An explicit user date correction takes precedence over the system schedule.
                let parser = DateFormatter()
                parser.calendar = Calendar(identifier: .gregorian); parser.timeZone = calendar.timeZone
                parser.locale = Locale(identifier: "en_US_POSIX"); parser.dateFormat = "yyyy-MM-dd"; parser.isLenient = false
                start = ArchiveDate.isValidDay(day) ? parser.date(from: day) : nil
            } else { start = schedule?.start ?? record.occurredAt }
            guard let start else { return nil }
            let end = record.occurredOn == nil ? schedule?.end : nil
            let allDay = record.occurredOn != nil || schedule?.allDay == true
            if range.contains(start) || (record.channel == .calendar && start < day.end && (end ?? start) > day.start) {
                return Self(record: record, start: start, end: end, allDay: allDay, projected: false)
            }
            // Events are already individual occurrences, including detached/moved exceptions.
            // Completed reminder snapshots must never create another outstanding occurrence.
            guard record.channel == .reminder, record.occurredOn == nil, let schedule,
                  schedule.completed != true, start < day.start,
                  let occurrence = schedule.recurrenceRules.flatMap({ $0.occurrences(from: start, in: range, calendar: schedule.calendar) }).min()
            else { return nil }
            return Self(record: record, start: occurrence, allDay: allDay, projected: true)
        }.sorted {
            if $0.allDay != $1.allDay { return $0.allDay }
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
