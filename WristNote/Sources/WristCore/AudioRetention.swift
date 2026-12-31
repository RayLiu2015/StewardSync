import Foundation
import Darwin

/// A session is kept for a full local calendar month after it ends, including pauses.
/// Older captures have no finishedAt. Never expire a newer tail on the start date.
public enum AudioRetention {
    public static func oneMonth(after date: Date, zone: TimeZone = .current) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(byAdding: .month, value: 1, to: date) ?? .distantFuture
    }

    public static func expires(_ session: Session, clips: [Clip], zone: TimeZone = .current) -> Date? {
        guard !clips.isEmpty, session.complete(clips) else { return nil }
        let end = clips.reduce(max(session.started,session.finishedAt ?? session.started)) { latest, clip in
            max(latest,clip.sealedAt,session.started.addingTimeInterval(Double(clip.endMS)/1000))
        }
        return oneMonth(after:end,zone:zone)
    }

    // Protect the transition from "playable" to "transcript only" against late
    // imports, foreground playback requests and re-exports in the same process.
    static let lock = NSRecursiveLock()
}

/// No encoded sound, filenames supplied by peers, or transcript contents.
struct AudioTimeline: Codable, Equatable, Sendable {
    let session: Session
    let clips: [Clip]
    var id: UUID { session.id }
    init(_ session: Session, _ clips: [Clip]) throws {
        self.session = session
        self.clips = clips
        guard valid else { throw Failure.invalid }
    }
    var valid: Bool {
        !clips.isEmpty && session.lastSequence == clips.count-1 && session.provisional != true && session.revision >= 0 &&
        clips.allSatisfy { $0.valid && $0.sha256.allSatisfy({ $0.isHexDigit && $0.isASCII }) } &&
        session.complete(clips)
    }
    var bytes: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }
    func recognizes(_ journal: Journal) -> Bool {
        var remaining = [String:Clip]()
        for clip in clips { remaining[clip.id] = clip }
        for e in journal.sourceEvents {
            guard e.session == id, e.version > 0, e.refs.count == 1 else { return false }
            guard e.type == .transcript else { continue }
            guard let clip = remaining.removeValue(forKey:e.refs[0]), e.id == clip.id + "-transcript",
                  e.startMS == clip.startMS, e.endMS == clip.endMS else { return false }
        }
        // Silence can legitimately yield an empty result. A missing event is a failure.
        return remaining.isEmpty
    }
}

struct AudioRetirement: Codable, Equatable, Sendable {
    let timeline: AudioTimeline
    let retiredAt: Date
    let zone: TimeZone
    var id: UUID { timeline.id }
    init(_ timeline: AudioTimeline, now: Date, zone: TimeZone = .current) throws {
        self.timeline = timeline
        self.retiredAt = now
        self.zone = zone
        guard valid else { throw Failure.unavailable }
    }
    var valid: Bool {
        guard timeline.valid,
              let deadline = AudioRetention.expires(timeline.session,clips:timeline.clips,zone:zone)
        else { return false }
        return retiredAt >= deadline
    }
}

/// Scope every deletion to fixed, locally derived names. Do not follow symlinks,
/// recursively erase a directory or treat an I/O error as an absent file.
enum RetentionFiles {
    static func exists(_ path: URL, directory: Bool = false) throws -> Bool {
        var status = stat()
        if lstat(path.path,&status) != 0 {
            if errno == ENOENT { return false }
            throw Failure.unavailable
        }
        guard (status.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) else { throw Failure.invalid }
        return true
    }
    static func check(_ path: URL, clip: Clip, allowMissing: Bool) throws {
        if try !exists(path) {
            guard allowMissing else { throw Failure.invalid }
            return
        }
        guard (try path.resourceValues(forKeys:[.fileSizeKey])).fileSize == clip.bytes,
              digest(try Data(contentsOf:path)) == clip.sha256 else { throw Failure.conflict }
    }
    static func unlinkFile(_ path: URL) throws {
        guard try exists(path) else { return }
        guard unlink(path.path) == 0 || errno == ENOENT else { throw Failure.unavailable }
    }
}

extension Archive {
    func flag(_ id: UUID,_ name: String) -> Bool {
        FileManager.default.fileExists(atPath:folder(id).appendingPathComponent(name).path)
    }
    private func readReceipt(_ id: UUID,_ name: String) -> AudioRetirement? {
        let url = folder(id).appendingPathComponent(name)
        guard (try? RetentionFiles.exists(url)) == true,
              let value = try? JSONDecoder().decode(AudioRetirement.self,from:Data(contentsOf:url)),
              value.id == id, value.valid else { return nil }
        return value
    }
    func retirement(_ id: UUID) -> AudioRetirement? { readReceipt(id,"audio-retired.json") }
    func remoteRetirement(_ id: UUID) -> AudioRetirement? { readReceipt(id,"remote-retirement.json") }
    public func retiring(_ id: UUID) -> Bool {
        flag(id,"audio-retired.json") || flag(id,"remote-retirement.json")
    }
    public func audioExpired(_ id: UUID) -> Bool { flag(id,"audio-retired.json") }
    func pruned(_ id: UUID) -> Bool { audioExpired(id) && flag(id,"audio-pruned") }
    public func retentionCandidates(now: Date = Date()) -> [Session] {
        sessions().filter { due($0,now:now) }
    }
    func due(_ session: Session, now: Date) -> Bool {
        guard session.stopped, !pruned(session.id), !deleted(session.id), !flag(session.id,"synthetic") else { return false }
        return retiring(session.id) || now >= AudioRetention.oneMonth(after:session.finishedAt ?? session.started)
    }

    func validateLocal(_ timeline: AudioTimeline, allowMissing: Bool) throws {
        let id = timeline.id
        guard try RetentionFiles.exists(root,directory:true),
              try RetentionFiles.exists(folder(id),directory:true),
              try RetentionFiles.exists(folder(id).appendingPathComponent("session.json")),
              !flag(id,"synthetic"), !flag(id,"pending-import"), timeline.valid,
              session(id) == timeline.session else { throw Failure.invalid }
        let local = recordedClips(id)
        guard (allowMissing || local == timeline.clips),
              local.allSatisfy({ timeline.clips.indices.contains($0.sequence) && timeline.clips[$0.sequence] == $0 })
        else { throw Failure.conflict }
        for c in timeline.clips {
            guard try RetentionFiles.exists(target(c),directory:true) else {
                if allowMissing { continue }
                throw Failure.invalid
            }
            guard try RetentionFiles.exists(target(c).appendingPathComponent("meta.json")),
                  try readClip(target(c)) == c else { throw Failure.invalid }
            try RetentionFiles.check(audio(c),clip:c,allowMissing:allowMissing)
        }
    }

    // The durable receipt comes first. Interrupted cleanup is retried until
    // audio-pruned is written. The original session and clip metadata survive.
    func pruneLocal(_ receipt: AudioRetirement, remote: Bool = false) throws {
        AudioRetention.lock.lock(); defer { AudioRetention.lock.unlock() }
        let id = receipt.id
        guard receipt.valid else { throw Failure.invalid }
        if audioExpired(id) {
            guard retirement(id) == receipt else { throw Failure.conflict }
        }
        try validateLocal(receipt.timeline,allowMissing:remote || audioExpired(id))
        if !audioExpired(id) {
            try JSONEncoder().encode(receipt).write(to:folder(id).appendingPathComponent("audio-retired.json"),options:.atomic)
            guard retirement(id) == receipt else { throw Failure.invalid }
        }
        for clip in receipt.timeline.clips {
            if try RetentionFiles.exists(target(clip),directory:true) {
                try RetentionFiles.unlinkFile(audio(clip))
            }
        }
        try Data().write(to:folder(id).appendingPathComponent("audio-pruned"),options:.atomic)
        if flag(id,"remote-retirement.json") {
            try RetentionFiles.unlinkFile(folder(id).appendingPathComponent("remote-retirement.json"))
        }
    }
}
