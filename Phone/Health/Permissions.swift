import SwiftUI
import EventKit
extension ConnectionsView {
    @ViewBuilder func planningPermission(_ channel: ArchiveChannel, status: EKAuthorizationStatus) -> some View {
        switch status {
        case .notDetermined, .writeOnly:
            if status == .writeOnly {
                Text("当前只能添加\(channel.title)，读取需要完全访问权限。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Button {
                Task {
                    do { try await planning.authorize(channel) }
                    catch let error as PlanningAuthorizationError { model.error = error.localizedDescription }
                    catch { model.error = "\(channel.title)授权未完成，请稍后重试，或在系统设置中检查「栖集」的权限。" }
                }
            } label: {
                HStack {
                    if planning.authorizingChannel == channel { ProgressView() }
                    Text(status == .writeOnly ? "允许完整读取\(channel.title)" : "授权读取\(channel.title)")
                }
            }
            .disabled(planning.authorizingChannel != nil)
        case .fullAccess:
            EmptyView()
        default:
            Text(PlanningAuthorizationError(channel: channel, status: status).localizedDescription)
                .font(.subheadline).foregroundStyle(.secondary)
        }
        if status != .notDetermined && status != .fullAccess && status != .restricted {
            Button("前往设置") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                openURL(url) { accepted in
                    if !accepted { model.error = "无法打开设置，请手动进入「设置」→「App」→「栖集」，检查\(channel.title)权限。" }
                }
            }
            .accessibilityIdentifier("planning-settings-\(channel.rawValue)")
        }
    }
    @ViewBuilder func syncDate(_ channel: ArchiveChannel) -> some View {
        if let date = model.state.syncDates[channel.rawValue] {
            Text("最近核对：\(date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
        }
    }
}
