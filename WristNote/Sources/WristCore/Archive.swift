import AVFoundation
import CryptoKit
import Foundation

public enum Failure: Error {
    case invalid, conflict, deleted, noSpace, missingLanguage, unsafeEndpoint, unavailable, stale
}

public func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
public func privateDirectory(_ url: URL) throws {
    var url = url
    let fm = FileManager.default
    var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    #if !os(macOS)
    attrs[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: attrs)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
}

public struct Clip: Codable, Identifiable, Equatable, Sendable {
    public let version: Int
    public let session: UUID
    public let source: UUID
    public let sequence: Int
    public let startSample: Int64
    public let frames: Int
    public let rate: Int
    public let startMS: Int
    public let encoding: String
    public let bitRate: Int
    public let bytes: Int
    public let sha256: String
    public let capturedAt: Date
    public let sealedAt: Date
    public var id: String { "\(session.uuidString)-\(sequence)" }
    public var endMS: Int { startMS + Int((Double(frames) * 1000 / Double(rate)).rounded()) }
    public var filename: String { encoding == "aac-lc" ? "audio.m4a" : "audio.caf" }
    public var valid: Bool {
        version == 1 && (0...1_000_000).contains(sequence) && (0...1_000_000_000_000).contains(startSample)
        && (8000...96000).contains(rate) && (1...rate*15).contains(frames)
        && (0...1_000_000_000).contains(startMS) && ["aac-lc","pcm16"].contains(encoding)
        && (1...4_000_000).contains(bytes) && sha256.count == 64
    }
}
public struct Gap: Codable, Equatable, Sendable {
    public let fromMS, toMS: Int
    public let reason: String
}
public struct Session: Codable, Equatable, Sendable {
    public let id: UUID
    public let source: UUID
    public let started: Date
    public var marks = [Int]()
    public var gaps = [Gap]()
    // Optional for pre-policy recordings. A stop can happen well after the last sealed clip.
    public var finishedAt: Date?
    public var lastSequence: Int?
    public var totalFrames: Int64?
    public var revision = 0
    var provisional: Bool?
    public var stopped: Bool { lastSequence != nil }
    public init(id: UUID = UUID(), source: UUID = UUID(), started: Date = Date()) {
        self.id = id; self.source = source; self.started = started
    }
    public func missing(_ clips: [Clip]) -> [Int] {
        let have = Set(clips.map(\.sequence))
        let last = lastSequence ?? have.max() ?? -1
        return (0..<max(0, min(last, 1_000_000) + 1)).filter { !have.contains($0) }
    }
    public func complete(_ clips: [Clip]) -> Bool {
        guard stopped, let lastSequence, clips.count == lastSequence + 1 else { return false }
        var count: Int64 = 0
        for (i,c) in clips.sorted(by: { $0.sequence < $1.sequence }).enumerated() {
            guard c.session == id, c.source == source, c.sequence == i, c.startSample == count else { return false }
            count += Int64(c.frames)
        }
        return count == totalFrames
    }
}

public struct Archive: Sendable {
    public let root: URL
    public init(_ root: URL) throws { self.root = root; try privateDirectory(root) }
    public static var base: URL {
        URL.applicationSupportDirectory.appendingPathComponent("StewardSyncOpen/WristNote",isDirectory:true)
    }
    public func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }
    func target(_ c: Clip) -> URL { folder(c.session).appendingPathComponent("c\(c.sequence)") }
    public func audio(_ c: Clip) -> URL { target(c).appendingPathComponent(c.filename) }
    func tomb(_ id: UUID) -> URL { root.appendingPathComponent("deleted-" + id.uuidString) }
    public func deleted(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: tomb(id).path) }
    public func remove(_ id: UUID) throws {
        AudioRetention.lock.lock(); defer { AudioRetention.lock.unlock() }
        try Data().write(to: tomb(id), options: .atomic)
        if FileManager.default.fileExists(atPath: folder(id).path) { try FileManager.default.removeItem(at: folder(id)) }
    }
    public func save(_ s: Session) throws {
        guard !deleted(s.id) else { throw Failure.deleted }
        guard (-1...1_000_000).contains(s.lastSequence ?? -1), s.revision >= 0 else { throw Failure.invalid }
        if retiring(s.id), let frozen = retirement(s.id) ?? remoteRetirement(s.id) {
            let expected = frozen.timeline.session
            guard expected.source == s.source else { throw Failure.conflict }
            if s.revision < expected.revision { return }
            guard s == expected else { throw Failure.conflict }
        }
        if let old = session(s.id) {
            guard old.source == s.source else { throw Failure.conflict }
            if s.revision < old.revision { return }
            if old.revision == s.revision && old != s && old.provisional != true { throw Failure.conflict }
        }
        try privateDirectory(folder(s.id))
        try JSONEncoder().encode(s).write(to: folder(s.id).appendingPathComponent("session.json"), options:.atomic)
    }
    public func session(_ id: UUID) -> Session? {
        guard !deleted(id), let s = try? JSONDecoder().decode(Session.self, from: Data(contentsOf: folder(id).appendingPathComponent("session.json"))), s.id == id else { return nil }
        return s
    }
    public func sessions() -> [Session] {
        files(root).compactMap { UUID(uuidString:$0.lastPathComponent) }.compactMap(session).sorted { $0.started > $1.started }
    }
    func files(_ dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at:dir, includingPropertiesForKeys:nil)) ?? []
    }
    func readClip(_ dir: URL) throws -> Clip {
        let c = try JSONDecoder().decode(Clip.self, from: Data(contentsOf:dir.appendingPathComponent("meta.json")))
        guard c.valid else { throw Failure.invalid }
        return c
    }
    public func clips(_ id: UUID) -> [Clip] {
        guard !deleted(id) else { return [] }
        if let receipt = retirement(id) { return receipt.timeline.clips }
        return recordedClips(id)
    }
    func recordedClips(_ id: UUID) -> [Clip] {
        return files(folder(id)).compactMap { url -> Clip? in
            guard url.lastPathComponent.hasPrefix("c"), let c = try? readClip(url), c.session == id,
                  target(c).lastPathComponent == url.lastPathComponent else { return nil }
            return c
        }.sorted { $0.sequence < $1.sequence }
    }
    public func verify(_ c: Clip, _ file: URL) throws {
        guard c.valid, (try file.resourceValues(forKeys:[.fileSizeKey])).fileSize == c.bytes,
              digest(try Data(contentsOf:file)) == c.sha256 else { throw Failure.invalid }
        let stream = try AVAudioFile(forReading:file)
        guard stream.processingFormat.sampleRate == Double(c.rate), stream.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat:stream.processingFormat, frameCapacity:AVAudioFrameCount(c.frames + 4096)) else { throw Failure.invalid }
        try stream.read(into:buffer)
        guard Int(buffer.frameLength) >= c.frames, Int(buffer.frameLength) - c.frames < 2048 else { throw Failure.invalid }
    }
    func commit(_ c: Clip, dir: URL) throws {
        let fm = FileManager.default
        guard !deleted(c.session) else { throw Failure.deleted }
        try verify(c,dir.appendingPathComponent(c.filename))
        try JSONEncoder().encode(c).write(to:dir.appendingPathComponent("meta.json"),options:.atomic)
        if fm.fileExists(atPath:target(c).path) {
            if let old = try? readClip(target(c)), old == c, (try? verify(old,audio(old))) != nil {
                try fm.removeItem(at:dir); return
            }
            try fm.moveItem(at:dir,to:folder(c.session).appendingPathComponent("conflict-" + UUID().uuidString))
            throw Failure.conflict
        }
        try fm.moveItem(at:dir,to:target(c))
    }
    func stage(_ id: UUID) throws -> URL {
        guard !deleted(id) else { throw Failure.deleted }
        let dir = folder(id).appendingPathComponent(".writing-" + UUID().uuidString)
        try privateDirectory(dir)
        return dir
    }
    public func receive(_ c: Clip, from file: URL) throws {
        AudioRetention.lock.lock(); defer { AudioRetention.lock.unlock() }
        // A redownload or a direct retransmission must never resurrect expired media.
        if retiring(c.session) {
            guard let timeline = retirement(c.session)?.timeline ?? remoteRetirement(c.session)?.timeline,
                  timeline.clips.indices.contains(c.sequence), timeline.clips[c.sequence] == c else { throw Failure.conflict }
            return
        }
        guard c.valid, session(c.session).map({ $0.source == c.source }) ?? true,
              try file.resourceValues(forKeys:[.fileSizeKey]).fileSize == c.bytes else { throw Failure.invalid }
        let dir = try stage(c.session)
        try FileManager.default.copyItem(at:file,to:dir.appendingPathComponent(c.filename))
        try commit(c,dir:dir)
        if session(c.session) == nil {
            var inferred = Session(id:c.session,source:c.source,started:c.capturedAt.addingTimeInterval(-Double(c.startMS)/1000))
            inferred.provisional = true
            try save(inferred)
        }
        try receipt(c,"received")
    }
    public func receipt(_ c: Clip,_ name:String) throws {
        try JSONEncoder().encode(Date()).write(to:target(c).appendingPathComponent(name),options:.atomic)
    }
    public func has(_ c: Clip,_ name:String) -> Bool {
        FileManager.default.fileExists(atPath:target(c).appendingPathComponent(name).path)
    }
    // Call only before starting capture/transport. Never guess an uncommitted timeline.
    public func recover() -> Int {
        var damaged = 0
        for url in files(root) {
            guard let id = UUID(uuidString:url.lastPathComponent) else { continue }
            if deleted(id) { try? remove(id); continue }
            // Retired clips retain their metadata and delivery receipts, without media.
            if audioExpired(id) {
                if retirement(id)?.timeline.session != session(id) { damaged += 1 }
                continue
            }
            for dir in files(url) where dir.lastPathComponent.hasPrefix(".writing-") || dir.lastPathComponent.hasPrefix("c") {
                do {
                    let c = try readClip(dir)
                    guard c.session == id else { throw Failure.invalid }
                    if dir.lastPathComponent.hasPrefix(".writing-") { try commit(c,dir:dir) }
                    else { try verify(c,dir.appendingPathComponent(c.filename)) }
                } catch {
                    damaged += 1
                    if !dir.lastPathComponent.hasPrefix("conflict-") {
                        try? FileManager.default.moveItem(at:dir,to:url.appendingPathComponent("damaged-" + UUID().uuidString))
                    }
                }
            }
        }
        return damaged
    }
}
