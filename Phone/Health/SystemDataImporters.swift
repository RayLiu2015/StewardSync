import Foundation
import HealthKit
import EventKit

actor NativeHealthImporter {
    static let shared = NativeHealthImporter()
    private var running = false

    func sync(store: ArchiveStore = .shared) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        let health = HealthKitClient.shared
        guard health.isAvailable else { throw BridgeSyncError.healthKitUnavailable }
        let state = try await store.snapshot()
        let settings = BridgeSettings.shared
        let metrics = settings.selectedMetrics
        guard !metrics.isEmpty else { throw BridgeSyncError.noMetricsSelected }
        let now = Date()
        let calendar = Calendar.shanghai
        let today = calendar.startOfDay(for: now)
        let historyStart = calendar.date(byAdding: .day, value: -settings.historyWindow.rawValue, to: today)!
        var records: [ArchiveRecord] = []
        var deleted: Set<String> = []
        var anchors: [String: Data] = [:]
        for metric in metrics.sorted(by: { $0.rawValue < $1.rawValue }) {
            if metric.isDailyAggregate && metric != .sleep {
                let hasPrior = state.records.contains { $0.channel == .health && $0.sourceID.contains("daily-\(metric.rawValue.lowercased())-") }
                // Requery the latest week to capture late device sync and corrected daily totals.
                var day = hasPrior ? max(historyStart, calendar.date(byAdding: .day, value: -7, to: today)!) : historyStart
                while day < today {
                    let end = calendar.date(byAdding: .day, value: 1, to: day)!
                    if let value = try await health.cumulativeValue(for: metric, start: day, end: end) {
                        let event = HealthEventFactory.dailyQuantity(metric: metric, value: value, start: day, end: end, recordedAt: end, publish: false)
                        records.append(try await record(event: event, store: store, now: now))
                    }
                    day = end
                }
                continue
            }
            let anchor: HKQueryAnchor?
            if let data = state.healthAnchors[metric.rawValue] {
                anchor = try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
            } else { anchor = nil }
            let changes = try await health.anchoredChanges(for: metric, anchor: anchor, from: historyStart)
            for sample in changes.added {
                if metric == .sleep, let sample = sample as? HKCategorySample {
                    // Preserve individual source segments. Never sum overlapping devices as extra sleep.
                    let raw: [String: Any] = ["id": sample.uuid.uuidString, "stage": sample.value,
                        "start": VitaDate.string(sample.startDate), "end": VitaDate.string(sample.endDate),
                        "sourceApp": sample.sourceRevision.source.name, "sourceBundle": sample.sourceRevision.source.bundleIdentifier]
                    let data = try JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)
                    let stage: String
                    switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
                    case .inBed: stage = "在床"; case .awake: stage = "清醒"; case .asleepCore: stage = "核心睡眠"
                    case .asleepDeep: stage = "深度睡眠"; case .asleepREM: stage = "快速眼动睡眠"
                    case .asleepUnspecified: stage = "未分期睡眠"; default: stage = "未知阶段"
                    }
                    let blob = try await store.saveBlob(data)
                    records.append(ArchiveRecord(channel: .health, sourceID: "health:\(VitaIdentifier.sampleEvent(metric: metric.rawValue, uuid: sample.uuid))",
                        sourceName: sample.sourceRevision.source.name, title: stage, categories: [.sleep], occurredAt: sample.startDate, occurredOn: nil,
                        timeZoneIdentifier: TimeZone.current.identifier, importedAt: now, updatedAt: now,
                        originalBlob: blob, mimeType: "application/json",
                        text: "\(stage)：\(sample.startDate.formatted()) 至 \(sample.endDate.formatted())。单个来源片段，可能与其他设备重叠，不能直接相加。",
                        facts: [ArchiveFact(name: "片段时长", value: String(format: "%.1f", sample.endDate.timeIntervalSince(sample.startDate) / 60), unit: "分钟", referenceRange: nil, evidence: "HealthKit 原始片段")], verified: true))
                } else {
                    let event: VitaHealthEvent
                    if let workout = sample as? HKWorkout { event = HealthEventFactory.workout(workout, recordedAt: workout.endDate, publish: false) }
                    else if let correlation = sample as? HKCorrelation { event = try HealthEventFactory.bloodPressure(correlation, recordedAt: correlation.endDate, publish: false) }
                    else if let quantity = sample as? HKQuantitySample { event = try HealthEventFactory.quantitySample(metric: metric, sample: quantity, recordedAt: quantity.endDate, publish: false) }
                    else { continue }
                    records.append(try await record(event: event, store: store, now: now))
                }
            }
            for deletion in changes.deleted {
                deleted.insert("health:\(VitaIdentifier.sampleEvent(metric: metric.rawValue, uuid: deletion.uuid))")
            }
            anchors[metric.rawValue] = try NSKeyedArchiver.archivedData(withRootObject: changes.newAnchor, requiringSecureCoding: true)
        }
        try await store.merge(records: records, deletedSourceIDs: deleted, anchors: anchors, channel: .health)
    }

    private func record(event: VitaHealthEvent, store: ArchiveStore, now: Date) async throws -> ArchiveRecord {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(event)
        let blob = try await store.saveBlob(data)
        let category: ArchiveCategory = event.eventType == "exercise" ? .exercise : .measurement
        let facts = event.facts.map { fact in
            let value: String
            switch fact.value { case .number(let number): value = String(number); case .text(let text): value = text; case .boolean(let boolean): value = boolean ? "是" : "否" }
            return ArchiveFact(name: fact.name, value: value, unit: fact.unit, referenceRange: nil, evidence: "Apple 健康记录")
        }
        return ArchiveRecord(channel: .health, sourceID: "health:\(event.id)", sourceName: event.deviceContext.sourceApp ?? event.deviceContext.sourceDevice,
            title: event.publicSummary.title, categories: [category], occurredAt: VitaDate.iso8601.date(from: event.occurredAt),
            occurredOn: event.occurredAtPrecision == "day" ? String(event.occurredAt.prefix(10)) : nil,
            timeZoneIdentifier: "Asia/Shanghai", importedAt: now, updatedAt: now,
            originalBlob: blob, mimeType: "application/json", text: event.publicSummary.summary, facts: facts, verified: true)
    }
}

struct PlanningAuthorizationError: LocalizedError {
    let channel: ArchiveChannel
    let status: EKAuthorizationStatus

    var errorDescription: String? {
        switch status {
        case .denied, .writeOnly:
            let choice = channel == .calendar ? "选择「完全访问」" : "开启访问权限"
            return "尚未允许读取\(channel.title)。请前往「设置」→「App」→「归集」→「\(channel.title)」，\(choice)。"
        case .restricted:
            return "\(channel.title)访问受系统限制，请检查屏幕使用时间或设备管理中的限制设置。"
        default:
            return "\(channel.title)读取授权未完成，请检查系统设置中的「归集」权限后重试。"
        }
    }
}

@MainActor
final class PlanningImporter: ObservableObject {
    @Published var calendars: [EKCalendar] = []
    @Published var reminderLists: [EKCalendar] = []
    @Published var selectedCalendars: Set<String>
    @Published var selectedLists: Set<String>
    @Published private(set) var calendarAuthorization: EKAuthorizationStatus = .notDetermined
    @Published private(set) var remindersAuthorization: EKAuthorizationStatus = .notDetermined
    @Published private(set) var authorizingChannel: ArchiveChannel?
    var calendarAllowed: Bool { calendarAuthorization == .fullAccess }
    var remindersAllowed: Bool { remindersAuthorization == .fullAccess }
    private let events: EKEventStore
    private let authorizationStatus: (EKEntityType) -> EKAuthorizationStatus
    private let requestAccess: (EKEntityType) async throws -> Bool
    private let loadCalendars: (EKEntityType) -> [EKCalendar]
    private var syncing = false
    private lazy var reader = PhonePlanReader()

    init(authorizationStatus: @escaping (EKEntityType) -> EKAuthorizationStatus = EKEventStore.authorizationStatus(for:),
         requestAccess: ((EKEntityType) async throws -> Bool)? = nil,
         loadCalendars: ((EKEntityType) -> [EKCalendar])? = nil) {
        let events = EKEventStore()
        self.events = events
        self.authorizationStatus = authorizationStatus
        self.requestAccess = requestAccess ?? { type in
            if type == .event { return try await events.requestFullAccessToEvents() }
            return try await events.requestFullAccessToReminders()
        }
        self.loadCalendars = loadCalendars ?? { events.calendars(for: $0) }
        selectedCalendars = Set(UserDefaults.standard.stringArray(forKey: "archive.calendars") ?? [])
        selectedLists = Set(UserDefaults.standard.stringArray(forKey: "archive.reminderLists") ?? [])
        refresh()
    }
    func refresh() {
        let calendarStatus = authorizationStatus(.event)
        let reminderStatus = authorizationStatus(.reminder)
        if calendarStatus != calendarAuthorization { calendarAuthorization = calendarStatus }
        if reminderStatus != remindersAuthorization { remindersAuthorization = reminderStatus }
        if calendarAllowed { calendars = loadCalendars(.event) }
        else if !calendars.isEmpty { calendars = [] }
        if remindersAllowed { reminderLists = loadCalendars(.reminder) }
        else if !reminderLists.isEmpty { reminderLists = [] }
    }
    func authorize(_ channel: ArchiveChannel) async throws {
        guard channel == .calendar || channel == .reminder else { return }
        guard authorizingChannel == nil else { return }
        refresh()
        let type: EKEntityType = channel == .calendar ? .event : .reminder
        let status = authorizationStatus(type)
        if status == .fullAccess { return }
        guard status == .notDetermined || status == .writeOnly else {
            throw PlanningAuthorizationError(channel: channel, status: status)
        }
        authorizingChannel = channel
        defer { refresh(); authorizingChannel = nil }
        let granted = try await requestAccess(type)
        // EventKit may return false without an error after a person declines access.
        guard granted, authorizationStatus(type) == .fullAccess else {
            throw PlanningAuthorizationError(channel: channel, status: authorizationStatus(type))
        }
    }
    func select(_ id: String, channel: ArchiveChannel, enabled: Bool) {
        if channel == .calendar {
            if enabled { selectedCalendars.insert(id) } else { selectedCalendars.remove(id) }
            UserDefaults.standard.set(Array(selectedCalendars), forKey: "archive.calendars")
        } else {
            if enabled { selectedLists.insert(id) } else { selectedLists.remove(id) }
            UserDefaults.standard.set(Array(selectedLists), forKey: "archive.reminderLists")
        }
    }
    func sync(store: ArchiveStore = .shared) async throws {
        guard !syncing else { return }
        syncing = true; defer { syncing = false }
        refresh()
        let calendars = calendarAllowed ? selectedCalendars : []
        let lists = remindersAllowed ? selectedLists : []
        guard !calendars.isEmpty || !lists.isEmpty else { return }
        try await reader.sync(store: store, selectedCalendars: calendars, selectedLists: lists)
    }
}

private actor PhonePlanReader {
    private lazy var events = EKEventStore()

    func sync(store: ArchiveStore, selectedCalendars: Set<String>, selectedLists: Set<String>) async throws {
        let calendarAllowed = !selectedCalendars.isEmpty && EKEventStore.authorizationStatus(for: .event) == .fullAccess
        let remindersAllowed = !selectedLists.isEmpty && EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        let calendars = calendarAllowed ? events.calendars(for: .event) : []
        let reminderLists = remindersAllowed ? events.calendars(for: .reminder) : []
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -90, to: now)!
        let end = Calendar.current.date(byAdding: .day, value: 90, to: now)!
        if calendarAllowed {
            let selected = calendars.filter { selectedCalendars.contains($0.calendarIdentifier) }
            if !selected.isEmpty {
                let predicate = events.predicateForEvents(withStart: start, end: end, calendars: selected)
                var records: [ArchiveRecord] = []
                for event in events.events(matching: predicate) {
                    guard let identifier = event.eventIdentifier else { continue }
                    let schedule = ArchivePlanningSchedule.event(event)
                    // Recurring instances share an event identifier. Original occurrence is part of identity.
                    let occurrence = event.occurrenceDate ?? event.startDate!
                    let sourceID = "calendar:\(identifier):\(occurrence.timeIntervalSince1970)"
                    let payload: [String: Any] = ["title": event.title ?? "未命名日程", "calendarID": event.calendar.calendarIdentifier,
                        "start": VitaDate.string(event.startDate), "end": VitaDate.string(event.endDate), "allDay": event.isAllDay,
                        "notes": event.notes ?? "", "location": event.location ?? "", "status": event.status.rawValue]
                    records.append(try await makeRecord(id: sourceID, channel: .calendar, sourceName: event.calendar.title,
                        title: event.title ?? "未命名日程", date: event.startDate, modified: event.lastModifiedDate,
                        text: "计划日程：\(event.startDate.formatted()) 至 \(event.endDate.formatted())\n\(event.notes ?? "")",
                        payload: payload, schedule: schedule, store: store, now: now))
                }
                // Absence in a rolling window is not proof of deletion. Keep history without inventing removals.
                try await store.merge(records: records, channel: .calendar)
            }
        }
        if remindersAllowed {
            let selected = reminderLists.filter { selectedLists.contains($0.calendarIdentifier) }
            if !selected.isEmpty {
                let predicate = events.predicateForReminders(in: selected)
                let reminders: [EKReminder] = try await withCheckedThrowingContinuation { continuation in
                    events.fetchReminders(matching: predicate) { items in
                        guard let items else { continuation.resume(throwing: ArchiveError.missingRecord); return }
                        continuation.resume(returning: items)
                    }
                }
                var records: [ArchiveRecord] = []
                for reminder in reminders {
                    let schedule = ArchivePlanningSchedule.reminder(reminder)
                    let due = schedule.start
                    let payload: [String: Any] = ["title": reminder.title ?? "未命名待办", "listID": reminder.calendar.calendarIdentifier,
                        "due": due.map(VitaDate.string) ?? NSNull(), "completed": reminder.isCompleted,
                        "completedAt": reminder.completionDate.map(VitaDate.string) ?? NSNull(),
                        "notes": reminder.notes ?? "", "priority": reminder.priority]
                    records.append(try await makeRecord(id: "reminder:\(reminder.calendarItemIdentifier)", channel: .reminder,
                        sourceName: reminder.calendar.title, title: reminder.title ?? "未命名待办", date: due, modified: reminder.lastModifiedDate,
                        text: "待办状态：\(reminder.isCompleted ? "已勾选完成" : "未完成")。勾选不证明实际用药或运动。\n\(reminder.notes ?? "")",
                        payload: payload, schedule: schedule, store: store, now: now))
                }
                try await store.merge(records: records, channel: .reminder)
            }
        }
    }

    private func makeRecord(id: String, channel: ArchiveChannel, sourceName: String, title: String, date: Date?, modified: Date?, text: String,
                            payload: [String: Any], schedule: ArchivePlanningSchedule, store: ArchiveStore, now: Date) async throws -> ArchiveRecord {
        var payload = payload
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        payload["schedule"] = try JSONSerialization.jsonObject(with: encoder.encode(schedule))
        let data = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
        let blob = try await store.saveBlob(data)
        return ArchiveRecord(channel: channel, sourceID: id, sourceName: sourceName, title: title, categories: [.plan],
            occurredAt: date, occurredOn: nil, timeZoneIdentifier: TimeZone.current.identifier, importedAt: now, updatedAt: now,
            sourceModifiedAt: modified, originalBlob: blob, mimeType: "application/json", text: text, verified: true,
            planningSchedule: schedule)
    }
}
