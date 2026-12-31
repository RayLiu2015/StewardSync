import SwiftUI
import CoreLocation

struct AreaSettings: View {
    @ObservedObject var tracker: AreaTracker
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scene
    @State private var backgroundOff = false

    private var access: String {
        if tracker.permission == .denied { return "未允许" }
        if tracker.permission == .restricted { return "系统受限" }
        if !tracker.enabled { return tracker.progress.sampledAt == nil ? "未开启" : "已暂停" }
        if tracker.always { return "始终允许" }
        if tracker.permitted { return "仅使用期间" }
        return "等待授权"
    }

    private func stamp(_ value: Date?) -> String {
        value?.formatted(.dateTime.month().day().hour().minute().second()) ?? "暂无"
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { tracker.enabled }, set: { on in
                    if on { tracker.enable() } else { tracker.pause() }
                })) {
                    Label("定期记录位置", systemImage: "location.circle.fill").foregroundStyle(Pine.ink)
                }.tint(Pine.accent).accessibilityIdentifier("area-enabled")
                    .disabled(!StewardConfiguration.paired && !tracker.enabled)
                LabeledContent("目标间隔", value: "每 10 分钟")
                LabeledContent("保存范围", value: "约 \(AreaGrid.current.label)网格")
            } footer: {
                Text(StewardConfiguration.paired
                     ? "手机先把位置归入网格，再通过 iCloud 加密发给你的 Mac。不保存原始坐标、速度或海拔。"
                     : "本地模式下不采集位置。请先配置 iCloud 和 Mac 接收密钥。")
            }
            Section {
                LabeledContent("定位权限", value: access)
                if tracker.permitted && !tracker.always {
                    Button("允许后台记录") { tracker.askForBackground() }
                        .accessibilityIdentifier("area-background")
                }
                if tracker.enabled || tracker.permission == .denied || tracker.permission == .restricted {
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                if tracker.permitted && tracker.reduced {
                    Text("系统位置可能比网格更粗略。即使在设置中允许「精确位置」，栖集也只保存约 \(AreaGrid.current.label)的网格。")
                        .font(.footnote).foregroundStyle(Pine.ochre)
                }
                if tracker.always && tracker.enabled && (tracker.refreshUnavailable || backgroundOff) {
                    Text("后台刷新暂不可用。移动时仍可接收系统定位，打开应用也会检查。")
                        .font(.footnote).foregroundStyle(Pine.ochre)
                }
            } header: { Text("后台记录") } footer: {
                if tracker.permitted && !tracker.always {
                    Text("仅在栖集处于前台时采集。锁屏或切换应用后停止采集，返回时不补记。")
                } else {
                    Text("锁屏后继续记录需选择「始终」。后台定位会增加耗电，iOS 也可能延迟更新。没有新定位时会留空。")
                }
            }
            Section {
                LabeledContent("最近采集", value: stamp(tracker.progress.sampledAt))
                LabeledContent("Mac 收存", value: stamp(tracker.progress.receivedAt))
                if let sample = tracker.progress.confirmedSample, sample != tracker.progress.sampledAt {
                    LabeledContent("已确认采集至", value: stamp(sample))
                }
                LabeledContent("待确认", value: "\(tracker.progress.pending) 条")
                if tracker.permitted {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        if let last = tracker.progress.sampledAt, tracker.progress.pending == 0,
                           !AreaFix.due(now: context.date, previous: last), tracker.notice.isEmpty {
                            LabeledContent("下次最早采集", value: stamp(last.addingTimeInterval(AreaFix.interval)))
                        } else {
                            Button { tracker.retry() } label: {
                                HStack {
                                    Text(tracker.reading ? "正在获取位置…" : tracker.sending ? "正在核对…" : "检查采集与回执")
                                    Spacer()
                                    if tracker.reading || tracker.sending { ProgressView().controlSize(.small) }
                                }
                            }.disabled(tracker.reading || tracker.sending)
                        }
                    }
                }
                if !tracker.notice.isEmpty { Text(tracker.notice).font(.footnote).foregroundStyle(Pine.ochre) }
                if !tracker.progress.issue.isEmpty { Text(tracker.progress.issue).font(.footnote).foregroundStyle(Pine.ochre) }
            } header: { Text("归档状态") } footer: {
                Text("在 Mac 的「栖集 → 同步概览 → 大概位置」按天查看。关闭开关会停止采集和补传，已发出的内容仍可送达，历史记录会保留。")
            }
        }
        .pineList()
        .navigationTitle("大概位置")
        .navigationBarTitleDisplayMode(.inline)
        .task { await tracker.inspectPaused() }
        .onChange(of: scene, initial: true) { _, phase in
            if phase == .active { backgroundOff = UIApplication.shared.backgroundRefreshStatus != .available }
        }
    }
}
