#if os(macOS)
import Foundation

/// The manifest is the commit point. Readers consume only its first eventCount lines.
public struct FeedManifest: Codable, Sendable {
    public let schemaVersion: Int
    public let sessionID: UUID
    public let synthetic: Bool
    public let startedAt: Date
    public var updatedAt: Date
    public let stopped: Bool
    public let complete: Bool
    public let lastSequence: Int?
    public let received: [Int]
    public let missing: [Int]
    public let pendingTranscription: [Int]
    public let gaps: [Gap]
    public let marksMS: [Int]
    public let eventCount: Int
    public var includesAudio: Bool
    public var audioExpiredAt: Date?
}

public struct Feed: Sendable {
    public let base: URL
    public let synthetic: Bool
    // The Mac app may launch from Finder. Resolve the workspace independently of its working directory.
    static func workspaceBase(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/StewardSyncOpen/Workspace",isDirectory:true)
            .appendingPathComponent("AgentFeed",isDirectory:true)
    }
    public init(base: URL? = nil, synthetic: Bool = false) {
        self.synthetic = synthetic
        self.base = base ?? (synthetic ? Archive.base.appendingPathComponent("DemoFeed")
            : Self.workspaceBase(home:FileManager.default.homeDirectoryForCurrentUser))
    }
    public func folder(_ session: UUID) -> URL {
        base.appendingPathComponent("sessions").appendingPathComponent(session.uuidString)
    }
    public func remove(_ id: UUID) throws {
        if FileManager.default.fileExists(atPath:folder(id).path) { try FileManager.default.removeItem(at:folder(id)) }
    }
    public func manifest(_ id: UUID) -> FeedManifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(FeedManifest.self, from:Data(contentsOf:folder(id).appendingPathComponent("manifest.json")))
    }

    static func header(_ session: Session, missing: [Int]) -> String {
         (missing.isEmpty ? "" : "待补序号 \(missing)\n\n") +
            session.gaps.map { "中断 \(stamp($0.fromMS))–\(stamp($0.toMS))\n\n" }.joined()
    }
    static func render(_ session: Session, entries: [Event], missing: [Int]) -> String {
        let header = Self.header(session,missing:missing)
        let transcript = entries.filter { $0.type == .transcript && !$0.text.isEmpty }
            .sorted { $0.startMS < $1.startMS }.flatMap { e -> [String] in
                guard let turns = e.verifiedTurns else { return ["- [\(e.time)] \(e.text)"] }
                return turns.map { "- [\($0.time)] **\($0.speaker.title)**　\($0.text)" }
            }.joined(separator:"\n\n")
        return "# 带时间的原文\n\n"+header+transcript+"\n"
    }
    @discardableResult public func write(_ session: Session, journal: Journal, archive: Archive,
                                        audio: Bool, clips supplied: [Clip]? = nil) throws -> FeedManifest {
        AudioRetention.lock.lock(); defer { AudioRetention.lock.unlock() }
        guard !archive.deleted(session.id) else { throw Failure.deleted }
        let isDemo = FileManager.default.fileExists(atPath:archive.folder(session.id).appendingPathComponent("synthetic").path)
        guard isDemo == synthetic else { throw Failure.invalid }
        let existing = manifest(session.id)
        let expiredAt = existing?.audioExpiredAt ?? archive.retirement(session.id)?.retiredAt
        let audio = audio && !archive.retiring(session.id) && expiredAt == nil
        if archive.retiring(session.id) || expiredAt != nil {
            // A retry after expiration is read-only, even if audio output is enabled again.
            if let existing, existing.audioExpiredAt != nil { return existing }
            guard let timeline = archive.retirement(session.id)?.timeline,
                  timeline.session == session, timeline.recognizes(journal) else { throw Failure.unavailable }
        }
        let dir = folder(session.id)
        try privateDirectory(dir)
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let clips = supplied ?? archive.clips(session.id)
        guard clips.allSatisfy({ $0.session == session.id && $0.source == session.source }) else { throw Failure.invalid }
        let ids = Set(clips.map(\.id))
        let entries = journal.sourceEvents.filter {
            $0.session == session.id && $0.refs.count == 1 && ids.contains($0.refs[0])
        }
        let recognized = Set(entries.filter{ $0.type == .transcript }.flatMap(\.refs))
        let file = dir.appendingPathComponent("events.jsonl")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var log = fm.fileExists(atPath:file.path) ? try Data(contentsOf:file) : Data()
        var versions = [String:Int]()
        var count = 0
        guard log.isEmpty || log.last == 10 else { throw Failure.invalid }
        for row in log.split(separator:10) {
            let e = try decoder.decode(Event.self,from:Data(row))
            guard e.session == session.id, e.type == .transcript || e.type == .mark else { throw Failure.invalid }
            versions[e.id] = e.version
            count += 1
        }
        for e in entries where e.version > (versions[e.id] ?? 0) {
            log.append(try encoder.encode(e)); log.append(10)
            count += 1
        }
        let missing = session.missing(clips)
        let header = Self.header(session,missing:missing)
        let text = Self.render(session,entries:entries,missing:missing)
        let marks = session.marks.map { "- \(stamp($0)) 手动标记" }.joined(separator:"\n")
        let indexURL = dir.appendingPathComponent("audio.json")
        if audio {
            try privateDirectory(dir.appendingPathComponent("audio"))
            var index = [[String:String]]()
            for c in clips {
                let rel = "audio/\(c.sequence)-\(c.filename)"
                let dest = dir.appendingPathComponent(rel)
                if !fm.fileExists(atPath:dest.path) {
                    let data = try Data(contentsOf:archive.audio(c))
                    guard digest(data) == c.sha256 else { throw Failure.invalid }
                    try data.write(to:dest,options:.atomic)
                }
                index.append(["id":c.id,"path":rel,"encoding":c.encoding,"sha256":c.sha256,
                              "startMS":String(c.startMS),"endMS":String(c.endMS)])
            }
            try encoder.encode(index).write(to:indexURL,options:.atomic)
        } else if fm.fileExists(atPath:indexURL.path) {
            // Stop advertising raw audio. Do not erase previously authorized copies silently.
            try fm.removeItem(at:indexURL)
        }
        let snapshot = FeedManifest(schemaVersion:1,sessionID:session.id,synthetic:synthetic,
            startedAt:session.started,updatedAt:Date(),stopped:session.stopped,complete:session.complete(clips),
            lastSequence:session.lastSequence,received:clips.map(\.sequence),missing:missing,
            pendingTranscription:clips.filter { !recognized.contains($0.id) }.map(\.sequence),
            gaps:session.gaps,marksMS:session.marks,eventCount:count,includesAudio:audio,audioExpiredAt:expiredAt)
        try log.write(to:file,options:.atomic)
        try text.write(to:dir.appendingPathComponent("transcript.md"),atomically:true,encoding:.utf8)
        try ("# 手动标记与缺口\n\n"+header+marks+"\n").write(to:dir.appendingPathComponent("notes.md"),atomically:true,encoding:.utf8)
        try encoder.encode(snapshot).write(to:dir.appendingPathComponent("manifest.json"),options:.atomic)
        return snapshot
    }
}
#endif
