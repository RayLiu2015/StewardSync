import SwiftUI
import AppKit

@MainActor final class AreaDesk: ObservableObject {
    let archive: AreaArchive
    @Published private(set) var latest: AreaRecord?
    @Published private(set) var issue = ""
    @Published private(set) var busy = false
    private var scanned: Date?

    init(root: URL) { archive = AreaArchive(base: root) }

    var summary: String {
        guard StewardConfiguration.paired else { return "本地模式 · 尚未配置位置同步" }
        if !issue.isEmpty { return issue }
        guard let latest else { return "在 iPhone「连接」中开启 · 每 10 分钟尝试记录" }
        let measured = latest.fix.sampledAt.formatted(.dateTime.month().day().hour().minute())
        let received = latest.receivedAt.formatted(.dateTime.month().day().hour().minute())
        return "\(measured) 采集    ·    \(received) Mac 收存"
    }

    func refresh(force: Bool = false) async {
        guard StewardConfiguration.paired, !busy else { return }
        busy = true
        defer { busy = false }
        let archive = archive
        let reload = force || scanned.map { Date().timeIntervalSince($0) > 600 } ?? true
        let previous = latest
        let result = await Task.detached(priority: .utility) { () -> (AreaRecord?, String, Bool) in
            var current = previous
            var issue = ""
            var checked = false
            do {
                let stats = try AreaReceiver(Receiver.local(archive.base)).receive()
                if stats.failed > 0 { issue = "\(stats.failed) 条未通过核验，已保留待查" }
                else if stats.waiting > 0 { issue = "\(stats.waiting) 条等待 iCloud 下载" }
                if let row = stats.latest, current == nil || row.fix.sampledAt > current!.fix.sampledAt { current = row }
            } catch { issue = "位置收件暂不可用，稍后重试" }
            if reload {
                do { current = try archive.latest(); checked = true }
                catch { issue = "位置档案需要核对，已保留原件" }
            }
            return (current, issue, checked)
        }.value
        if result.0 != latest { latest = result.0 }
        if result.1 != issue { issue = result.1 }
        if result.2 { scanned = Date() }
    }
}

struct AreaHistory: View {
    @ObservedObject var desk: AreaDesk
    @Environment(\.dismiss) private var dismiss
    @State private var days = [String]()
    @State private var selected = ""
    @State private var rows = [AreaRecord]()
    @State private var failed = false
    @State private var loading = true
    @State private var revision = 0

    private func load() async {
        let archive = desk.archive, day = selected
        loading = true
        let data = await Task.detached(priority: .userInitiated) { () -> ([String], String, [AreaRecord])? in
            do {
                let choices = try archive.days()
                let key = choices.contains(day) ? day : choices.first ?? ""
                return (choices, key, key.isEmpty ? [] : try archive.records(on: key))
            } catch { return nil }
        }.value
        guard !Task.isCancelled else { return }
        if let data {
            days = data.0
            selected = data.1
            rows = data.2
        } else { rows = [] }
        failed = data == nil
        loading = false
    }

    private func reveal() {
        let archive = desk.archive
        Task {
            if let root = try? await Task.detached(priority: .userInitiated, operation: { try archive.directory() }).value {
                NSWorkspace.shared.open(root)
            }
        }
    }

    private func sampleClock(_ fix: AreaFix) -> String {
        let minutes = (Int(fix.sampledAt.timeIntervalSince1970) / 60 + fix.utcOffsetMinutes) % 1440
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                PineGlyph(name: "location.fill")
                VStack(alignment: .leading, spacing: 3) {
                    Text("大概位置").font(.title2.bold())
                    Text("按采集地日期分组 · 新记录采用约 \(AreaGrid.current.label)网格").font(.callout).foregroundStyle(Pine.muted)
                }
                Spacer()
                Button("打开位置目录", systemImage: "folder") { reveal() }.disabled(days.isEmpty)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Divider()
            HStack {
                if !days.isEmpty {
                    Picker("日期", selection: $selected) {
                        ForEach(days, id: \.self) { day in Text(day).tag(day) }
                    }.labelsHidden().frame(width: 150)
                    Text("\(rows.count) 条").monospacedDigit().foregroundStyle(Pine.muted)
                }
                Spacer()
                if !desk.issue.isEmpty { Text(desk.issue).foregroundStyle(Pine.ochre) }
                Button("检查收件", systemImage: "arrow.clockwise") {
                    Task { await desk.refresh(force: true); revision += 1 }
                }.disabled(desk.busy || loading)
            }
            Group {
                if loading { ProgressView("正在核对…") }
                else if failed {
                    ContentUnavailableView("位置档案需要核对", systemImage: "exclamationmark.triangle",
                                           description: Text("原件已保留。请核对目录和记录校验值。"))
                } else if rows.isEmpty {
                    ContentUnavailableView("还没有位置记录", systemImage: "location.circle",
                                           description: Text("在 iPhone 打开「栖集 → 连接 → 大概位置」，开启定期记录。"))
                } else {
                    Table(rows) {
                        TableColumn("采集地时间") { row in Text(sampleClock(row.fix)).monospacedDigit() }.width(86)
                        TableColumn("网格边长") { row in Text(row.fix.schema.label) }.width(68)
                        TableColumn("网格中心 · 纬度，经度") { row in
                            Text(row.entry.gridCenterWGS84).monospacedDigit().textSelection(.enabled)
                        }
                        TableColumn("系统估计误差") { row in Text(row.fix.uncertainty.label(for: row.fix.schema)) }.width(108)
                        TableColumn("Mac 收存") { row in
                            Text(row.receivedAt.formatted(.dateTime.month().day().hour().minute())).monospacedDigit()
                        }.width(144)
                    }.tableStyle(.inset(alternatesRowBackgrounds: true))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).pinePaper(12)
            Text("中心点由网格计算得出。iOS 的定位误差可能更大，空白时段没有补记。")
                .font(.callout).foregroundStyle(Pine.muted)
        }
        .padding(24).frame(width: 780, height: 490)
        .background(Pine.canvas).foregroundStyle(Pine.ink).tint(Pine.accent)
        .task(id: "\(selected)/\(revision)/\(desk.latest?.id ?? "")") { await load() }
    }
}
