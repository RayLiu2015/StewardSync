#if os(macOS)
import Foundation

extension Feed {
    // Never replace a transcript with an empty render, reset an event cursor, or
    // touch text files when aging out the independently exported audio.
    func checkedExport(_ timeline: AudioTimeline, journal: Journal, required: Bool) throws -> FeedManifest? {
        let id = timeline.id
        let dir = folder(id)
        guard !synthetic else { throw Failure.invalid }
        guard try RetentionFiles.exists(base,directory:true),
              try RetentionFiles.exists(base.appendingPathComponent("sessions"),directory:true),
              try RetentionFiles.exists(dir,directory:true) else {
            if required { throw Failure.unavailable }
            return nil
        }
        for name in ["manifest.json","events.jsonl","transcript.md","notes.md"] {
            guard try RetentionFiles.exists(dir.appendingPathComponent(name)) else { throw Failure.invalid }
        }
        guard let m = manifest(id), m.sessionID == id, m.schemaVersion == 1, !m.synthetic, m.complete,
              m.stopped, m.lastSequence == timeline.session.lastSequence, m.missing.isEmpty,
              m.received == timeline.clips.map(\.sequence), m.pendingTranscription.isEmpty,
              m.gaps == timeline.session.gaps, m.marksMS == timeline.session.marks else { throw Failure.invalid }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let log = try Data(contentsOf:dir.appendingPathComponent("events.jsonl"))
        let rows = log.split(separator:10)
        guard rows.count == m.eventCount, log.last == 10 else { throw Failure.invalid }
        var latest = [String:Event]()
        for row in rows {
            let event = try decoder.decode(Event.self,from:Data(row))
            guard event.session == id, event.type == .transcript || event.type == .mark else { throw Failure.invalid }
            if (latest[event.id]?.version ?? 0) < event.version { latest[event.id] = event }
        }
        let entries = journal.sourceEvents
        guard entries.count == latest.count, entries.allSatisfy({ e in
            guard let saved = latest[e.id] else { return false }
            return saved.type == e.type && saved.refs == e.refs && saved.version == e.version &&
                saved.text == e.text && saved.startMS == e.startMS && saved.endMS == e.endMS && saved.edited == e.edited &&
                saved.speakerTurns == e.speakerTurns && (e.speakerTurns == nil || e.verifiedTurns != nil)
        }) else { throw Failure.conflict }
        let text = Self.render(timeline.session,entries:entries,missing:[])
        guard try Data(contentsOf:dir.appendingPathComponent("transcript.md")) == Data(text.utf8) else { throw Failure.conflict }
        let audio = dir.appendingPathComponent("audio")
        let index = dir.appendingPathComponent("audio.json")
        if try RetentionFiles.exists(index) {
            let rows = try JSONDecoder().decode([[String:String]].self,from:Data(contentsOf:index))
            guard rows.count == timeline.clips.count else { throw Failure.invalid }
            for (row,clip) in zip(rows,timeline.clips) {
                guard row["id"] == clip.id, row["sha256"] == clip.sha256,
                      row["path"] == "audio/\(clip.sequence)-\(clip.filename)" else { throw Failure.invalid }
            }
        } else if m.includesAudio { throw Failure.invalid }
        if try RetentionFiles.exists(audio,directory:true) {
            for c in timeline.clips {
                try RetentionFiles.check(audio.appendingPathComponent("\(c.sequence)-\(c.filename)"),
                                         clip:c,allowMissing:!m.includesAudio)
            }
        } else if m.includesAudio { throw Failure.invalid }
        return m
    }

    func retire(_ receipt: AudioRetirement, export: FeedManifest) throws {
        let dir = folder(receipt.id)
        var m = export
        if m.audioExpiredAt == nil || m.includesAudio {
            m.includesAudio = false
            m.audioExpiredAt = receipt.retiredAt
            m.updatedAt = Date()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
            try encoder.encode(m).write(to:dir.appendingPathComponent("manifest.json"),options:.atomic)
        }
        let audio = dir.appendingPathComponent("audio")
        try RetentionFiles.unlinkFile(dir.appendingPathComponent("audio.json"))
        guard try RetentionFiles.exists(audio,directory:true) else { return }
        for c in receipt.timeline.clips {
            try RetentionFiles.unlinkFile(audio.appendingPathComponent("\(c.sequence)-\(c.filename)"))
        }
        // rmdir only succeeds on an empty directory. Keep unrelated user files.
        if rmdir(audio.path) != 0 && errno != ENOTEMPTY && errno != ENOENT { throw Failure.unavailable }
    }
}

extension Archive {
    private func readJournal(_ id: UUID) throws -> Journal {
        let file = folder(id).appendingPathComponent("journal.json")
        guard try RetentionFiles.exists(file) else { throw Failure.unavailable }
        return try JSONDecoder().decode(Journal.self,from:Data(contentsOf:file))
    }

    private func finishRetirement(_ receipt: AudioRetirement, journal: Journal, feed: Feed,
                                  required: Bool, remote: Bool) throws {
        AudioRetention.lock.lock(); defer { AudioRetention.lock.unlock() }
        guard try readJournal(receipt.id).sourceEvents == journal.sourceEvents else { throw Failure.stale }
        try validateLocal(receipt.timeline,allowMissing:remote || audioExpired(receipt.id))
        if let export = try feed.checkedExport(receipt.timeline,journal:journal,required:required) {
            try feed.retire(receipt,export:export)
        }
        try pruneLocal(receipt,remote:remote)
    }

    // Invoked by the running Mac app, never by a separate importer or an Agent.
    @discardableResult public func retireAudio(_ s: Session, feed: Feed, output: Bool, cloud: PrivateSync?,
                                               device: UUID, now: Date = Date()) async throws -> Bool {
        let id = s.id
        guard due(s,now:now), session(id) == s, !flag(id,"pending-import"), !flag(id,"pending-speakers") else { return false }
        let local = retirement(id)
        let received = remoteRetirement(id)
        guard !retiring(id) || local != nil || received != nil else { throw Failure.invalid }
        let remote = received != nil || (local != nil && flag(id,"icloud-source"))
        let timeline: AudioTimeline
        if let known = local ?? received {
            timeline = known.timeline
        } else {
            let parts = recordedClips(id)
            guard let deadline = AudioRetention.expires(s,clips:parts), now >= deadline else { return false }
            timeline = try AudioTimeline(s,parts)
        }
        guard timeline.session == s, !flag(id,"synthetic"),
              flag(id,"lan") != flag(id,"icloud-source"),
              remote || flag(id,"transcribed") else { return false }
        let journal = try readJournal(id)
        guard timeline.recognizes(journal) else { throw Failure.invalid }
        // A new reader might have never downloaded audio or published an export.
        // A prior export is always validated, even when output was later disabled.
        let required = output && !remote
        let receipt: AudioRetirement
        if let known = local ?? received {
            receipt = known
            if remote {
                guard let data = try? Data(contentsOf:folder(id).appendingPathComponent("shared.json")),
                      let state = try? JSONDecoder().decode(PrivateSync.SharedState.self,from:data),
                      state.id == id, let snapshot = state.snapshot,
                      try JSONDecoder().decode(Journal.self,from:snapshot).sourceEvents == journal.sourceEvents
                else { throw Failure.unavailable }
            }
        } else if flag(id,"icloud-source") {
            guard let cloud else { return false }
            try validateLocal(timeline,allowMissing:false)
            _ = try feed.checkedExport(timeline,journal:journal,required:required)
            receipt = try await cloud.retireCloud(timeline,journal:journal,device:device,now:now)
        } else {
            receipt = try AudioRetirement(timeline,now:now)
        }
        guard now >= receipt.retiredAt else { return false }
        try finishRetirement(receipt,journal:journal,feed:feed,required:required,remote:remote)
        return true
    }
}
#endif
