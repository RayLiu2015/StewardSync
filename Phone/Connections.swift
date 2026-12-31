import SwiftUI
import EventKit
import UniformTypeIdentifiers

struct ConnectionsView: View {
    @EnvironmentObject var model: NativeAppModel
    @EnvironmentObject var bridge: AppModel
    @Environment(\.openURL) var openURL
    @ObservedObject var planning: PlanningImporter
    @State private var exportURL: URL?
    @State private var restore = false
    @AppStorage(AreaTracker.preference) private var areaSince: Double = 0

    var body: some View {
        NavigationStack {
            List {
                Section("数据来源") {
                    route("Apple 健康", "heart.fill", Pine.coral, "\(bridge.selectedMetrics.count) 项指标") {
                        healthSources
                    }
                    route("日历与提醒事项", "calendar", Pine.ochre, planSummary) {
                        planningSources
                    }
                    route("大概位置", "location.fill", Pine.accent, areaSince > 0 ? "已开启 · 每 10 分钟" : "已关闭 · 约 \(AreaGrid.current.label)网格") {
                        AreaSettings(tracker: .shared)
                    }
                }
                Section("同步与保存") {
                    route("健康同步", "arrow.triangle.2.circlepath", Pine.accent, bridge.statusTitle) {
                        ContentView()
                    }
                    route("档案备份", "externaldrive", Pine.accent, "导出或恢复") {
                        backup
                    }
                }
                Section {
                    route("分类与筛选", "tag", Pine.accent, model.cloudConsent && model.hasKey ? "云端已开启" : "云端已关闭") {
                        ClassificationSettings()
                    }
                } footer: {
                    Text("本机健康档案与发往 Mac 的分享资料分开保存。\(model.cloudConsent && model.hasKey ? "已授权的分类与筛选会使用 DeepSeek。" : "文字识别在本机完成。")")
                }
                if let notice = model.notice { Text(notice).foregroundStyle(Pine.muted).font(.footnote) }
            }.pineList().navigationTitle("连接")
        }
    }

    private var planSummary: String {
        if !planning.calendarAllowed && !planning.remindersAllowed { return "未连接" }
        let count = (planning.calendarAllowed ? planning.selectedCalendars.count : 0) +
                    (planning.remindersAllowed ? planning.selectedLists.count : 0)
        return "已选 \(count) 项"
    }

    private func route<Destination: View>(_ title: String, _ icon: String, _ color: Color, _ status: String,
                                          @ViewBuilder content: @escaping () -> Destination) -> some View {
        NavigationLink(destination: content) {
            HStack(spacing: 12) {
                PineGlyph(name: icon, color: color)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(Pine.ink)
                    Text(status).font(.caption).foregroundStyle(Pine.muted)
                }
            }.padding(.vertical, 5)
        }
    }

    private var healthSources: some View {
        Form {
            Section {
                Picker("首次读取范围", selection: Binding(get: { bridge.historyWindow }, set: { value in
                    bridge.changeHistoryWindow(value)
                    Task { try? await model.store.resetHealthAnchors() }
                })) { ForEach(HistoryWindow.allCases) { Text($0.title).tag($0) } }
                Button("授权并归档选中指标") { Task { await model.syncHealth(requestPermission: true) } }
                    .disabled(model.busy || bridge.selectedMetrics.isEmpty)
                Button("立即核对本机档案") { Task { await model.syncHealth() } }.disabled(model.busy)
                syncDate(.health)
            } footer: { Text("各项读取权限由「健康」App 管理。没有读到数据的项目保持未知。") }
            Section("读取指标") {
                ForEach(HealthMetric.allCases) { metric in
                    Toggle(metric.title, isOn: Binding(get: { bridge.selectedMetrics.contains(metric) },
                                                      set: { bridge.toggle(metric, enabled: $0) }))
                }
            }
        }.pineList().navigationTitle("Apple 健康").navigationBarTitleDisplayMode(.inline)
    }

    private var planningSources: some View {
        Form {
            Section {
                if !planning.calendarAllowed {
                    planningPermission(.calendar, status: planning.calendarAuthorization)
                } else {
                    ForEach(planning.calendars, id: \.calendarIdentifier) { calendar in
                        Toggle(calendar.title, isOn: Binding(get: { planning.selectedCalendars.contains(calendar.calendarIdentifier) },
                            set: { planning.select(calendar.calendarIdentifier, channel: .calendar, enabled: $0) }))
                    }
                }
                syncDate(.calendar)
            } header: { Text("日历") }
              footer: { Text("只读取所选日历过去和未来各 90 天的安排。") }
            Section {
                if !planning.remindersAllowed {
                    planningPermission(.reminder, status: planning.remindersAuthorization)
                } else {
                    ForEach(planning.reminderLists, id: \.calendarIdentifier) { list in
                        Toggle(list.title, isOn: Binding(get: { planning.selectedLists.contains(list.calendarIdentifier) },
                            set: { planning.select(list.calendarIdentifier, channel: .reminder, enabled: $0) }))
                    }
                }
                syncDate(.reminder)
            } header: { Text("提醒事项") }
              footer: { Text("读取需要系统的完全访问权限。取消勾选即可停止读取对应来源。") }
            Section {
                Button("同步日历与提醒事项") { Task { await model.syncPlanning() } }.disabled(model.busy)
                if model.archive.index.pendingPlans > 0 { Text("\(model.archive.index.pendingPlans) 条事项待筛选").font(.callout) }
                if model.cloudConsent && model.hasKey {
                    Button("重新筛选已有事项") { Task { await model.syncPlanning(force: true) } }.disabled(model.busy)
                } else {
                    NavigationLink("分类与筛选") { ClassificationSettings() }
                }
            } footer: {
                Text("仅在已授权的云端筛选完成后显示与作息、饮食和健康管理相关的安排。其余事项保持隐藏，系统原件不变。")
            }
        }.pineList().navigationTitle("日历与提醒事项").navigationBarTitleDisplayMode(.inline)
    }

    private var backup: some View {
        Form {
            Section {
                Button("导出完整本机档案") {
                    Task { await model.run("正在准备私人备份") { exportURL = try await model.store.exportArchive() } }
                }.disabled(model.busy)
                if let exportURL { ShareLink("选择备份保存位置", item: exportURL) }
            } footer: {
                Text("备份包含原件和健康资料，文件本身未加密，请保存到本人控制的位置。密钥和系统授权不在备份内。")
            }
            Section {
                Button("导入 Vita 档案备份") { restore = true }.disabled(model.busy)
            } footer: { Text("导入会验证原件并合并档案，已有本机记录优先保留。") }
            if let notice = model.notice { Text(notice).font(.footnote).foregroundStyle(Pine.muted) }
        }.pineList().navigationTitle("档案备份").navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $restore, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                Task {
                    await model.run("正在验证和恢复备份") {
                        let data = try await PhoneFiles.read(url, limit: 384 * 1_024 * 1_024)
                        let count = try await model.store.restoreBackup(data)
                        model.notice = "已合并 \(count) 份资料，现有档案已保留"
                    }
                    await model.syncPlanning(silent: true)
                }
            }
    }
}

private struct ClassificationSettings: View {
    @EnvironmentObject var model: NativeAppModel
    @State private var consentAlert = false
    @State private var showingDeleteKey = false
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                Toggle("允许云端分类与筛选", isOn: Binding(get: { model.cloudConsent }, set: { enabled in
                    if enabled { consentAlert = true }
                    else { model.cloudConsent = false; model.configure(key: nil) }
                }))
                Toggle("自动分类新图片与文件", isOn: Binding(get: { model.autoClassify }, set: {
                    model.autoClassify = $0; model.configure(key: nil)
                })).disabled(!model.cloudConsent || !model.hasKey)
            } header: { Text("可选功能") } footer: {
                Text("开启云端功能后，日历和待办的标题、内容会自动发送给 DeepSeek 筛选。图文分类会发送提取文字和处理后的图片，可能包含未遮盖的个人信息。关闭后仍可在本机识别文字、手动整理。")
            }
            Section {
                LabeledContent("连接状态", value: model.hasKey ? "个人配置已就绪" : "尚未启用")
                LabeledContent("模型", value: DeepSeekClient.model).font(.caption)
                SecureField(model.hasKey ? "输入新密钥以替换" : "DeepSeek API Key", text: $key)
                    .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("保存密钥") { model.configure(key: key); key = "" }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if model.hasKey { Button("停用个人配置", role: .destructive) { showingDeleteKey = true } }
            } header: { Text("DeepSeek") } footer: { Text("个人密钥不随档案导出。") }
        }
        .pineList().navigationTitle("分类与筛选").navigationBarTitleDisplayMode(.inline)
        .alert("允许 DeepSeek 处理所选资料？", isPresented: $consentAlert) {
            Button("暂不开启", role: .cancel) {}
            Button("同意并开启") {
                model.cloudConsent = true
                model.configure(key: nil)
                Task { await model.syncPlanning(silent: true) }
            }
        } message: {
            Text("分类会发送文字和处理后的图片，可能包含私人医疗资料。日历与待办会自动发送标题和内容用于筛选。请求发往 api.deepseek.com，请先了解其数据处理条款。关闭后停止新请求，已发送的内容无法撤回。")
        }
        .confirmationDialog("停用连接并删除本机密钥？", isPresented: $showingDeleteKey) {
            Button("停用连接", role: .destructive) { model.forgetKey() }
        }
    }
}
