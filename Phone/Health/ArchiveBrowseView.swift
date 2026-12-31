import SwiftUI

struct ArchiveListView: View {
    var search = ArchiveSearch()
    @EnvironmentObject private var model: NativeAppModel
    @State private var filter = ArchiveBrowseFilter()
    @State private var selectedOverviewRecordID: UUID?

    var body: some View {
        let index = model.archive.index
        let request = ArchiveRequest(version: index.version, filter: filter, scope: .all)
        let result = search.page(request, index: index)
        let records = result?.records ?? []
        let collections = result?.collections ?? [:]
        NavigationStack {
            List {
                if filter.query.isEmpty {
                    ArchiveRecentOverviewView(recent: model.recent) { id in
                        guard selectedOverviewRecordID == nil else { return }
                        selectedOverviewRecordID = id
                    }
                }
                ArchiveFilterSection(filter: $filter, heading: "分类浏览筛选")
                if result == nil {
                    ProgressView("正在筛选…")
                } else if filter.query.isEmpty {
                    Section {
                        ForEach(ArchiveCollection.allCases) { collection in
                            let count = result?.folders[collection] ?? ArchiveFolderCount()
                            NavigationLink {
                                ArchiveCollectionView(collection: collection, filter: filter)
                            } label: {
                                ArchiveFolderRow(title: collection.title, subtitle: collection.subtitle,
                                                 symbol: collection.symbol, totals: count)
                            }
                            .accessibilityIdentifier("archive-collection-\(collection.id)")
                        }
                    } header: {
                        Text("按分类浏览 · \(records.count) 份资料")
                    } footer: {
                        Text("先选一类，再查看具体资料。报告与就医材料集中放在最前面。")
                    }
                    Section {
                        NavigationLink {
                            ArchiveRecordsView(title: "全部资料", initialFilter: filter)
                        } label: {
                            Label("全部资料（\(records.count)）", systemImage: "list.bullet")
                        }
                        .accessibilityIdentifier("archive-all-records")
                    }
                } else if records.isEmpty {
                    ArchiveEmptyResults()
                } else {
                    ForEach(ArchiveCollection.allCases) { collection in
                        if let members = collections[collection] {
                            Section("\(collection.title) · \(members.count)") {
                                ArchiveRecordLinks(records: members)
                            }
                        }
                    }
                }
            }
            .task(id: request) { await search.update(request, index: index) }
            .pineList().searchable(text: $filter.search, prompt: "搜索全部档案")
            .navigationTitle("健康档案")
            .navigationDestination(item: $selectedOverviewRecordID) { id in
                RecordDetailView(id: id)
            }
        }
    }
}

struct ArchiveCollectionView: View {
    var search = ArchiveSearch()
    @EnvironmentObject private var model: NativeAppModel
    let collection: ArchiveCollection
    @State var filter: ArchiveBrowseFilter

    var body: some View {
        let index = model.archive.index
        let request = ArchiveRequest(version: index.version, filter: filter, scope: .collection(collection))
        let result = search.page(request, index: index)
        let records = result?.records ?? []
        let groups = result?.groups ?? []
        List {
            ArchiveFilterSection(filter: $filter)
            if result == nil {
                ProgressView("正在筛选…")
            } else if records.isEmpty {
                ArchiveEmptyResults()
            } else if filter.query.isEmpty && (collection.categories.count > 1 || collection == .measurements) {
                Section(collection == .measurements ? "按指标浏览" : "按资料类型浏览") {
                    ForEach(groups) { group in
                        NavigationLink {
                            ArchiveRecordsView(title: group.title, collection: collection,
                                               groupCategory: group.category, measurement: group.measurement,
                                               initialFilter: filter)
                        } label: {
                            ArchiveFolderRow(title: group.title, subtitle: nil, symbol: group.symbol, totals: ArchiveFolderCount(count: group.records.count, pending: group.records.count(where: \.needsReview)))
                        }
                        .accessibilityIdentifier("archive-group-\(group.id)")
                    }
                }
                Section {
                    NavigationLink("查看此分类全部资料（\(records.count)）") {
                        ArchiveRecordsView(title: collection.title, collection: collection, initialFilter: filter)
                    }
                }
            } else {
                Section("\(records.count) 份资料") { ArchiveRecordLinks(records: records) }
            }
        }
        .navigationTitle(collection.title)
        .task(id: request) { await search.update(request, index: index) }
        .pineList().searchable(text: $filter.search, prompt: "搜索\(collection.title)")
    }
}

private struct ArchiveRecordsView: View {
    var search = ArchiveSearch()
    @EnvironmentObject private var model: NativeAppModel
    let title: String
    let collection: ArchiveCollection?
    let groupCategory: ArchiveCategory?
    let measurement: ArchiveMeasurement?
    @State private var filter: ArchiveBrowseFilter

    init(title: String, collection: ArchiveCollection? = nil, groupCategory: ArchiveCategory? = nil,
         measurement: ArchiveMeasurement? = nil, initialFilter: ArchiveBrowseFilter) {
        self.title = title
        self.collection = collection
        self.groupCategory = groupCategory
        self.measurement = measurement
        _filter = State(initialValue: initialFilter)
    }

    var body: some View {
        let index = model.archive.index
        let request = ArchiveRequest(version: index.version, filter: filter, scope: .records(collection, groupCategory, measurement))
        let result = search.page(request, index: index)
        let records = result?.records ?? []
        List {
            ArchiveFilterSection(filter: $filter, showsCategories: collection == nil)
            if result == nil {
                ProgressView("正在筛选…")
            } else if records.isEmpty {
                ArchiveEmptyResults()
            } else {
                Section("\(records.count) 份资料 · 最近在前") { ArchiveRecordLinks(records: records) }
            }
        }
        .navigationTitle(title)
        .task(id: request) { await search.update(request, index: index) }
        .pineList().searchable(text: $filter.search, prompt: "标题、日期、内容或来源")
    }
}

private struct ArchiveFilterSection: View {
    @Binding var filter: ArchiveBrowseFilter
    var showsCategories = false
    var heading: String?

    var body: some View {
        Section {
            Picker("来源", selection: $filter.channel) {
                Text("全部来源").tag(nil as ArchiveChannel?)
                ForEach(ArchiveChannel.allCases) { channel in Text(channel.title).tag(Optional(channel)) }
            }
            .tint(VitaStyle.green)
            .accessibilityIdentifier("archive-source-filter")
            if showsCategories {
                Picker("类型", selection: $filter.category) {
                    Text("全部类型").tag(nil as ArchiveCategory?)
                    ForEach(ArchiveCategory.allCases) { category in Text(category.title).tag(Optional(category)) }
                }
            }
            Toggle("只看待核对", isOn: $filter.onlyPending)
                .accessibilityIdentifier("archive-pending-filter")
        } header: {
            if let heading { Text(heading) }
        }
    }
}

private struct ArchiveFolderRow: View {
    let title: String
    let subtitle: String?
    let symbol: String
    let totals: ArchiveFolderCount
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .center, spacing: 13) {
            Image(systemName: symbol).font(.title3).foregroundStyle(VitaStyle.green)
                .frame(width: 42, height: 46)
                .background(VitaStyle.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline).foregroundStyle(.primary)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                let pending = totals.pending
                if pending > 0 {
                    Text("\(pending) 份待核对").font(.caption).foregroundStyle(VitaStyle.green)
                }
                if dynamicTypeSize.isAccessibilitySize {
                    Text("\(totals.count) 份资料").font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !dynamicTypeSize.isAccessibilitySize {
                Text(totals.count.formatted()).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
    }
}

private struct ArchiveRecordLinks: View {
    let records: [ArchiveRecord]
    var body: some View {
        ForEach(records) { record in
            NavigationLink { RecordDetailView(id: record.id) } label: { RecordRow(record: record, card: false) }
        }
    }
}

private struct ArchiveEmptyResults: View {
    var body: some View {
        ContentUnavailableView("这里还没有资料", systemImage: "tray",
                               description: Text("添加资料或调整搜索、来源和待核对条件后，会显示在这里。"))
            .listRowBackground(Color.clear)
    }
}
