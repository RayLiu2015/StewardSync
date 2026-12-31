import SwiftUI
import UniformTypeIdentifiers

extension Shelf {
    var icon: String {
        switch self {
        case .general: "tray"
        case .health: "heart"
        case .finance: "creditcard"
        case .reading: "book"
        }
    }
    var color: Color {
        switch self {
        case .general, .reading: Pine.accent
        case .health: Pine.coral
        case .finance: Pine.ochre
        }
    }
}

extension Card {
    var symbol: String {
        guard let format = UTType(type) else { return "doc" }
        if format.conforms(to: .image) { return "photo" }
        if format.conforms(to: .url) { return "link" }
        if format.conforms(to: .pdf) { return "doc.richtext" }
        if format.conforms(to: .audio) { return "waveform" }
        if format.conforms(to: .movie) { return "film" }
        if format.conforms(to: .text) { return "text.alignleft" }
        return "doc"
    }
}
