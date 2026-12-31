import Foundation
import WidgetKit

struct SyncSnapshot: Codable, Equatable {
    enum Phase: String, Codable { case setup, syncing, checked, attention }
    enum Failure: String, Codable {
        case locked, cloud, health, authorization, other
        var message: String {
            switch self {
            case .locked: "解锁后重试同步"
            case .cloud: "请检查 iCloud 连接"
            case .health: "健康数据读取未完成"
            case .authorization: "请打开 App 检查健康授权"
            case .other: "请打开 App 重试"
            }
        }
    }
    var phase: Phase = .setup
    var lastAttemptAt: Date?
    var lastCheckedAt: Date?
    var lastExportAt: Date?
    var failure: Failure?
    var backgroundRegistrationFailed = false

    func title(at now: Date) -> String {
        if phase == .syncing {
            if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < 600 { return "正在同步" }
            return "同步可能已中断"
        }
        if phase == .attention { return failure?.message ?? "需要重试同步" }
        guard let lastCheckedAt else { return "打开 App 开始同步" }
        if now.timeIntervalSince(lastCheckedAt) >= 86400 { return "该检查同步了" }
        return "已检查手机数据"
    }

    mutating func begin(at date: Date) {
        phase = .syncing
        lastAttemptAt = date
        failure = nil
    }

    mutating func complete(at date: Date, exported: Bool) {
        phase = .checked
        lastCheckedAt = date
        if exported { lastExportAt = date }
        failure = nil
    }

    mutating func fail(_ failure: Failure) {
        phase = .attention
        self.failure = failure
    }
}

/// Shared metadata only: no samples, metric values, identifiers, filenames or error payloads.
final class SyncSnapshotStore {
    static let groupID = SharedIntake.groupID
    static let widgetKind = "VitaSyncWidget"
    static let syncURL = URL(string: "stewardsync-health://sync")!
    static let shared = SyncSnapshotStore()
    private let defaults: UserDefaults?
    private let lock = NSLock()
    private let key = "sync.snapshot.v1"

    init(defaults: UserDefaults? = UserDefaults(suiteName: groupID)) { self.defaults = defaults }

    func read() -> SyncSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    private func load() -> SyncSnapshot {
        guard let data = defaults?.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(SyncSnapshot.self, from: data) else { return SyncSnapshot() }
        return snapshot
    }

    func update(_ change: (inout SyncSnapshot) -> Void) {
        lock.lock()
        var snapshot = load()
        change(&snapshot)
        if let data = try? JSONEncoder().encode(snapshot) { defaults?.set(data, forKey: key) }
        lock.unlock()
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    static func accepts(_ url: URL) -> Bool {
        url.scheme == "stewardsync-health" && url.host == "sync" && url.path.isEmpty
            && url.query == nil && url.fragment == nil && url.user == nil && url.port == nil
    }
}
