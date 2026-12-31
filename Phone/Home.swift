import SwiftUI

struct PhoneHome: View {
    @EnvironmentObject private var queue: PhoneQueue
    @EnvironmentObject private var health: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var help = false
    @State private var wrist = false
    @State private var filter: Filter = .all

    enum Filter: String, CaseIterable {
        case all = "全部", sending = "待发送", waiting = "待回执", received = "已收存"
        func includes(_ item: DispatchItem) -> Bool {
            switch self {
            case .all: true
            case .sending: item.sent == nil && item.confirmed == nil
            case .waiting: item.sent != nil && item.confirmed == nil
            case .received: item.confirmed != nil
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 11) {
                        Postmark(side: 38)
                        Text("归集").font(.largeTitle.bold()).foregroundStyle(Pine.ink)
                        Spacer()
                        Button("分享说明", systemImage: "questionmark.circle") { help = true }
                        Button("核对回执", systemImage: "arrow.clockwise") {
                            Task { await queue.refresh() }
                        }.disabled(queue.busy)
                    }
                    .labelStyle(.iconOnly).font(.title2).buttonStyle(.borderless)
                    .padding(.top, 6)
                    DeliverySummary(items: queue.items, loaded: queue.loaded)
                    if !queue.problem.isEmpty {
                        Label(queue.problem, systemImage: "exclamationmark.circle")
                            .font(.footnote.weight(.medium)).foregroundStyle(Pine.coral)
                    }
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        NavigationLink {
                            ContentView()
                        } label: {
                            ShortcutTile(title: "健康同步", caption: health.statusTitle, icon: "heart.fill", color: Pine.coral)
                        }.accessibilityIdentifier("health-sync")
                        Button { wrist = true } label: {
                            ShortcutTile(title: "腕记", caption: "手表录音与回放", icon: "waveform", color: Pine.accent)
                        }.accessibilityIdentifier("open-wrist")
                    }.buttonStyle(.plain)
                    #if targetEnvironment(simulator)
                    if CommandLine.arguments.contains("--test-share") {
                        ShareLink(item: URL(string:"https://example.invalid/steward-test")!) { Text("测试系统分享") }
                    }
                    #endif
                    HStack {
                        Text("分享记录").font(.title3.bold()).foregroundStyle(Pine.ink)
                        Spacer()
                        Menu {
                            Picker("筛选", selection: $filter) {
                                ForEach(Filter.allCases, id: \.self) { value in
                                    Text(value.rawValue).tag(value)
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(filter.rawValue)
                                Image(systemName: "line.3.horizontal.decrease.circle")
                            }.font(.subheadline.weight(.medium))
                        }
                        .accessibilityLabel("筛选分享记录，\(filter.rawValue)")
                        .disabled(queue.items.isEmpty)
                    }.padding(.top, 4)
                    let visible = queue.items.filter(filter.includes)
                    if visible.isEmpty {
                        if !queue.loaded && queue.problem.isEmpty {
                            ProgressView("正在读取分享记录").frame(maxWidth: .infinity)
                        } else if filter != .all {
                            Button("暂无\(filter.rawValue)的资料，查看全部") { filter = .all }
                                .font(.callout).frame(maxWidth: .infinity).padding(.vertical, 26).pinePaper()
                        } else if queue.loaded {
                            Button { help = true } label: {
                                VStack(spacing: 11) {
                                    PineGlyph(name: "square.and.arrow.up", size: 45)
                                    Text("从系统分享开始").font(.headline).foregroundStyle(Pine.ink)
                                    Text("在照片、文件或浏览器里轻点分享，\n选择「归集」发送到 Mac。")
                                        .font(.subheadline).foregroundStyle(Pine.muted).lineSpacing(3)
                                    Text("查看分享步骤").font(.footnote.weight(.semibold)).foregroundStyle(Pine.accent)
                                }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
                                    .padding(.vertical, 25).pinePaper().contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                    ForEach(visible) { item in
                        NavigationLink {
                            DispatchDetail(id: item.id)
                        } label: {
                            DispatchRow(item: item)
                        }.buttonStyle(.plain).padding(.vertical, -4)
                    }
                }.padding(.horizontal, 20).padding(.bottom, 24)
                    .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .background(Pine.canvas)
            .toolbar(.hidden, for: .navigationBar)
            .refreshable { await queue.refresh() }
            .sheet(isPresented: $wrist) { WristView() }
            .sheet(isPresented: $help) { ShareHelp() }
        }
    }
}

private struct DeliverySummary: View {
    let items: [DispatchItem]
    let loaded: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let confirmed = items.count(where: PhoneHome.Filter.received.includes)
        let waiting = items.count(where: PhoneHome.Filter.waiting.includes)
        let queued = items.count - confirmed - waiting
        VStack(alignment: .leading, spacing: 9) {
            Label("Mac 已收存", systemImage: "desktopcomputer")
                .font(.subheadline.weight(.medium))
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(loaded ? confirmed.formatted() : "—")
                    .font(.system(size: 46, weight: .semibold, design: .rounded))
                    .monospacedDigit().contentTransition(.numericText())
                Text("份").font(.subheadline.weight(.semibold))
            }
            Group {
                if !loaded { Text("尚未确认收件") }
                else if waiting + queued == 0 {
                    Label(items.isEmpty ? "等待首次分享" : "已收到全部回执",
                          systemImage: items.isEmpty ? "paperplane" : "checkmark.circle")
                } else {
                    Text("\(queued) 待发送  ·  \(waiting) 待回执")
                }
            }.font(.footnote.weight(.medium)).foregroundStyle(Pine.cream)
        }.accessibilityElement(children: .combine)
            .foregroundStyle(Pine.cream).padding(.horizontal, 22).padding(.vertical, 20)
            .frame(maxWidth: .infinity, minHeight: 166, alignment: .leading)
            .background {
                PineLandscape().overlay { if typeSize.isAccessibilitySize { Pine.shade.opacity(0.85) } }
            }.clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct ShortcutTile: View {
    let title: String
    let caption: String
    let icon: String
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                PineGlyph(name: icon, color: color, size: 35)
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Pine.muted)
            }.padding(.bottom, 6)
            Text(title).font(.headline).foregroundStyle(Pine.ink)
            Text(caption).font(.caption).foregroundStyle(Pine.muted).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).pinePaper().contentShape(Rectangle())
    }
}

private struct DispatchRow: View {
    let item: DispatchItem
    var body: some View {
        HStack(spacing: 12) {
            PineGlyph(name: item.card.symbol, color: item.card.shelf.color)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.card.originalName).font(.body.weight(.medium)).lineLimit(2).foregroundStyle(Pine.ink)
                Text("\(item.card.shelf.rawValue)  ·  \(item.card.created.formatted(.dateTime.month().day().hour().minute()))")
                    .font(.caption).foregroundStyle(Pine.muted)
                Label(item.state, systemImage: item.confirmed != nil ? "checkmark.circle" : "clock")
                    .font(.caption.weight(.medium)).foregroundStyle(item.confirmed == nil ? Pine.ochre : Pine.accent)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Pine.muted)
        }.padding(15).pinePaper().contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

private struct DispatchDetail: View {
    let id: UUID
    @EnvironmentObject private var queue: PhoneQueue
    var body: some View {
        if let item = queue.items.first(where: { $0.id == id }) {
            Form {
                Section {
                    Label(item.card.originalName, systemImage: item.card.symbol).font(.headline)
                    LabeledContent("状态", value: item.state)
                    LabeledContent("分类", value: item.card.shelf.rawValue)
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(item.card.bytes), countStyle: .file))
                    LabeledContent("分享时间", value: item.card.created.formatted())
                    if let date = item.sent { LabeledContent("提交 iCloud", value: date.formatted()) }
                    if let date = item.confirmed { LabeledContent("Mac 收存", value: date.formatted()) }
                }
                if !item.card.memo.isEmpty { Section("说明") { Text(item.card.memo).textSelection(.enabled) } }
                Section {
                    Label("收件箱 / \(item.card.shelf.rawValue)", systemImage: "folder")
                } footer: {
                    Text("回执只确认原件已保存。健康资料需要单独入档，财务凭证需要单独记账。")
                }
            }.pineList().navigationTitle("分享详情").navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct ShareHelp: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    step("square.and.arrow.up", "打开系统分享菜单", "在任意支持系统分享的应用中选取内容，例如照片、链接、文字或文件。")
                    step("paperplane", "选择「归集」", "没有看到时，横滑到应用列表末尾，轻点「更多」即可找到并加入个人收藏。")
                    step("tray.and.arrow.down", "选好分类，轻点「发送」", "通过个人 iCloud 加密传送。Mac 收存原件后，分享记录会显示回执。")
                } footer: {
                    Text("收件成功后可在 Mac 的「收件箱」查看原件。跨设备投递需要配置自己的 iCloud 容器和接收密钥。")
                }
                Section("其他来源") {
                    Text("腕记由手表采集。拾音的书架、录音和校订在 Mac 端。")
                }
            }.pineList()
                .navigationTitle("如何分享").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
    private func step(_ symbol: String, _ title: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            PineGlyph(name: symbol)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(description).font(.subheadline).foregroundStyle(Pine.muted).lineSpacing(3)
            }
        }.padding(.vertical, 10)
    }
}
