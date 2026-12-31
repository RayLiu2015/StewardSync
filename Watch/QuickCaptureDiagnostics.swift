import Foundation

/// Display-only, local cache. No wall clock, session ID, audio or executable request.
struct QuickCaptureDiagnostic: Codable {
    enum Stage: String, Codable {
        case waiting = "等候前台"
        case started = "收到首帧"
        case stop = "请求停止"
        case cancelled = "手动取消"
        case left = "已离开录音页"
        case dimmed = "屏幕已变暗"
        case expired = "等待超时"
        case disabled = "快捷开录未开启"
        case denied = "麦克风未授权"
        case busy = "录音状态不允许切换"
        case repeated = "忽略重复指令"
        case changed = "启动条件已变化"
        case failed = "麦克风或存储不可用"
        case noFrames = "未收到首帧"
    }

    let stage: Stage
    let elapsedMS: Int

    private static let url = URL.cachesDirectory.appendingPathComponent("wrist-quick-stages.json")
    private static let writer = DispatchQueue(label: "wrist.quick.diagnostics", qos: .utility)
    static let limit = 12

    static func load() -> [Self] {
        guard let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return Array(rows.prefix(limit))
    }

    static func save(_ rows: [Self]) {
        writer.async {
            try? JSONEncoder().encode(rows).write(to: url, options: .atomic)
        }
    }
}
