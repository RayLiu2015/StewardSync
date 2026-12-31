import SwiftUI
import WidgetKit

// A black canvas keeps the dial edge continuous with the watch bezel.
enum WatchStyle {
    static let mint = Color(.sRGB, red: 0.53, green: 0.87, blue: 0.71)
    static let amber = Color(.sRGB, red: 1, green: 0.75, blue: 0.39)
    static let coral = Color(.sRGB, red: 1, green: 0.51, blue: 0.40)
    static let cream = Color(.sRGB, red: 0.97, green: 0.96, blue: 0.89)
    static let muted = Color(.sRGB, red: 0.72, green: 0.80, blue: 0.76)
}

struct DialGlyph: View {
    let fullColor: Bool
    var body: some View {
        if fullColor {
            Image(systemName: "waveform.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.black, WatchStyle.mint)
        } else {
            // Single-color and accented faces own the foreground color.
            Image(systemName: "waveform.circle.fill")
                .symbolRenderingMode(.monochrome)
                .widgetAccentable()
        }
    }
}
