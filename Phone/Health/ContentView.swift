import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingPermissionHelp = false

    var body: some View {
        Group {
            ScrollView {
                VStack(spacing: 18) {
                    statusCard
                    setupCard
                    metricsCard
                    privacyCard
                }
                .padding()
            }
            .background(Pine.canvas)
            .navigationTitle("健康同步").navigationBarTitleDisplayMode(.inline)
            .alert("管理健康权限", isPresented: $showingPermissionHelp) {
                Button("知道了", role: .cancel) { }
            } message: {
                Text("打开「健康」App → 右上角头像 → 隐私 → App → 归集，可查看和调整各项读取权限。\n\n已完成授权设置表示你已处理过系统授权页；iOS 不会向应用透露各项读取权限的开关状态。归集不会向 Apple 健康写入数据。")
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Apple 健康", systemImage: "heart.text.square.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tint)
            Text(model.statusTitle).font(.title2.bold())
            Text(model.statusDetail).font(.subheadline).foregroundStyle(.secondary)
            Button(action: model.syncNow) {
                HStack {
                    if model.isSyncing { ProgressView().tint(Pine.onAction) }
                    Text(model.isSyncing ? "同步中…" : "立即同步")
                    Spacer()
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .padding(.horizontal, 16).padding(.vertical, 13)
                .foregroundStyle(Pine.onAction).background(Pine.action, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(model.isSyncing || !model.isSyncStorageReady || model.selectedMetrics.isEmpty)
        }
        .vitaCard()
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("健康数据连接").font(.headline)
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: model.needsPermissionRequest ? "heart.text.square" : "checkmark")
                    .font(.caption.bold()).foregroundStyle(.tint)
                    .frame(width: 26, height: 26).background(Color.accentColor.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.needsPermissionRequest
                         ? (model.hasRequestedPermission ? "新增指标需要授权" : "授权读取选中的指标")
                         : "已完成授权设置").font(.subheadline.bold())
                    Text(model.needsPermissionRequest ? "归集不会向 Apple 健康写入任何数据" : "读取范围以「健康」App 中的权限开关为准")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.isRequestingPermission ? "授权中…" : (model.needsPermissionRequest ? "授权" : "管理")) {
                    if model.needsPermissionRequest { model.requestPermission() }
                    else { showingPermissionHelp = true }
                }
                    .buttonStyle(.borderedProminent).tint(Pine.action).foregroundStyle(Pine.onAction)
                    .disabled(model.isRequestingPermission || (model.needsPermissionRequest && (model.isSyncing || model.selectedMetrics.isEmpty)))
            }
            Label(StewardConfiguration.documentID == nil ? "本地版未配置 iCloud 导出。" : "使用已配置的私有 iCloud 同步空间。", systemImage: "icloud.and.arrow.up")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .vitaCard()
    }

    private var metricsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("同步范围").font(.headline)
            Picker("首次历史范围", selection: Binding(get: { model.historyWindow }, set: model.changeHistoryWindow)) {
                ForEach(HistoryWindow.allCases) { window in Text(window.title).tag(window) }
            }
            .pickerStyle(.segmented)
            ForEach(HealthMetric.allCases) { metric in
                Toggle(isOn: Binding(
                    get: { model.selectedMetrics.contains(metric) },
                    set: { model.toggle(metric, enabled: $0) }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(metric.title).font(.subheadline.weight(.semibold))
                        Text(metric.explanation).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if metric != HealthMetric.allCases.last { Divider() }
            }
        }
        .vitaCard()
    }

    private var privacyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("隐私边界").font(.headline)
            Label("归集不把健康指标发布到网页。", systemImage: "lock.shield")
            Label("启用同步后，健康记录会经你配置的 iCloud 容器传到 Mac。", systemImage: "icloud")
            Label("应用只请求读取权限，不会修改 Apple 健康。", systemImage: "hand.raised")
            Label("后台触发由 iOS 调度，不保证精确到某个时刻。", systemImage: "clock.badge.questionmark")
        }
        .font(.caption).foregroundStyle(.secondary)
        .vitaCard()
    }
}

private extension View {
    func vitaCard() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Pine.paper, in: RoundedRectangle(cornerRadius: 20))
    }
}
