import SwiftUI

struct RecordingHeader: View {
    let phase: String
    let idle: Bool
    let active: Bool
    let elapsedMS: Int
    let delivery: String
    let dimmed: Bool

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                if idle && !dimmed {
                    Image("WhaleMark").resizable().renderingMode(.original)
                        .frame(width: 26, height: 26).clipShape(Circle()).accessibilityHidden(true)
                } else if !idle {
                    Image(systemName: active ? "waveform" : "mic")
                        .accessibilityHidden(true)
                }
                Text(phase).font(.system(.body, design: .rounded, weight: .medium))
            }
            .foregroundStyle(dimmed ? WatchStyle.muted : (active ? WatchStyle.amber : WatchStyle.mint))
            Text(String(format: "%02d:%02d", elapsedMS / 60_000, elapsedMS / 1000 % 60))
                .font(.system(size: 34, weight: .medium, design: .rounded)).monospacedDigit()
                .foregroundStyle(dimmed ? WatchStyle.muted : WatchStyle.cream)
                .lineLimit(1).minimumScaleFactor(0.72)
            Text(delivery).font(.caption2).foregroundStyle(WatchStyle.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}
