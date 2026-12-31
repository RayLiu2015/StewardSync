import Foundation

/// Labels describe a voice match only. They must never authorize an action.
public enum VoiceLabel: String, Codable, Sendable, CaseIterable {
    case me, other, unknown

    public var title: String {
        switch self {
        case .me: return "我"
        case .other: return "其他人"
        case .unknown: return "未确定"
        }
    }
}

public struct SpeakerTurn: Codable, Equatable, Sendable {
    public var speaker: VoiceLabel
    public let startMS: Int
    public let endMS: Int
    public let text: String
    public var manual: Bool
    public init(_ speaker: VoiceLabel, startMS: Int, endMS: Int, text: String, manual: Bool = false) {
        self.speaker = speaker
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
        self.manual = manual
    }
    public var time: String {
        if stamp(startMS) == stamp(endMS) {
            return "\(stamp(startMS)).\(String(format:"%03d",startMS%1000))–\(stamp(endMS)).\(String(format:"%03d",endMS%1000))"
        }
        return "\(stamp(startMS))–\(stamp(endMS))"
    }
}

extension Event {
    // Keep legacy text authoritative, including all whitespace and punctuation.
    // Reject corrupt or stale label ranges before rendering a cloud snapshot.
    public var verifiedTurns: [SpeakerTurn]? {
        guard type == .transcript, !text.isEmpty, let turns = speakerTurns, !turns.isEmpty else { return nil }
        var last = startMS
        for turn in turns {
            guard !turn.text.isEmpty, turn.startMS >= last, turn.endMS > turn.startMS,
                  turn.endMS <= endMS else { return nil }
            last = turn.endMS
        }
        guard turns.map(\.text).joined().utf8.elementsEqual(text.utf8) else { return nil }
        return turns
    }
}

extension Journal {
    /// Annotating an edited transcript never edits the text itself. Stable IDs
    /// let incremental readers see a new revision without a duplicate sentence.
    @discardableResult
    public mutating func annotate(_ event: Event, turns: [SpeakerTurn]) -> Bool {
        guard let current = entries.first(where: { $0.id == event.id }), current == event,
              current.speakerTurns?.contains(where: \.manual) != true else { return false }
        var next = event
        next.speakerTurns = turns
        guard next.verifiedTurns != nil else { return false }
        return put(next)
    }

    @discardableResult
    public mutating func correctSpeaker(_ event: Event, at index: Int, to label: VoiceLabel) -> Bool {
        guard let current = entries.first(where: { $0.id == event.id }), current == event,
              event.type == .transcript, !event.text.isEmpty else { return false }
        var turns = event.verifiedTurns ?? [SpeakerTurn(.unknown,startMS:event.startMS,endMS:event.endMS,text:event.text)]
        guard turns.indices.contains(index) else { return false }
        turns[index].speaker = label
        turns[index].manual = true
        var next = event
        next.speakerTurns = turns
        guard next.verifiedTurns != nil else { return false }
        return put(next)
    }
}
