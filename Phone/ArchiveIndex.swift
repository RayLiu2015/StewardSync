import Foundation
import SwiftUI

// The persisted archive remains the source of truth. UI reads a coherent, immutable
// snapshot. None of the derived data, activity timers or caches is written to disk.
struct PhoneArchive {
    let generation: Int
    let state: ArchiveState
    let index: PhoneArchiveIndex

    static let empty = PhoneArchive(generation: -1, state: ArchiveState(), index: .empty)
}

// The top level displays totals, not the contents of every folder. Store two
// counts per folder and only materialize the requested rows on drill-down.
struct ArchiveFolderCount {
    var count = 0
    var pending = 0

    static func totals(_ records: [ArchiveRecord]) -> [ArchiveCollection: Self] {
        var totals: [ArchiveCollection: Self] = [:]
        for record in records {
            let folder = record.browseCollection
            totals[folder, default: Self()].count += 1
            if record.needsReview { totals[folder, default: Self()].pending += 1 }
        }
        return totals
    }
}

struct PhoneArchiveIndex {
    let version: Int
    let sorted: [ArchiveRecord]
    let pending: [ArchiveRecord]
    let pendingPlans: Int
    let folders: [ArchiveCollection: ArchiveFolderCount]
    let recent: RecentPage
    private let position: [UUID: Int]

    static let empty = PhoneArchiveIndex(ArchiveState(), version: -1)

    init(_ state: ArchiveState, version: Int, now: Date = Date()) {
        self.version = version
        let visible = state.visibleRecords
        let sorted = visible.sorted { ($0.occurredAt ?? $0.importedAt) > ($1.occurredAt ?? $1.importedAt) }
        self.sorted = sorted
        pending = sorted.filter(\.needsReview)
        pendingPlans = state.pendingPlanningCount
        folders = ArchiveFolderCount.totals(sorted)
        position = Dictionary(sorted.indices.map { (sorted[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        recent = RecentPage(version: version, records: visible, now: now)
    }

    func record(_ id: UUID) -> ArchiveRecord? {
        position[id].map { sorted[$0] }
    }
}

// The reader handles a notification and an explicit reload arriving together.
// It does no I/O on the UI actor and never rolls back to an earlier generation.
actor PhoneArchiveReader {
    private var latest: PhoneArchive?

    func read(_ store: ArchiveStore, after generation: Int) async throws -> PhoneArchive? {
        guard let next = try await store.snapshot(after: generation) else { return nil }
        if let latest, latest.generation >= next.generation { return latest }
        let index: PhoneArchiveIndex
        if let latest, latest.index.version == next.recordsGeneration {
            index = latest.index
        } else {
            index = PhoneArchiveIndex(next.state, version: next.recordsGeneration)
        }
        let result = PhoneArchive(generation: next.generation, state: next.state, index: index)
        latest = result
        return result
    }
}

struct RecentPage {
    let version: Int
    let now: Date
    let calendar: Calendar
    let overview: ArchiveRecentOverview
    var sleep: SleepCard?

    init(version: Int, records: [ArchiveRecord], now: Date, calendar: Calendar = .current) {
        self.version = version
        self.now = now
        self.calendar = calendar
        overview = ArchiveRecentOverview(records: records, now: now, planningCalendar: calendar)
    }

    struct SleepCard {
        let summary: ArchiveRecentSleep.Summary?
        let unreadableCount: Int
        let records: [ArchiveRecord]
        let fallback: ArchiveRecord?
    }
}

extension ArchiveStore {
    // Stay on the store actor while validating one short batch. Release it
    // between batches so an edit or a sync never waits on the whole history.
    func readSleepBatch(_ batch: [ArchiveRecord]) async throws -> ArchiveRecentSleep {
        try await ArchiveRecentSleep.load(records: batch, isolation: self) { try self.blob($0) }
    }
}

// Careful to cache only parsed, verified intervals. A replacement hash, deletion,
// restore, or change of eligible rows cannot reuse another record's interval.
actor SleepReader {
    private struct Key: Hashable {
        let id: UUID
        let hash: String?
        let updated: Date
        init(_ record: ArchiveRecord) {
            id = record.id
            hash = record.originalBlob
            updated = record.updatedAt
        }
    }
    private var intervals = [Key: ArchiveSleepInterval]()

    func load(_ records: [ArchiveRecord], now: Date, store: ArchiveStore) async throws -> RecentPage.SleepCard {
        let eligible = records.filter {
            $0.channel == .health && $0.facts.contains { $0.name == "片段时长" }
        }
        var cached = [Key: ArchiveSleepInterval]()
        let missing = eligible.filter { record in
            let key = Key(record)
            if let value = intervals[key] { cached[key] = value; return false }
            return true
        }
        var unreadable = 0
        let batchSize = 48
        for offset in stride(from: 0, to: missing.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(missing[offset..<min(offset + batchSize, missing.count)])
            let next = try await store.readSleepBatch(batch)
            unreadable += next.unreadableCount
            let keys = Dictionary(batch.map { ($0.id, Key($0)) }, uniquingKeysWith: { first, _ in first })
            for interval in next.intervals {
                if let key = keys[interval.recordID] { cached[key] = interval }
            }
        }
        try Task.checkCancellation()
        intervals = cached
        let sleep = ArchiveRecentSleep(intervals: Array(cached.values), unreadableCount: unreadable)
        let summary = sleep.summary(now: now)
        let relevant = summary.map { summary in records.filter { summary.recordIDs.contains($0.id) } } ?? records
        let fallback = summary == nil && sleep.unreadableCount == 0
            ? ArchiveOverviewDate.newest(records, now: now).first ?? records.first : nil
        return .init(summary: summary, unreadableCount: sleep.unreadableCount, records: relevant, fallback: fallback)
    }
}

// Owned by the app model instead of by a disposable tab. A quick visit to another
// tab does not cancel the first sleep read or start a second reader on return.
@MainActor final class RecentPages: ObservableObject {
    private struct Key: Equatable {
        let version: Int
        let calendar: Calendar
        let minute: Int
        init(_ version: Int, _ now: Date, _ calendar: Calendar) {
            self.version = version
            self.calendar = calendar
            minute = Int(floor(now.timeIntervalSinceReferenceDate / 60))
        }
    }

    @Published private var updated: RecentPage?
    private var requested: Key?
    private var task: Task<Void, Never>?
    private let reader = SleepReader()

    func page(for index: PhoneArchiveIndex) -> RecentPage {
        if let updated, updated.version == index.version { return updated }
        return index.recent
    }

    func refresh(_ index: PhoneArchiveIndex, store: ArchiveStore, now: Date = Date()) {
        guard index.version >= 0 else { return }
        let calendar = Calendar.current
        let key = Key(index.version, now, calendar)
        guard requested != key else { return }
        requested = key
        task?.cancel()
        let last = page(for: index)
        task = Task { [weak self, reader] in
            do {
                var result = last
                if Key(last.version, last.now, last.calendar) != key {
                    result = await Task.detached(priority: .utility) {
                        RecentPage(version: index.version, records: last.overview.records, now: now, calendar: calendar)
                    }.value
                    try Task.checkCancellation()
                }
                result.sleep = try await reader.load(result.overview.sleepRecords, now: now, store: store)
                try Task.checkCancellation()
                if self?.requested == key {
                    self?.updated = result
                    if (result.sleep?.unreadableCount ?? 0) > 0 { self?.requested = nil }
                }
            } catch {
                if !Task.isCancelled, self?.requested == key { self?.requested = nil }
            }
        }
    }

    func invalidate() {
        task?.cancel()
        requested = nil
        if updated != nil { updated = nil }
    }
}
