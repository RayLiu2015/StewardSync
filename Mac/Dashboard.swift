import SwiftUI

enum Page:String, CaseIterable {
    case status = "同步概览", inbox = "收件箱", health = "健康档案", wrist = "腕记", reading = "拾音"
    var symbol:String {
        switch self {
        case .status: return "arrow.triangle.2.circlepath"
        case .inbox: return "tray"
        case .health: return "heart.text.square"
        case .wrist: return "waveform"
        case .reading: return "books.vertical"
        }
    }
}

struct MainBar: View {
    @Binding var page: Page
    let openFolder: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 11) {
                Postmark(side: 34)
                Text("栖集").font(.system(size: 21, weight: .bold)).foregroundStyle(Pine.ink)
            }.frame(width: 125, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                ForEach(Array(Page.allCases.enumerated()), id: \.element) { index, section in
                    PageButton(item: section, selected: page == section) { page = section }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                        .help("\(section.rawValue)  ⌘\(index + 1)")
                }
            }
            Spacer(minLength: 0)
            Button(action: openFolder) {
                Label("工作目录", systemImage: "folder").font(.body.weight(.medium))
                    .foregroundStyle(Pine.accent).padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Pine.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).frame(width: 125, alignment: .trailing)
        }.padding(.horizontal, 30).padding(.vertical, 13).background(Pine.paper)
    }
}

private struct PageButton: View {
    let item: Page
    let selected: Bool
    let select: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: select) {
            Label(item.rawValue, systemImage: item.symbol).font(.body.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Pine.onAction : Pine.ink)
                .padding(.vertical, 9).padding(.horizontal, 14)
                .background(selected ? Pine.action : Pine.accent.opacity(hovered ? 0.095 : 0),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct Dashboard: View {
    let last: Date?
    let inboxCount: Int
    let delivery, wrist, output, recordings: String
    let sources: [Origin]
    let busy: Bool
    let running, result: String
    let select: (Page) -> Void
    let refresh, sync: () -> Void
    let syncOne, folder: (Origin) -> Void
    var areaSummary: String = "在 iPhone「连接」中开启 · 每 10 分钟尝试记录"
    var showAreas: () -> Void = {}

    var body: some View {
        GeometryReader { proxy in
            overview(compact: proxy.size.height < 665)
        }
    }

    private func overview(compact: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 9 : 14) {
                HStack(spacing: 13) {
                    Text("跨设备收件").font(.title2.bold()).foregroundStyle(Pine.ink)
                    if let last {
                        Text("上次检查  \(last.formatted(.dateTime.hour().minute().second()))")
                            .font(.callout).monospacedDigit().foregroundStyle(Pine.muted)
                    }
                    Spacer()
                    Button("检查收件", systemImage: "arrow.clockwise", action: refresh)
                        .controlSize(.large).disabled(busy).keyboardShortcut("r", modifiers: .command)
                }
                HStack(alignment: .top, spacing: 16) {
                    Button { select(.inbox) } label: {
                        VStack(alignment: .leading, spacing: 9) {
                            Label("手机分享", systemImage: "iphone").font(.body.weight(.semibold))
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Text(last == nil ? "—" : inboxCount.formatted()).font(.system(size: 34, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                Text("份已收存").font(.callout)
                            }
                            Text(delivery).lineLimit(2).font(.callout).lineSpacing(2).help(delivery)
                        }
                        .padding(.horizontal, 20).padding(.trailing, 112).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: compact ? 121 : 132, alignment: .leading)
                        .foregroundStyle(Pine.cream)
                        .background { PineLandscape() }
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    shortcut(.wrist, description: wrist, detail: output, color: Pine.accent, compact: compact)
                    shortcut(.reading, description: recordings, detail: "录音、想法与书摘", color: Pine.coral, compact: compact)
                }
                Button(action: showAreas) {
                    HStack(spacing: 13) {
                        PineGlyph(name: "location.fill", size: 30)
                        Text("大概位置").font(.body.weight(.semibold)).foregroundStyle(Pine.ink)
                        Text(areaSummary).font(.callout).monospacedDigit().foregroundStyle(Pine.muted)
                            .lineLimit(2).help(areaSummary)
                        Spacer()
                        Text("按天查看").font(.callout.weight(.medium)).foregroundStyle(Pine.accent)
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Pine.muted)
                    }
                    .padding(.horizontal, 18).padding(.vertical, compact ? 7 : 10)
                    .pinePaper(14).contentShape(Rectangle())
                }.buttonStyle(.plain)
                HStack(spacing: 13) {
                    Text("本机归档").font(.title2.bold()).foregroundStyle(Pine.ink)
                    Label("手动同步", systemImage: "hand.tap").font(.callout).foregroundStyle(Pine.muted)
                    Spacer()
                    if !running.isEmpty {
                        ProgressView().controlSize(.small)
                        Text("正在核对\(running)").font(.callout).foregroundStyle(Pine.muted)
                    }
                    Button(action: sync) {
                        Label("同步本地来源", systemImage: "arrow.triangle.2.circlepath")
                            .font(.body.weight(.medium)).foregroundStyle(Pine.onAction)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Pine.action, in: Capsule())
                    }.buttonStyle(.plain).opacity(running.isEmpty && !sources.isEmpty ? 1 : 0.5)
                        .disabled(!running.isEmpty || sources.isEmpty)
                }.padding(.top, 2)
                VStack(spacing: 0) {
                    if sources.isEmpty {
                        ProgressView("正在读取归档记录").padding(34).frame(maxWidth: .infinity)
                    }
                    ForEach(sources) { source in
                        if source.id != sources.first?.id { Divider().padding(.leading, 63) }
                        OriginRow(item: source, compact: compact, disabled: !running.isEmpty,
                                  sync: { syncOne(source) }, folder: { folder(source) })
                    }
                }.padding(.vertical, 4).pinePaper()
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "info.circle")
                    Text(result.isEmpty ? "只在你发起同步时归档。健康需要配置 iCloud 和 Node.js。微信只整理本地导出，信息从首次同步当天开始。" : result)
                }.font(.callout).foregroundStyle(Pine.muted)
            }.frame(maxWidth: 1190).padding(.horizontal, 32).padding(.vertical, compact ? 11 : 16).frame(maxWidth: .infinity)
        }.background(Pine.canvas)
    }

    private func shortcut(_ item: Page, description: String, detail: String, color: Color, compact: Bool) -> some View {
        Button { select(item) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    PineGlyph(name: item.symbol, color: color, size: 35)
                    Text(item == .reading ? "拾音" : item.rawValue).font(.headline).foregroundStyle(Pine.ink)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Pine.muted)
                }
                Spacer(minLength: 0)
                Text(description).font(.title3.weight(.semibold)).lineLimit(2).foregroundStyle(Pine.ink)
                Text(detail).font(.callout).foregroundStyle(Pine.muted).lineLimit(1).help(detail)
            }
            .padding(.vertical, compact ? 11 : 14).padding(.horizontal, 20)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: compact ? 121 : 132)
            .pinePaper().contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct OriginRow: View {
    let item: Origin
    let compact: Bool
    let disabled: Bool
    let sync, folder: () -> Void
    @State private var hovered = false
    private var color: Color {
        switch item.icon {
        case "heart", "calendar": Pine.coral
        case "note.text", "bag": Pine.ochre
        default: Pine.accent
        }
    }
    var body: some View {
        HStack(spacing: 14) {
            PineGlyph(name: item.icon, color: color, size: 31)
            Text(item.title).font(.body.weight(.semibold)).frame(width: 95, alignment: .leading).foregroundStyle(Pine.ink)
            HStack(spacing: 7) {
                if item.issues { Image(systemName: "exclamationmark.circle").accessibilityLabel("待核对") }
                Text(item.summary).font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }.foregroundStyle(item.issues ? Pine.coral : Pine.muted)
            Spacer(minLength: 4)
            Text(item.checked?.formatted(.dateTime.month().day().hour().minute()) ?? "暂无时间")
                .font(.callout).monospacedDigit().foregroundStyle(Pine.muted)
            HStack(spacing: 12) {
                Button("同步\(item.title)", systemImage: "arrow.clockwise", action: sync)
                    .help("同步\(item.title)").disabled(disabled).frame(width: 28, height: 28)
                Button("打开\(item.title)目录", systemImage: "folder", action: folder)
                    .help("打开\(item.title)目录").frame(width: 28, height: 28)
            }.labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(Pine.accent)
        }
        .frame(minHeight: compact ? 38 : 44).padding(.vertical, 3).padding(.horizontal, 18)
        .background(Pine.accent.opacity(hovered ? 0.04 : 0), in: RoundedRectangle(cornerRadius: 14))
        .onHover { hovered = $0 }
    }
}
