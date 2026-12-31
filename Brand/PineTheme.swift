import SwiftUI

// System-resolved colors follow the window, sharing host or widget independently.
enum Pine {
    static let accent = Color("PineAccent")
    static let canvas = adaptive(0xF6F5EE, 0x111A17)
    static let paper = adaptive(0xFFFEFA, 0x1C2824)
    static let ink = adaptive(0x162F28, 0xF4F2E8)
    static let muted = adaptive(0x596A62, 0xB8C8C0)
    static let edge = adaptive(0xE3E6DC, 0x32423B)
    static let coral = adaptive(0xB54B34, 0xFFAA8F)
    static let ochre = adaptive(0x925C18, 0xF6BF6C)
    static let cream = rgb(0xFFF5DE)
    static let action = adaptive(0x105440, 0x85DCB6)
    static let onAction = adaptive(0xFFF5DE, 0x09291E)
    static let shade = adaptive(0x105440, 0x0A211B)
    static let healthGradient = [adaptive(0x0B4637, 0x122F28), adaptive(0x246750, 0x205343)]
    static let gold = rgb(0xFFC173)

    static func rgb(_ hex: Int) -> Color {
        Color(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
              blue: Double(hex & 255) / 255, opacity: 1)
    }

    private static func adaptive(_ day: Int, _ night: Int) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(rgb(dark ? night : day))
        })
        #else
        Color(uiColor: UIColor { traits in
            UIColor(rgb(traits.userInterfaceStyle == .dark ? night : day))
        })
        #endif
    }
}

struct Postmark: View {
    let side: CGFloat
    var body: some View {
        let outline = RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
        Image("Postmark").renderingMode(.original).resizable().scaledToFit()
            .frame(width: side, height: side)
            .clipShape(outline)
            .overlay { outline.strokeBorder(Pine.ink.opacity(0.13), lineWidth: 0.7) }
            .accessibilityHidden(true)
    }
}

struct PineGlyph: View {
    let name: String
    var color: Color = Pine.accent
    var size: CGFloat = 38
    var body: some View {
        Image(systemName: name).font(.system(size: size * 0.47, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.105), in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension View {
    func pinePaper(_ radius: CGFloat = 18) -> some View {
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Pine.paper, in: outline)
            .overlay { outline.strokeBorder(Pine.edge.opacity(0.85), lineWidth: 0.7).allowsHitTesting(false) }
    }

    func pineList() -> some View {
        scrollContentBackground(.hidden).background(Pine.canvas)
    }
}

// A small, scalable letter in flight. Anchoring art to the trailing edge leaves
// the leading edge free for translated text and large accessibility fonts.
struct PineLandscape: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let night = scheme == .dark
        let sky = night ? [0x102D26, 0x10251F, 0x1B3F35] : [0x0A4336, 0x175947, 0x236553]
        let forest = night ? 0x081814 : 0x0C4035
        LinearGradient(colors: sky.map(Pine.rgb),
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { ctx, size in
                    let w = size.width, h = size.height
                    let scale = min(h / 176, w / 340)
                    guard scale > 0 else { return }
                    let baseline = (h - 176 * scale) / 2
                    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                        CGPoint(x: w + (x - 340) * scale, y: baseline + y * scale)
                    }
                    func ridge(_ color: Int, _ coords: [(CGFloat, CGFloat)]) {
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: h + 1))
                        for (x, y) in coords {
                            path.addLine(to: CGPoint(x: point(x, y).x, y: h - (176 - y) * scale))
                        }
                        path.addLine(to: CGPoint(x: w, y: h + 1))
                        path.closeSubpath()
                        ctx.fill(path, with: .color(Pine.rgb(color)))
                    }
                    func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
                        let c = point(x, y)
                        let d = r * scale
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2)), with: .color(color))
                    }
                    for (x, y, r) in [(181.0,29.0,1.0), (230,17,0.8), (322,72,0.9), (199,56,1.2),
                                      (169,77,0.65), (215,75,0.7), (289,101,0.7), (313,20,0.8)] {
                        disc(x, y, r, Pine.cream.opacity(0.62))
                    }
                    if night {
                        for (x, y) in [(155.0, 47.0), (208, 31), (306, 53), (262, 98), (325, 87)] {
                            disc(x, y, 1.2, Pine.gold.opacity(0.86))
                        }
                        // A crescent above the ridge replaces the daylight sun.
                        var moon = Path()
                        moon.move(to: point(300, 74))
                        moon.addCurve(to: point(316, 98), control1: point(272, 79), control2: point(289, 117))
                        moon.addCurve(to: point(300, 74), control1: point(301, 101), control2: point(293, 86))
                        moon.closeSubpath()
                        ctx.fill(moon, with: .color(Pine.cream))
                    } else {
                        disc(292, 111, 27, Pine.rgb(0xF4A557))
                    }
                    ridge(night ? 0x396650 : 0x48816B, [(66,177),(142,146),(168,149),(209,120),(229,129),(247,119),
                                     (278,133),(322,94),(340,99)])
                    ridge(night ? 0x295140 : 0x296B55, [(52,178),(124,150),(183,161),(209,141),(241,145),(307,105),(340,129)])
                    ridge(night ? 0x16372C : 0x155343, [(0,177),(56,168),(138,173),(187,157),(234,151),(286,126),(324,139),(340,133)])
                    ridge(forest, [(138,177),(214,158),(271,162),(307,142),(340,133)])
                    for (x, y, height) in [(330.0,143.0,40.0),(318,151,28),(307,149,20),(277,166,26),
                                           (264,165,19),(210,165,17),(199,166,12),(341,150,53),(240,166,12)] {
                        let bottom = CGPoint(x: point(x,y).x, y: h - (176 - y) * scale)
                        var tree = Path()
                        for layer in 0...2 {
                            let top = bottom.y - height * scale * (1 - CGFloat(layer) * 0.22)
                            let breadth = (0.12 + CGFloat(layer) * 0.045) * height * scale
                            tree.move(to: CGPoint(x: bottom.x, y: top))
                            tree.addLine(to: CGPoint(x: bottom.x - breadth, y: top + height * scale * 0.57))
                            tree.addLine(to: CGPoint(x: bottom.x + breadth, y: top + height * scale * 0.57))
                            tree.closeSubpath()
                        }
                        ctx.fill(tree, with: .color(Pine.rgb(forest)))
                    }
                    do {
                        var trace = Path()
                        trace.move(to: point(132, 141))
                        trace.addCurve(to: point(213, 102), control1: point(160, 153), control2: point(236, 125))
                        trace.addCurve(to: point(249, 76), control1: point(183, 76), control2: point(173, 154))
                        ctx.stroke(trace, with: .color(Pine.cream.opacity(0.73)),
                                   style: StrokeStyle(lineWidth: 1.25 * scale, lineCap: .round, dash: [3 * scale, 4 * scale]))
                    }
                    func fold(_ vertices: [(CGFloat,CGFloat)], _ top: Int, _ bottom: Int) {
                        var p = Path()
                        for (i, vertex) in vertices.enumerated() {
                            let v = point(vertex.0, vertex.1)
                            if i == 0 { p.move(to: v) } else { p.addLine(to: v) }
                        }
                        p.closeSubpath()
                        ctx.fill(p, with: .linearGradient(Gradient(colors: [Pine.rgb(top), Pine.rgb(bottom)]),
                                                           startPoint: point(266, 39), endPoint: point(276, 91)))
                    }
                    fold([(221,53),(304,27),(244,64)], night ? 0xFFFBDE : 0xFFF8E3, 0xFFE0A5)
                    fold([(244,64),(304,27),(244,84)], 0xFF6949, 0xD93725)
                    fold([(244,84),(257,64),(276,67)], 0xBE2B1C, 0xED5031)
                    fold([(253,65),(304,27),(277,80)], 0xFFF2CE, night ? 0xF5C877 : 0xFFB875)
                    var heart = Path()
                    heart.move(to: point(244.5, 55))
                    heart.addCurve(to: point(239.2, 51.4), control1: point(242.5, 54.2), control2: point(239.5, 53.3))
                    heart.addCurve(to: point(242.7, 49.9), control1: point(238.6, 49.3), control2: point(241.1, 48.5))
                    heart.addCurve(to: point(246.1, 48.6), control1: point(242.9, 47.7), control2: point(245.2, 47.0))
                    heart.addCurve(to: point(244.5, 55), control1: point(247.1, 50.2), control2: point(245.5, 53.0))
                    ctx.fill(heart, with: .color(Pine.rgb(0xDC422C)))
                }
            }
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}
