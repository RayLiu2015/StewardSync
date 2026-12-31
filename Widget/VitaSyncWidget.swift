import SwiftUI
import WidgetKit

struct SyncEntry: TimelineEntry {
    let date: Date
    let snapshot: SyncSnapshot
    let area: AreaWidgetStatus
}

struct SyncTimeline: TimelineProvider {
    func placeholder(in context: Context) -> SyncEntry { SyncEntry(date: Date(), snapshot: SyncSnapshot(), area: .init(.unknown)) }
    func getSnapshot(in context: Context, completion: @escaping (SyncEntry) -> Void) {
        completion(SyncEntry(date: Date(), snapshot: SyncSnapshotStore.shared.read(), area: context.isPreview ? .init(.unknown) : .read()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SyncEntry>) -> Void) {
        let now = Date()
        let snapshot = SyncSnapshotStore.shared.read()
        let area = AreaWidgetStatus.read()
        var dates = [now]
        if snapshot.phase == .syncing, let attempt = snapshot.lastAttemptAt,
           attempt.addingTimeInterval(600) > now { dates.append(attempt.addingTimeInterval(600)) }
        if let checked = snapshot.lastCheckedAt, checked.addingTimeInterval(86400) > now {
            dates.append(checked.addingTimeInterval(86400))
        }
        completion(Timeline(entries: dates.sorted().map { SyncEntry(date: $0, snapshot: snapshot, area: area) },
                            policy: .after(now.addingTimeInterval(3600))))
    }
}

@main
struct VitaSyncWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SyncSnapshotStore.widgetKind, provider: SyncTimeline()) { entry in
            SyncWidgetView(entry: entry)
        }
        .configurationDisplayName("归集 · 同步")
        .description("查看健康核对状态和 Mac 收存位置的时间。轻点同步健康。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
