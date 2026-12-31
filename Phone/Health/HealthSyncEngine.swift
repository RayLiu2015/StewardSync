import Foundation
import HealthKit

enum SyncReason: String, Sendable {
    case manual
    case background
    case foreground
    case widget
}

struct HealthSyncResult: Sendable {
    let exportedEvents: Int
    let filesWritten: Int
    let completedAt: Date
    let reason: SyncReason
}

actor SyncRunCoordinator<Output: Sendable> {
    private var inFlight: Task<Output, Error>?

    func run(_ operation: @escaping @Sendable () async throws -> Output) async throws -> Output {
        if let inFlight { return try await inFlight.value }

        let task = Task { try await operation() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }
}

actor HealthSyncEngine {
    static let shared = HealthSyncEngine()

    private let health: HealthKitClient
    private let settings: BridgeSettings
    private let folders: ExportFolderStore
    private let calendar = Calendar.shanghai
    private let coordinator = SyncRunCoordinator<HealthSyncResult>()

    init(health: HealthKitClient = .shared, settings: BridgeSettings = .shared, folders: ExportFolderStore = .shared) {
        self.health = health
        self.settings = settings
        self.folders = folders
    }

    func sync(reason: SyncReason) async throws -> HealthSyncResult {
        try await coordinator.run { [self] in
            SyncSnapshotStore.shared.update { $0.begin(at: Date()) }
            do {
                let result = try await performSync(reason: reason)
                SyncSnapshotStore.shared.update { $0.complete(at: result.completedAt, exported: result.filesWritten > 0) }
                UserDefaults.standard.removeObject(forKey: "bridge.lastSyncFailure")
                return result
            } catch {
                Self.recordFailure(error)
                throw error
            }
        }
    }

    nonisolated static func recordFailure(_ error: Error) {
        let nsError = error as NSError
        // Local troubleshooting only; never copied into the widget or exported health bundles.
        UserDefaults.standard.set([
            "domain": nsError.domain, "code": String(nsError.code),
            "message": nsError.localizedDescription,
            "at": ISO8601DateFormatter().string(from: Date())
        ], forKey: "bridge.lastSyncFailure")
        let failure: SyncSnapshot.Failure
        if nsError.domain == HKErrorDomain && nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue {
            failure = .locked
        } else if nsError.domain == HKErrorDomain &&
                    [HKError.Code.errorAuthorizationNotDetermined.rawValue,
                     HKError.Code.errorAuthorizationDenied.rawValue].contains(nsError.code) {
            failure = .authorization
        } else if error is ExportFolderError {
            failure = .cloud
        } else if nsError.domain == HKErrorDomain || error is BridgeSyncError {
            failure = .health
        } else {
            failure = .other
        }
        SyncSnapshotStore.shared.update { $0.fail(failure) }
    }

    private func performSync(reason: SyncReason) async throws -> HealthSyncResult {
        guard health.isAvailable else { throw BridgeSyncError.healthKitUnavailable }
        let metrics = settings.selectedMetrics
        guard !metrics.isEmpty else { throw BridgeSyncError.noMetricsSelected }
        _ = try await folders.resolveFolder()

        let now = Date()
        let today = calendar.startOfDay(for: now)
        let finalizedThrough = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let initialStart = settings.initialHistoryStart
            ?? calendar.date(byAdding: .day, value: -settings.historyWindow.rawValue, to: today)
            ?? today
        // Retain the archive format while keeping new facts private.
        let publish = false

        var events: [VitaHealthEvent] = []
        var pendingDailyCursors: [HealthMetric: Date] = [:]
        var pendingAnchors: [HealthMetric: HKQueryAnchor] = [:]
        var pendingExportedIDs: [HealthMetric: Set<String>] = [:]

        for metric in metrics.sorted(by: { $0.rawValue < $1.rawValue }) where metric.isDailyAggregate {
            let cursor = max(settings.dailyCursor(for: metric) ?? calendar.startOfDay(for: initialStart), calendar.startOfDay(for: initialStart))
            guard cursor < finalizedThrough else { continue }
            if metric == .sleep {
                let samples = try await health.sleepSamples(start: cursor, end: finalizedThrough)
                let grouped = Dictionary(grouping: samples) { sample in VitaDate.dateKey(sample.endDate, calendar: calendar) }
                for dateKey in grouped.keys.sorted() {
                    if let event = HealthEventFactory.sleep(dateKey: dateKey, samples: grouped[dateKey] ?? [], recordedAt: now, publish: publish) {
                        events.append(event)
                    }
                }
            } else {
                var day = cursor
                while day < finalizedThrough {
                    guard let end = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                    if let value = try await health.cumulativeValue(for: metric, start: day, end: end), value > 0 {
                        events.append(HealthEventFactory.dailyQuantity(metric: metric, value: value, start: day, end: end, recordedAt: end.addingTimeInterval(-1), publish: publish))
                    }
                    day = end
                }
            }
            pendingDailyCursors[metric] = finalizedThrough
        }

        for metric in metrics.sorted(by: { $0.rawValue < $1.rawValue }) where !metric.isDailyAggregate {
            let currentIDs = settings.exportedEventIDs(for: metric)
            var nextIDs = currentIDs
            let changes = try await health.anchoredChanges(for: metric, anchor: settings.anchor(for: metric), from: initialStart)

            for sample in changes.added {
                let event: VitaHealthEvent
                switch metric {
                case .workouts:
                    guard let workout = sample as? HKWorkout else { continue }
                    event = HealthEventFactory.workout(workout, recordedAt: workout.endDate, publish: publish)
                case .bloodPressure:
                    guard let correlation = sample as? HKCorrelation else { continue }
                    event = try HealthEventFactory.bloodPressure(correlation, recordedAt: correlation.endDate, publish: publish)
                default:
                    guard let quantity = sample as? HKQuantitySample else { continue }
                    event = try HealthEventFactory.quantitySample(metric: metric, sample: quantity, recordedAt: quantity.endDate, publish: publish)
                }
                guard !nextIDs.contains(event.id) else { continue }
                events.append(event)
                nextIDs.insert(event.id)
            }

            for deletion in changes.deleted {
                let targetID = VitaIdentifier.sampleEvent(metric: metric.rawValue, uuid: deletion.uuid)
                guard nextIDs.contains(targetID) else { continue }
                let corrections = HealthEventFactory.targetCorrections(metric: metric, targetEventID: targetID)
                events.append(HealthEventFactory.deletion(metric: metric, uuid: deletion.uuid, recordedAt: now, targetFacts: corrections))
                nextIDs.remove(targetID)
            }

            pendingAnchors[metric] = changes.newAnchor
            pendingExportedIDs[metric] = nextIDs
        }

        let orderedEvents = events.sorted {
            let leftCorrection = $0.eventType == "user_correction"
            let rightCorrection = $1.eventType == "user_correction"
            if leftCorrection != rightCorrection { return !leftCorrection }
            if $0.occurredAt != $1.occurredAt { return $0.occurredAt < $1.occurredAt }
            return $0.id < $1.id
        }
        let chunks = orderedEvents.chunked(maxCount: 50)
        let receivedAt = VitaDate.string(now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        for (index, chunk) in chunks.enumerated() {
            let bundle = VitaIntakeBundle(
                batchID: VitaIdentifier.batchID(now: now, uuid: UUID()),
                receivedAt: receivedAt,
                sourceTitle: "Vita 健康桥 HealthKit 增量导出",
                events: chunk
            )
            let data = try encoder.encode(bundle)
            let fileName = VitaIdentifier.fileName(now: now, sequence: index + 1, uuid: UUID())
            _ = try await folders.write(data, named: fileName)
        }

        settings.initialHistoryStart = initialStart
        for (metric, cursor) in pendingDailyCursors { settings.setDailyCursor(cursor, for: metric) }
        for (metric, anchor) in pendingAnchors { try settings.setAnchor(anchor, for: metric) }
        for (metric, ids) in pendingExportedIDs { settings.setExportedEventIDs(ids, for: metric) }
        settings.lastSuccessfulSyncAt = now

        await health.enableBackgroundDelivery(for: metrics)
        return HealthSyncResult(exportedEvents: orderedEvents.count, filesWritten: chunks.count, completedAt: Date(), reason: reason)
    }
}

private extension Array {
    func chunked(maxCount: Int) -> [[Element]] {
        guard !isEmpty else { return [] }
        return stride(from: 0, to: count, by: maxCount).map { start in
            Array(self[start..<Swift.min(start + maxCount, count)])
        }
    }
}
