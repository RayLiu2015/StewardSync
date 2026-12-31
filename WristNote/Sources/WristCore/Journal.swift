import Foundation

// Keep old event kinds decodable when reopening a pre-feed local archive.
public enum Kind:String,Codable,Sendable { case transcript, note, task, answer, question, draft, mark }
public struct Event: Codable, Identifiable, Equatable, Sendable {
    public let id:String
    public var version:Int
    public let type:Kind
    public let session:UUID
    public let startMS,endMS:Int
    public var text:String
    public let refs:[String]
    public var edited:Bool
    public var origin:String
    public var updated:Date
    public internal(set) var speakerTurns: [SpeakerTurn]?
    public init(_ type:Kind, _ text:String, _ clip:Clip, origin:String = "本机语音识别",suffix:String = "") {
        id = "\(clip.id)-\(type.rawValue)"+suffix
        version = 1; self.type = type; self.text = text
        session = clip.session; refs = [clip.id]; startMS = clip.startMS; endMS = clip.endMS
        self.origin = origin; edited = false; updated = Date()
    }
    public var time:String { "\(stamp(startMS))–\(stamp(endMS))" }
}
public func stamp(_ ms:Int) -> String { String(format:"%02d:%02d",ms/60000,ms/1000%60) }

public struct Journal: Codable, Sendable {
    public private(set) var entries = [Event]()
    public init() {}
    public var ordered:[Event] { entries.sorted { ($0.startMS,$0.id) < ($1.startMS,$1.id) } }
    public var lines:[Event] { ordered.filter { $0.type == .transcript && !$0.text.isEmpty } }
    @discardableResult public mutating func put(_ event:Event) -> Bool {
        guard let i = entries.firstIndex(where:{ $0.id == event.id }) else {
            entries.append(event); return true
        }
        let old = entries[i]
        if old.edited && !event.edited { return false }
        if old.text == event.text && old.edited == event.edited {
            if old.speakerTurns == event.speakerTurns || event.speakerTurns == nil { return false }
        }
        if event.speakerTurns != nil && event.verifiedTurns == nil { return false }
        var next = event; next.version = old.version+1; next.updated = Date()
        entries[i] = next; return true
    }
    public mutating func edit(_ event:Event,_ value:String) {
        var next = event
        if !value.utf8.elementsEqual(event.text.utf8) {
            // A free-form rewrite can invalidate a multi-speaker boundary.
            if let turns = event.verifiedTurns, turns.count == 1, !value.isEmpty {
                let old = turns[0]
                next.speakerTurns = [SpeakerTurn(old.speaker,startMS:old.startMS,endMS:old.endMS,text:value,manual:old.manual)]
            } else { next.speakerTurns = nil }
        }
        next.text = value; next.origin = "手动修改"; next.edited = true; put(next)
    }
    public mutating func ingest(_ text:String,clip:Clip,turns:[SpeakerTurn]? = nil) {
        var event = Event(.transcript,text,clip)
        if let old = entries.first(where: { $0.id == event.id }), old.speakerTurns != nil { return }
        event.speakerTurns = turns
        if event.verifiedTurns == nil { event.speakerTurns = nil }
        put(event)
    }

    public var sourceEvents:[Event] {
        entries.filter { $0.type == .transcript || $0.type == .mark }
    }

    public func sourceOnly() -> Journal {
        var copy = Journal()
        copy.entries = sourceEvents
        return copy
    }
}
