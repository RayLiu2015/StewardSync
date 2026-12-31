import SwiftUI
import AVFoundation
import WatchKit
import WristCore

struct QuickCaptureScreen: View {
    let recorder: Recorder
    let ticket: QuickCapture.Ticket
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        VStack(spacing: 8) {
            if ticket.action == .stop {
                ProgressView("正在停止录音")
            } else {
                ProgressView("准备开录")
                Button("取消", role: .cancel) { recorder.cancelQuickCapture(ticket) }
            }
        }
        .onChange(of: phase, initial: true) { old, new in
            if old == .active && new != .active {
                recorder.cancelQuickCapture(ticket, reason: .left)
            } else {
                recorder.updateQuickCapture(ticket, scene: new, dimmed: dimmed)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: WKApplication.didBecomeActiveNotification)) { _ in
            recorder.updateQuickCapture(ticket, scene: phase, dimmed: dimmed)
        }
        .onChange(of: dimmed) { _, reduced in
            if reduced { recorder.cancelQuickCapture(ticket, reason: .dimmed) }
        }
        .onDisappear {
            recorder.cancelQuickCapture(ticket, reason: .left)
        }
    }
}

struct QuickSettings: View {
    @AppStorage(Recorder.quickKey) private var enabled = false
    @State private var denied = false
    @State private var asking = false

    var body: some View {
        List {
            Section {
                Text("运行「腕记快速录音」，腕记进入亮屏前台就开始录音，没有倒计时。误触也会开录。录音中再运行一次即可停止并保存。在前台收到音频和保存成功时，腕记会各尝试轻振一次。")
                Text(PrivateSync.configured ? "原声和标记自动同步到私人 iCloud。仅在获准录音时使用。" : "已配对的 Mac 会自动接收原声和标记。仅在获准录音时使用，请勿绑定自动化。")
                Button(enabled ? "关闭快捷开录" : "开启快捷开录") {
                    if enabled {
                        enabled = false
                        return
                    }
                    asking = true
                    Task {
                        let granted = await AVAudioApplication.requestRecordPermission()
                        enabled = granted
                        denied = !granted
                        asking = false
                    }
                }
                .foregroundStyle(WatchStyle.mint)
                .disabled(asking)
                if denied { Text("请在手表隐私设置中允许麦克风。").foregroundStyle(WatchStyle.amber) }
            }
            Section("从表盘触发") {
                Text("Ultra 可将操作按钮设为这条快捷指令。请保持亮屏，看到「录音中」再回表盘。")
                Text("在辅助触控里把「握紧两下」绑定到「腕记快速录音」。握两下开始，再握两下停止。")
                Text("开录后 1 秒、保存后 2 秒内忽略重复指令。暂停时请点屏幕继续或停止。")
                Text("未开辅助触控时，支持互点两下的手表可在腕记首页互点两下开始。")
            }
        }
        .navigationTitle("快捷录音")
    }
}
