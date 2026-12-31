#if os(macOS)
import Foundation

/// Clip-relative VAD spans. Silence is omitted. Overlap and weak speech are
/// explicit unknown spans, never filled in from the previous person's label.
struct VoiceSpan: Equatable, Sendable {
    let startMS, endMS: Int
    let label: VoiceLabel

    init(_ start: Int, _ end: Int, _ label: VoiceLabel) {
        startMS = start
        endMS = end
        self.label = label
    }
}

enum SpeakerAlignment {
    static func align(_ text: String, clip: Clip, words: [TimedTranscript.Word], spans: [VoiceSpan]) -> [SpeakerTurn] {
        guard !text.isEmpty, clip.endMS > clip.startMS else { return [] }
        let length = clip.endMS - clip.startMS
        func whole(_ label: VoiceLabel) -> [SpeakerTurn] {
            [SpeakerTurn(label,startMS:clip.startMS,endMS:clip.endMS,text:text)]
        }
        guard !spans.isEmpty else { return whole(.unknown) }
        let raw = words.map(\.text).joined()
        // Never align a re-recognition to text that someone has changed. A
        // single consistent speaker can still be applied to the undivided line.
        let uniform = spans.allSatisfy { $0.label == spans.first?.label } ? spans[0].label : .unknown
        guard !words.isEmpty, raw.trimmingCharacters(in:.whitespacesAndNewlines).utf8.elementsEqual(text.utf8)
        else { return whole(uniform) }

        func assignment(_ a: Int, _ b: Int) -> VoiceLabel {
            var votes = [VoiceLabel:Int]()
            for span in spans {
                let shared = min(span.endMS,b) - max(span.startMS,a)
                if shared > 0 { votes[span.label,default:0] += shared }
            }
            if let best = votes.max(by: { $0.value < $1.value }) {
                guard best.key != .unknown, best.value * 2 >= b - a,
                      (votes[.unknown] ?? 0) * 4 < b - a,
                      votes.filter({ $0.key != best.key }).values.reduce(0,+) * 3 < b-a else { return .unknown }
                return best.key
            }
            // Small offsets at the edge of a speech region are normal for ASR.
            let nearby = spans.filter { $0.startMS <= b+90 && $0.endMS >= a-90 }
            if let first = nearby.first, nearby.allSatisfy({ $0.label == first.label }) { return first.label }
            return .unknown
        }

        struct Piece {
            let speaker: VoiceLabel
            var start, end: Int
            var text: String
        }
        var pieces = [Piece]()
        var prefix = ""
        for word in words {
            if word.text.unicodeScalars.allSatisfy({ CharacterSet.punctuationCharacters.contains($0) ||
                                                         CharacterSet.whitespacesAndNewlines.contains($0) }) {
                if pieces.isEmpty { prefix += word.text }
                else {
                    let i = pieces.count-1
                    pieces[i].text += word.text
                    if let end = word.endMS { pieces[i].end = max(pieces[i].end,min(end,length)) }
                }
                continue
            }
            guard let start = word.startMS, let end = word.endMS, end > start,
                  start >= 0, start < length else { return whole(uniform) }
            let label = assignment(start,min(end,length))
            let a = max(start,pieces.last?.end ?? 0)
            let b = min(length,end)
            if let last = pieces.last, last.speaker == label, a-last.end <= 700 {
                let i = pieces.count-1
                pieces[i].text += word.text
                pieces[i].end = max(b,last.end)
            } else {
                guard b > a else { return whole(uniform) }
                pieces.append(Piece(speaker:label,start:a,end:b,text:prefix+word.text))
                prefix = ""
            }
        }
        guard !pieces.isEmpty else { return whole(.unknown) }
        while let c = pieces[0].text.first, c.isWhitespace { pieces[0].text.removeFirst() }
        let last = pieces.count-1
        while let c = pieces[last].text.last, c.isWhitespace { pieces[last].text.removeLast() }
        let output = pieces.map {
            SpeakerTurn($0.speaker,startMS:clip.startMS+$0.start,endMS:clip.startMS+$0.end,text:$0.text)
        }
        guard output.map(\.text).joined().utf8.elementsEqual(text.utf8) else { return whole(.unknown) }
        return output
    }
}
#endif
