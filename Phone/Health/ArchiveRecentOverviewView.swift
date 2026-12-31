import SwiftUI

struct ArchiveRecentOverviewView: View {
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var recent: RecentPages
    let onSelectRecord: (UUID) -> Void
    var body: some View {
            let index = model.archive.index
            let page = recent.page(for: index)
            let overview = page.overview
            let now = page.now
            Group {
                Section {
                    sleepCard(page)
                        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { date in
                            if scenePhase == .active { recent.refresh(index, store: model.store, now: date) }
                        }
                        .task(id: index.version) { recent.refresh(index, store: model.store) }
                    exerciseCard(overview)
                    plansCard(overview, now: now)
                } header: {
                    Text("最近概览")
                } footer: {
                    Text("睡眠和运动显示最近有记录的一天；日程与待办显示今天全天，循环事项按重复规则显示。")
                }

                Section("身体测量 · 各项最新记录") {
                    if overview.measurements.isEmpty {
                        emptyLink("暂无已归档的测量指标", collection: .measurements)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                                 count: dynamicTypeSize.isAccessibilitySize ? 1 : 2),
                                  alignment: .leading, spacing: 20) {
                            ForEach(overview.measurements) { metric in
                                // Multiple NavigationLinks in one List row can all activate on one tap.
                                // Keep each cell's hit target independent; the parent owns one destination.
                                Button { onSelectRecord(metric.record.id) } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(metric.title).font(.subheadline).foregroundStyle(.secondary)
                                            Spacer(minLength: 4)
                                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                                .accessibilityHidden(true)
                                        }
                                        Text(metric.value).font(.title3.weight(.semibold)).foregroundStyle(VitaStyle.green)
                                            .lineLimit(2).minimumScaleFactor(0.8)
                                        Text(ArchiveOverviewDate.label(metric.record)).font(.caption).foregroundStyle(.secondary)
                                        Text(metric.isDailyTotal ? "当日累计" : "最近一次记录").font(.caption).foregroundStyle(.secondary)
                                        if metric.record.needsReview { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("archive-latest-metric-\(metric.id)")
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }

                Section("最近体检与就医") {
                    medicalCard("最近一次体检", record: overview.examination, empty: "暂无已归档的体检资料", symbol: "doc.text.magnifyingglass")
                    medicalCard("最近一次就医", record: overview.visit, empty: "暂无已归档的门诊或出院资料", symbol: "cross.case")
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { recent.refresh(index, store: model.store) }
            }
    }

    @ViewBuilder private func sleepCard(_ page: RecentPage) -> some View {
        let sleep = page.sleep
        let summary = sleep?.summary
        let records = sleep?.records ?? page.overview.sleepRecords
        OverviewSourceLink(title: "睡眠", records: records, collection: .lifestyle) {
            overviewLabel("睡眠", symbol: "moon.zzz")
            if sleep == nil {
                Text("正在读取最近的睡眠记录…").font(.subheadline).foregroundStyle(.secondary)
            } else if let summary {
                if let seconds = summary.asleepSeconds {
                    Text(ArchiveRecentSleep.durationLabel(seconds)).font(.title2.weight(.semibold)).foregroundStyle(VitaStyle.green)
                    Text("已记录睡眠 · 重叠时段只计一次").font(.caption).foregroundStyle(.secondary)
                } else if let seconds = summary.inBedSeconds {
                    Text("在床 \(ArchiveRecentSleep.durationLabel(seconds))").font(.title3.weight(.semibold)).foregroundStyle(VitaStyle.green)
                    Text("暂无睡眠阶段记录，不能据此确定实际睡眠时长。").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text((sleep?.unreadableCount ?? 0) > 0 ? "部分原始片段暂不可读，请查看资料" : "暂无可计算时长的睡眠阶段记录")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text("最近24小时 · 截至\(ArchiveOverviewDate.label(summary.end, time: true))")
                    .font(.caption).foregroundStyle(.secondary)
                if records.contains(where: \.needsReview) { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
            } else if (sleep?.unreadableCount ?? 0) > 0 {
                Text("原始睡眠片段暂不可读，请查看资料").font(.subheadline).foregroundStyle(.secondary)
            } else if let record = sleep?.fallback {
                Text(record.title).font(.subheadline.weight(.semibold))
                Text(ArchiveRecentOverview.excerpt(record)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Text(ArchiveOverviewDate.label(record)).font(.caption).foregroundStyle(.secondary)
                if record.needsReview { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
            } else {
                Text("暂无已归档的睡眠记录").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("archive-recent-sleep")
    }

    private func exerciseCard(_ overview: ArchiveRecentOverview) -> some View {
        OverviewSourceLink(title: "最近一天的运动", records: overview.exercise, collection: .lifestyle) {
            overviewLabel("运动", symbol: "figure.walk")
            if let first = overview.exercise.first {
                Text("\(ArchiveOverviewDate.label(ArchiveOverviewDate.date(first)!)) · \(overview.exercise.count) 条运动记录")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(overview.exercise.prefix(2))) { record in
                    Text(record.title).font(.subheadline.weight(.semibold))
                    Text(ArchiveRecentOverview.excerpt(record)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if record.needsReview { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
                }
                if overview.exercise.count > 2 { Text("查看当天全部运动").font(.caption).foregroundStyle(VitaStyle.green) }
            } else { Text("暂无日期明确的运动记录").font(.subheadline).foregroundStyle(.secondary) }
        }
        .accessibilityIdentifier("archive-recent-exercise")
    }

    private func plansCard(_ overview: ArchiveRecentOverview, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            overviewLabel("今天的日程与待办", symbol: "calendar")
            Text(now.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().weekday(.wide)) + " · 全天")
                .font(.caption).foregroundStyle(.secondary)
            if overview.plans.isEmpty {
                Text("今天暂无已归档的健康相关安排").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(overview.plans) { item in
                    Button { onSelectRecord(item.record.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.record.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }
                            Text(item.timeLabel(now: now)).font(.caption).foregroundStyle(.secondary)
                            if let rule = item.recurrenceLabel {
                                Label(rule, systemImage: "repeat").font(.caption).foregroundStyle(VitaStyle.green)
                            }
                            if let status = item.statusLabel { Text(status).font(.caption).foregroundStyle(.secondary) }
                            if item.record.needsReview { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }.buttonStyle(.borderless)
                        .accessibilityIdentifier("archive-today-plan-\(item.id)")
                }
                Text("共 \(overview.plans.count) 条 · 计划不代表实际执行").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("archive-recent-plans")
    }

    private func medicalCard(_ title: String, record: ArchiveRecord?, empty: String, symbol: String) -> some View {
        OverviewSourceLink(title: title, records: record.map { [$0] } ?? [], collection: .medical) {
            overviewLabel(title, symbol: symbol)
            if let record {
                Text(ArchiveOverviewDate.label(record)).font(.caption).foregroundStyle(.secondary)
                Text(record.title).font(.subheadline.weight(.semibold))
                if record.needsReview { Text("内容待核对").font(.caption).foregroundStyle(.orange) }
                Text(ArchiveRecentOverview.excerpt(record)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else { Text(empty).font(.subheadline).foregroundStyle(.secondary) }
        }
    }

    private func overviewLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.headline).foregroundStyle(VitaStyle.green)
    }

    private func emptyLink(_ title: String, collection: ArchiveCollection) -> some View {
        NavigationLink { ArchiveCollectionView(collection: collection, filter: ArchiveBrowseFilter()) } label: {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

private struct OverviewSourceLink<Content: View>: View {
    let title: String
    let records: [ArchiveRecord]
    let collection: ArchiveCollection
    @ViewBuilder var content: () -> Content

    var body: some View {
        NavigationLink {
            if let record = records.first, records.count == 1 {
                RecordDetailView(id: record.id)
            } else if records.isEmpty {
                ArchiveCollectionView(collection: collection, filter: ArchiveBrowseFilter())
            } else {
                OverviewSourcesView(title: title, ids: Set(records.map(\.id)))
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) { content() }
                .padding(.vertical, 6)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct OverviewSourcesView: View {
    @EnvironmentObject private var model: NativeAppModel
    let title: String
    let ids: Set<UUID>
    var body: some View {
        List {
            ForEach(model.sortedRecords.filter { ids.contains($0.id) }) { record in
                NavigationLink { RecordDetailView(id: record.id) } label: { RecordRow(record: record, card: false) }
            }
        }
        .navigationTitle(title)
    }
}
