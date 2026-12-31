import SwiftUI
import WidgetKit

@main struct StewardPhone: App {
    @UIApplicationDelegateAdaptor(StewardDelegate.self) private var delegate
    @Environment(\.scenePhase) private var appPhase
    @State private var ready = false
    @State private var problem = false
    var body:some Scene {
        WindowGroup {
            if ready { PhoneTabs() }
            else if problem {
                ContentUnavailableView("迁移待核对",systemImage:"externaldrive.badge.exclamationmark",
                    description:Text("健康档案未通过核验，原件已保留。请保留本机应用，核对资料库和备份。"))
            } else {
                VStack(spacing: 18) {
                    Postmark(side: 76)
                    ProgressView("正在核验本机资料…").font(.callout).tint(Pine.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Pine.canvas.ignoresSafeArea())
                .task {
                    do {
                        try await Task.detached(priority:.userInitiated) {
                            let support = URL.applicationSupportDirectory
                            let packet = URL.libraryDirectory.appendingPathComponent("StewardTransfer.plist")
                            if Storage.fm.fileExists(atPath:packet.path) {
                                _ = try Storage.directory(support,create:true)
                                _ = try Transfer.apply(packet:packet,support:support,defaults:.standard) { bytes in
                                    let state = try JSONDecoder().decode(ArchiveState.self,from:bytes)
                                    guard state.schemaVersion == 1, !state.records.isEmpty else { throw ParcelIssue.invalid }
                                }
                            }
                            // A new installation has no index until the first local save.
                            let index = support.appendingPathComponent("VitaArchive/archive.json")
                            if Storage.fm.fileExists(atPath: index.path) { try Storage.regular(index) }
                        }.value
                        ready = true
                    } catch { problem = true }
                }
            }
        }
        .onChange(of: appPhase, initial: true) { _, phase in
            AreaTracker.shared.foreground(phase == .active)
        }
    }
}
struct PhoneTabs:View {
    @Environment(\.scenePhase) private var scene
    @StateObject private var health = AppModel()
    private let native = NativeAppModel.shared
    @StateObject private var box = PhoneQueue()
    var body:some View {
        Group {
            VitaRootView().environmentObject(health).environmentObject(native).environmentObject(box)
                .onOpenURL { health.openSyncURL($0) }
                .task(id:scene) {
                    guard scene == .active else { return }
                    await WristPhoneLibrary.ageCachedAudio()
                }
                .task(id:scene) {
                    guard scene == .active else { return }
                    while !Task.isCancelled {
                        AreaTracker.shared.flush()
                        await box.refresh(automatic: true)
                        try? await Task.sleep(for:.seconds(18))
                    }
                }
        }
    }
}

@MainActor final class PhoneQueue: ObservableObject {
    @Published var items = [DispatchItem]()
    @Published var busy = false
    @Published var loaded = false
    @Published var problem = ""
    private var checking = false
    func refresh(automatic: Bool = false) async {
        guard StewardConfiguration.paired else {
            loaded = true
            problem = "本地模式 · 配置 iCloud 和 Mac 接收密钥后可投递"
            return
        }
        guard !checking else { return }
        checking = true
        if !automatic { busy = true }
        defer {
            checking = false
            if !automatic { busy = false }
        }
        let result = await Task.detached(priority:.utility) { () -> ([DispatchItem]?,String) in
            do {
                let box = try Outbox.phone()
                let list = try box.list()
                let waiting = list.filter { $0.confirmed == nil }
                if waiting.isEmpty { return (list,"") }
                guard let cloud = try? Outbox.cloud() else { return (list,"iCloud 暂不可用，资料已留在手机") }
                var errors = 0
                for item in waiting {
                    do { _ = try box.deliver(item.id,to:cloud) } catch { errors += 1 }
                }
                return (try box.list(),errors == 0 ? "" : "\(errors) 份待重试，已保留原件")
            } catch { return (nil,"暂时无法读取发送队列") }
        }.value
        if let list = result.0 {
            if items != list { items = list }
            if !loaded { loaded = true }
        }
        if problem != result.1 { problem = result.1 }
    }
}

extension AreaWidgetStatus {
    init(progress: AreaProgress?) {
        guard let progress else { self.init(.off); return }
        let receipt = progress.confirmedSample == nil ? nil : progress.receivedAt
        if !progress.issue.isEmpty { self.init(.issue, receivedAt: receipt) }
        else if progress.pending > 0 || progress.sampledAt != progress.confirmedSample {
            self.init(.pending, receivedAt: receipt)
        } else if let receipt { self.init(.confirmed, receivedAt: receipt) }
        else { self.init(.waiting) }
    }
}

/// Preserve the upstream health observer and protected-data retry on every launch.
@MainActor final class StewardDelegate: NSObject, UIApplicationDelegate {
    private let health = AppDelegate()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AreaTracker.shared.onProgress = { progress in
            if AreaWidgetStatus(progress: progress).save() {
                WidgetCenter.shared.reloadTimelines(ofKind: SyncSnapshotStore.widgetKind)
            }
        }
        AreaTracker.shared.launch()
        return health.application(application, didFinishLaunchingWithOptions: options)
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        health.applicationProtectedDataDidBecomeAvailable(application)
        AreaTracker.shared.unlocked()
    }
}
