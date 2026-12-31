import Foundation
import HealthKit

@MainActor
final class AppModel: ObservableObject {
    @Published var selectedMetrics: Set<HealthMetric>
    @Published var historyWindow: HistoryWindow
    @Published var isSyncStorageReady = false
    @Published var isRequestingPermission = false
    @Published private(set) var hasRequestedPermission: Bool
    @Published private(set) var authorizationRequestStatus: HKAuthorizationRequestStatus = .unknown
    @Published var isSyncing = false
    @Published var statusTitle = "正在准备同步"
    @Published var statusDetail = "栖集会自动连接应用自己的私有 iCloud 同步空间。"
    @Published var lastSyncAt: Date?

    private let settings = BridgeSettings.shared
    private let folders = ExportFolderStore.shared
    private let health = HealthKitClient.shared
    private var authorizationStatusRevision = 0

    // This records completion of the authorization flow, never whether read access was granted.
    var needsPermissionRequest: Bool {
        !hasRequestedPermission || authorizationRequestStatus == .shouldRequest
    }

    init() {
        selectedMetrics = settings.selectedMetrics
        historyWindow = settings.historyWindow
        lastSyncAt = settings.lastSuccessfulSyncAt
        hasRequestedPermission = settings.permissionRequested
        refreshStatus()
        Task {
            await refreshAuthorizationRequestStatus()
            await prepareSyncStorageAtLaunch()
        }
    }

    func toggle(_ metric: HealthMetric, enabled: Bool) {
        if enabled { selectedMetrics.insert(metric) } else { selectedMetrics.remove(metric) }
        settings.selectedMetrics = selectedMetrics
        Task { await refreshAuthorizationRequestStatus() }
        BackgroundHealthMonitor.shared.restart()
        refreshStatus()
    }

    func changeHistoryWindow(_ value: HistoryWindow) {
        guard value != historyWindow else { return }
        historyWindow = value
        settings.historyWindow = value
        settings.resetIncrementalState()
        lastSyncAt = nil
        statusTitle = "历史范围已更新"
        statusDetail = "下次同步会按新范围重新核对；栖集会用稳定标识去重。"
    }

    func requestPermission() {
        guard !isRequestingPermission, !isSyncing else { return }
        guard !selectedMetrics.isEmpty else { return show(BridgeSyncError.noMetricsSelected) }
        let requestedMetrics = selectedMetrics
        authorizationStatusRevision += 1
        isRequestingPermission = true
        Task {
            do {
                try await prepareSyncStorage()
                try await health.requestAuthorization(for: requestedMetrics)
                settings.permissionRequested = true
                hasRequestedPermission = true
                await refreshAuthorizationRequestStatus()
                await health.enableBackgroundDelivery(for: selectedMetrics)
                BackgroundHealthMonitor.shared.restart()
                isSyncing = true
                apply(try await HealthSyncEngine.shared.sync(reason: .manual))
            } catch {
                show(error)
            }
            isSyncing = false
            isRequestingPermission = false
        }
    }

    func syncNow() { sync(reason: .manual) }

    func openSyncURL(_ url: URL) {
        guard SyncSnapshotStore.accepts(url) else { return }
        sync(reason: .widget)
    }

    func becameActive() {
        Task { await refreshAuthorizationRequestStatus() }
        guard settings.permissionRequested else { return }
        let snapshot = SyncSnapshotStore.shared.read()
        if let attempted = snapshot.lastAttemptAt, Date().timeIntervalSince(attempted) < 60 { return }
        sync(reason: .foreground)
    }

    private func sync(reason: SyncReason) {
        guard !isSyncing, !isRequestingPermission else { return }
        guard settings.permissionRequested else {
            statusTitle = "请先授权健康数据"
            statusDetail = "点下方授权，确认允许读取的指标后会自动同步。"
            return
        }
        isSyncing = true
        statusTitle = "正在核对增量数据"
        statusDetail = "只读取你选中的指标。"
        Task {
            do {
                await refreshAuthorizationRequestStatus()
                guard !needsPermissionRequest else {
                    refreshStatus()
                    isSyncing = false
                    return
                }
                try await prepareSyncStorage()
                apply(try await HealthSyncEngine.shared.sync(reason: reason))
                BackgroundHealthMonitor.shared.start()
            } catch {
                show(error)
            }
            isSyncing = false
        }
    }

    private func refreshStatus() {
        if !health.isAvailable {
            statusTitle = "需要 iPhone 真机"
            statusDetail = "HealthKit 在 Mac 和模拟器上不提供真实健康数据。"
        } else if !isSyncStorageReady {
            statusTitle = "正在准备私有同步空间"
            statusDetail = "无需选择文件夹，栖集会自动完成。"
        } else if !hasRequestedPermission {
            statusTitle = "等待 HealthKit 授权"
            statusDetail = "只需在系统授权页确认选中的读取指标。"
        } else if needsPermissionRequest {
            statusTitle = "请补充健康授权"
            statusDetail = "选中的指标里有尚未完成授权设置的项目。"
        } else if let lastSyncAt {
            statusTitle = "增量同步已就绪"
            statusDetail = "上次完成检查：\(lastSyncAt.formatted(date: .abbreviated, time: .shortened))"
        } else {
            statusTitle = "授权设置已完成"
            statusDetail = "可以立即同步，读取你在 Apple 健康中允许访问的记录。"
        }
    }

    private func refreshAuthorizationRequestStatus() async {
        authorizationStatusRevision += 1
        let revision = authorizationStatusRevision
        let metrics = selectedMetrics
        guard health.isAvailable, !metrics.isEmpty else {
            authorizationRequestStatus = .unknown
            return
        }
        // HealthKit reports whether another request is needed, not individual read permissions.
        let status = (try? await health.authorizationRequestStatus(for: metrics)) ?? .unknown
        guard revision == authorizationStatusRevision, metrics == selectedMetrics else { return }
        authorizationRequestStatus = status
    }

    private func prepareSyncStorageAtLaunch() async {
        do {
            try await prepareSyncStorage()
        } catch {
            show(error)
        }
    }

    private func prepareSyncStorage() async throws {
        _ = try await folders.resolveFolder()
        isSyncStorageReady = true
        refreshStatus()
    }

    private func apply(_ result: HealthSyncResult) {
        lastSyncAt = result.completedAt
        if result.exportedEvents == 0 {
            statusTitle = "已检查手机数据"
            statusDetail = "本次没有读取到需要导出的新记录；不代表手表与 Mac 都已同步完成。"
        } else {
            statusTitle = "已导出 \(result.exportedEvents) 条记录"
            statusDetail = "已写入 \(result.filesWritten) 个文件，等待 iCloud 传输及 Mac 归档。"
        }
    }

    private func show(_ error: Error) {
        HealthSyncEngine.recordFailure(error)
        statusTitle = "本次未完成"
        statusDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
