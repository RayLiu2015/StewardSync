import SwiftUI
import WidgetKit

struct SyncWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    let entry: SyncEntry

    var body: some View {
        SyncWidgetContent(snapshot: entry.snapshot, area: entry.area, date: entry.date, family: family,
                          fullColor: mode == .fullColor && showsBackground)
            .containerBackground(for: .widget) { Pine.canvas }
            .widgetURL(SyncSnapshotStore.syncURL)
            .accessibilityElement(children: .combine)
    }
}

private extension AreaWidgetStatus {
    var label: String {
        switch phase {
        case .unknown: "请打开归集"
        case .off: "已关闭"
        case .waiting: "等待采集"
        case .pending: "待确认"
        case .confirmed: "已收存"
        case .issue: "待核对"
        }
    }

    var needsAttention: Bool { phase == .pending || phase == .issue }
}

// The system supplies the foreground on tinted, clear and vibrancy surfaces.
struct SyncWidgetContent: View {
    let snapshot: SyncSnapshot
    let area: AreaWidgetStatus
    let date: Date
    let family: WidgetFamily
    let fullColor: Bool

    private var accent: Color { fullColor ? Pine.accent : .primary }
    private var muted: Color { fullColor ? Pine.muted : .secondary }
    private var statusColor: Color { fullColor && area.needsAttention ? Pine.ochre : accent }

    // Include the date even when a timeline entry remains on screen overnight.
    private func stamp(_ value: Date, timeOnly: Bool = false) -> String {
        let c = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: value)
        let time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        return timeOnly ? time : "\(c.month ?? 0)/\(c.day ?? 0) \(time)"
    }

    private var heading: some View {
        HStack(spacing: 6) {
            if fullColor {
                Postmark(side: 23)
            } else {
                Image("Postmark").resizable()
                    .widgetAccentedRenderingMode(.desaturated)
                    .frame(width: 23, height: 23)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
            }
            Text("归集").font(.subheadline.bold())
            Spacer(minLength: 0)
            if family == .systemSmall, area.receivedAt != nil, area.needsAttention {
                Text(area.phase == .pending ? "位置待确认" : "位置待核对")
                    .font(.caption2.weight(.medium)).foregroundStyle(statusColor)
                    .lineLimit(1).minimumScaleFactor(0.76).privacySensitive()
            } else {
                Image(systemName: "heart.fill")
                    .foregroundStyle(fullColor ? Pine.coral : Color.primary)
                    .font(.caption).widgetAccentable().accessibilityHidden(true)
            }
        }.foregroundStyle(accent)
    }

    private func compactStatus(_ title: String, _ value: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).fixedSize(horizontal: true, vertical: false)
            Text(value).monospacedDigit().foregroundStyle(warning ? statusColor : muted)
        }
        .font(.caption2).foregroundStyle(muted)
        .lineLimit(1).minimumScaleFactor(0.76)
    }

    private var health: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.phase == .attention && snapshot.failure == .authorization
                 ? "请检查健康授权" : snapshot.title(at: date))
                .font(family == .systemSmall ? .headline : .title3.bold())
                .lineLimit(2).minimumScaleFactor(0.76)
            if let checked = snapshot.lastCheckedAt {
                if family == .systemSmall {
                    compactStatus("健康核对", stamp(checked))
                } else {
                    Text("健康核对  \(stamp(checked))")
                        .font(.caption.monospacedDigit()).foregroundStyle(muted)
                        .lineLimit(1).minimumScaleFactor(0.76)
                }
            }
            if family == .systemMedium, let exported = snapshot.lastExportAt {
                Text("手机导出  \(stamp(exported))")
                    .font(.caption.monospacedDigit()).foregroundStyle(muted)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
        }
    }

    private var compactArea: some View {
        Group {
            if let time = area.receivedAt {
                compactStatus(area.needsAttention ? "上次收存" : "位置同步", stamp(time))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("位置同步，Mac 上次收存于\(stamp(time))")
            } else {
                compactStatus("位置同步", area.label, warning: area.needsAttention)
            }
        }.privacySensitive()
    }

    private var areaColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("位置同步", systemImage: "location.fill")
                .font(.subheadline.bold()).foregroundStyle(accent).widgetAccentable()
            if let time = area.receivedAt {
                Text(stamp(time, timeOnly: true))
                    .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                Text("\(time.formatted(.dateTime.month().day())) Mac 收存")
                    .font(.caption.monospacedDigit()).foregroundStyle(muted)
                if area.needsAttention {
                    Text(area.phase == .pending ? "另有记录待确认" : "同步待核对")
                        .font(.caption.weight(.medium)).foregroundStyle(statusColor)
                }
            } else {
                Text(area.label).font(.headline).foregroundStyle(statusColor)
                if area.phase == .pending {
                    Text("等待 Mac 回执").font(.caption).foregroundStyle(muted)
                }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.78)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }

    private var action: some View {
        Label("同步健康", systemImage: "arrow.triangle.2.circlepath")
            .font(.caption.weight(.semibold)).foregroundStyle(accent)
            .lineLimit(1).minimumScaleFactor(0.8).widgetAccentable()
    }

    var body: some View {
        Group {
            if family == .systemMedium {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            heading
                            health
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                        areaColumn.frame(width: 112, alignment: .leading)
                    }
                    HStack(spacing: 8) {
                        action
                        Spacer(minLength: 0)
                        Text(snapshot.backgroundRegistrationFailed ? "后台通知未就绪，请打开归集" : "健康导出后仍需等待 Mac 接收")
                            .font(.caption2).foregroundStyle(muted).lineLimit(1).minimumScaleFactor(0.76)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    heading
                    health
                    compactArea
                    Spacer(minLength: 0)
                    action
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(fullColor ? Pine.ink : Color.primary)
    }
}
