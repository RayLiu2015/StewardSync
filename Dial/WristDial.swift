import SwiftUI
import WidgetKit

struct Snapshot:TimelineEntry { let date:Date }
struct IconProvider:TimelineProvider {
    func placeholder(in context:Context) -> Snapshot { Snapshot(date:Date()) }
    func getSnapshot(in context:Context,completion:@escaping (Snapshot)->Void) { completion(placeholder(in:context)) }
    func getTimeline(in context:Context,completion:@escaping (Timeline<Snapshot>)->Void) {
        completion(Timeline(entries:[placeholder(in:context)],policy:.never))
    }
}
struct DialFace: View {
    @Environment(\.widgetRenderingMode) private var mode
    var body: some View {
        DialGlyph(fullColor: mode == .fullColor)
            .font(.title2)
            .accessibilityLabel("打开腕记录音页")
            .containerBackground(.clear, for: .widget)
    }
}
@main struct WristDial:Widget {
    var body:some WidgetConfiguration {
        StaticConfiguration(kind:"WristNote.open",provider:IconProvider()) { _ in
            DialFace()
        }
        .configurationDisplayName("腕记")
        .description("打开手表录音页，轻点开始。")
        .supportedFamilies([.accessoryCircular,.accessoryCorner])
    }
}
