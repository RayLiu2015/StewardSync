import SwiftUI
import AppKit
import WristCore

@MainActor final class Center:ObservableObject {
    let root = StewardConfiguration.workspace
    @Published var page:Page = .status
    @Published var sources = [Origin]()
    @Published var items = [Archived]()
    @Published var last:Date?
    @Published var delivery = "正在核对手机收件"
    @Published var readingState = "正在核对本地副本"
    @Published var working = false
    @Published var running = ""
    @Published var result = ""
    private(set) lazy var areas = AreaDesk(root: root)
    let wrist:Desk?
    let reading:MacModel?
    let problem:String?
    var loop:Task<Void,Never>?
    init() {
        let previous = NSWorkspace.shared.runningApplications.contains { app in
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
            app.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        if previous {
            problem = "归集已在运行，请先退出另一个进程。"
            reading = nil
            wrist = nil
            return
        }
        do {
            _ = try StewardConfiguration.prepareWorkspace(in: StewardConfiguration.support)
            let library = try ReadingLibrary(root: StewardConfiguration.support.appendingPathComponent("Reading"))
            let model = MacModel(library:library)
            reading = model
            wrist = Desk()
            problem = nil
            loop = Task { [weak self] in
                await self?.refresh()
                model.start()
                while !Task.isCancelled {
                    try? await Task.sleep(for:.seconds(20))
                    await self?.refresh()
                }
            }
        } catch {
            reading = nil
            wrist = nil
            problem = "无法打开本机资料。请检查应用支持目录中 StewardSyncOpen 的权限与现有索引。"
        }
    }
    private var previousSnapshot:Data?
    func refresh(force: Bool = false) async {
        guard !working, let reading else { return }
        Task { [areas] in await areas.refresh(force: force) }
        working = true
        defer { working = false }
        let root = root, library = reading.library.root, snapshot = reading.library.snapshot
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var projection = snapshot
        projection.cloudToken = nil
        projection.cloudAccount = nil
        let stamp = try? encoder.encode(projection)
        let mirror = stamp == nil || previousSnapshot != stamp
        let stats = await Task.detached(priority:.utility) {
            var text = ""
            do {
                let r = try Receiver.local(root).receive()
                text = r.failed > 0 ? "\(r.failed) 份未通过核对，保留待重试" :
                    r.waiting > 0 ? "\(r.waiting) 份等待 iCloud 下载" :
                    r.received > 0 ? "本次已收存 \(r.received) 份" : "等待新的分享"
            } catch {
                text = StewardConfiguration.paired ? (error as? ParcelIssue)?.localizedDescription ?? "无法核对 iCloud 收件目录" : "本地模式 · 尚未配置手机投递"
            }
            let list = try? Receiver.list(root)
            let statuses = Origin.all(root)
            let count = mirror ? try? ReadingArchive.copy(snapshot,from:library,to:root) : nil
            return (text,list,statuses,count)
        }.value
        delivery = stats.0
        if let list = stats.1 { items = list } else { delivery = "收件清单异常，保留上一次结果" }
        sources = stats.2
        if mirror {
            if let count = stats.3 { previousSnapshot = stamp; readingState = "已核对 \(count) 份录音和笔记" }
            else { readingState = "本地副本待核，原资料仍在拾音库" }
        }
        last = Date()
    }
    func run(_ jobs:[Origin]) async {
        guard running.isEmpty else { return }
        let root = root
        var failures = [String]()
        for job in jobs where !job.args.isEmpty {
            running = job.title
            do { try await Task.detached(priority:.utility) { try job.run(root) }.value }
            catch { failures.append(job.title) }
        }
        running = ""
        result = failures.isEmpty ? "本轮检查结束，请查看各项回执。" : failures.joined(separator:"、")+"未完成，请检查系统权限、同步配置和来源状态。"
        await refresh()
    }
}

@main struct StewardMac: App {
    @NSApplicationDelegateAdaptor(Lifecycle.self) private var lifecycle
    @Environment(\.openWindow) private var openWindow
    private let center = Center()
    var body:some Scene {
        let _ = lifecycle.showHome = { [openWindow] in openWindow(id:"home") }
        let _ = lifecycle.prepareForExit = { [weak center] in center?.reading?.stopRecording() }
        Window("归集",id:"home") {
            MainWindow(center:center)
                .frame(minWidth:1020,minHeight:670)
        }.defaultSize(width:1160,height:760)
            .defaultLaunchBehavior(CommandLine.arguments.contains("--auto-sync") ? .suppressed : .presented)
        MenuBarExtra("归集",systemImage:"tray.and.arrow.down.fill") {
            TrayMenu(center:center)
        }
        Settings {
            TabView {
                if let d = center.wrist { Preferences(d:d).tabItem { Label("腕记",systemImage:"waveform") } }
                if let m = center.reading { ReadingSettings(model:m).tabItem { Label("拾音",systemImage:"book") } }
            }.frame(width:570,height:710).tint(Pine.accent)
        }
    }
}
struct TrayMenu:View {
    @ObservedObject var center:Center
    @Environment(\.openWindow) var open
    var body:some View {
        Text(center.problem ?? center.delivery)
        ForEach(Page.allCases,id:\.self) { page in
            Button(page.rawValue,systemImage:page.symbol) {
                center.page = page
                open(id:"home")
                NSApp.activate(ignoringOtherApps:true)
            }
        }
        Divider()
        Button("检查手机收件") { Task { await center.refresh(force: true) } }.disabled(center.working)
        SettingsLink { Text("设置…") }
        Button("退出归集") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
struct MainWindow: View {
    @ObservedObject var center: Center
    @State private var confirm = false
    var body: some View {
        if let message = center.problem {
            ContentUnavailableView("资料需要核对", systemImage: "externaldrive.badge.exclamationmark", description: Text(message))
        } else if let desk = center.wrist, let library = center.reading {
            VStack(spacing: 0) {
                MainBar(page: $center.page) { NSWorkspace.shared.open(center.root) }
                Divider()
                switch center.page {
                case .status:
                    StatusPane(center: center, desk: desk, areas: center.areas, confirm: $confirm)
                case .inbox:
                    InboxList(center: center)
                case .health:
                    HealthCatalog(root: center.root)
                case .wrist:
                    Inbox(d: desk)
                case .reading:
                    MacLibraryView(model: library)
                }
            }
            .background(Pine.canvas)
            .tint(Pine.accent)
            .confirmationDialog("现在同步五项本地来源？", isPresented: $confirm) {
                Button("开始同步") { Task { await center.run(center.sources) } }
            } message: {
                Text("将读取已配置的健康导出、全部正常备忘录文件夹、可读日历、信息和本地微信导出。仅写入归集专用的本机档案。")
            }
        }
    }
}

private struct StatusPane: View {
    @ObservedObject var center: Center
    @ObservedObject var desk: Desk
    @ObservedObject var areas: AreaDesk
    @State private var showingAreas = false
    @Binding var confirm: Bool
    var body: some View {
        let output = desk.output ? "本机输出已开启" : "本机输出已关闭"
        Dashboard(
            last: center.last, inboxCount: center.items.count, delivery: center.delivery,
            wrist: desk.error.isEmpty ? desk.progress : "收件异常，请核对",
            output: desk.cloudEnabled ? "\(desk.cloudStatus) · \(output)" : output,
            recordings: center.readingState, sources: center.sources, busy: center.working,
            running: center.running, result: center.result,
            select: { center.page = $0 }, refresh: { Task { await center.refresh(force: true) } },
            sync: { confirm = true }, syncOne: { row in Task { await center.run([row]) } },
            folder: { row in NSWorkspace.shared.open(center.root.appendingPathComponent(row.folder)) },
            areaSummary: areas.summary, showAreas: { showingAreas = true }
        )
        .sheet(isPresented: $showingAreas) { AreaHistory(desk: areas) }
    }
}
