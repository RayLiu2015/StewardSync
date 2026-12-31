import AppKit
import AVFoundation
import SwiftUI
import WristCore

@MainActor final class Desk: ObservableObject {
    @Published var sessions = [Session]()
    @Published var current: Session?
    @Published var clips = [Clip]()
    @Published var journal = Journal()
    @Published var status = "等待语音"
    @Published var selected: String?
    @Published var running = false
    @Published var playback = ""
    @Published private(set) var audioExpired = false
    @Published private(set) var audioDeadline: Date?
    @Published private(set) var retentionStatus = ""
    private var retention: Task<Void,Never>?
    @Published private var cleaning: UUID?
    @Published private var processing: UUID?
    @Published private var owned: UUID?
    @Published private(set) var voiceInfo: VoiceInfo?
    @Published private(set) var voiceBusy = false
    @Published private(set) var labeling: UUID?
    @Published private(set) var voiceNotice = ""
    private let voices: VoiceMatcher
    private var voiceGeneration = 0
    @Published var error = ""
    @Published var cloudStatus = "未启用"
    @Published var isDemo = false
    @Published var isDirect = false
    @Published var manifest: FeedManifest?
    @Published var owner = "本机"
    @Published var output = UserDefaults.standard.bool(forKey:"agent.output")
    @Published var publishAudio = UserDefaults.standard.bool(forKey:"agent.audio")
    // Start listening for the local receiver’s files if enrollment is present.
    let direct = !CommandLine.arguments.contains("--local-synthetic") &&
        (UserDefaults.standard.bool(forKey:"direct") ||
         FileManager.default.fileExists(atPath:Archive.base.appendingPathComponent("receiver/cert.pem").path))
    @Published var cloudEnabled = PrivateSync.configured && (UserDefaults.standard.object(forKey:"cloud") as? Bool ?? true)
    private var listener:Task<Void,Never>?
    private var syncing:Task<Void,Never>?
    private var player:AVAudioPlayer?
    private var cloud:PrivateSync?
    private var queue = [UUID]()
    private var draining = false
    private var demoID: UUID?
    private var blocked = Set<UUID>()
    private var processed = [UUID:CloudProgress]()
    private let device:UUID
    let store:Archive?
    let demoOnly = CommandLine.arguments.contains("--local-synthetic")
    var feed: Feed { Feed(synthetic:isDemo || demoOnly) }
    var isCloud: Bool { current != nil && !isDemo && !isDirect }
    var progress:String {
        guard let s = current else { return "还没有记录" }
        let state = s.complete(clips) ? "已收齐" : s.stopped ? "已停 · 待补齐" : "接收中"
        return "\(state) · \(stamp(clips.last?.endMS ?? 0)) · \(clips.count) 段"
    }

    init() {
        voices = .shared
        let defaults = UserDefaults.standard
        device = UUID(uuidString:defaults.string(forKey:"machine") ?? "") ?? UUID()
        defaults.set(device.uuidString,forKey:"machine")
        store = try? Archive(Archive.base.appendingPathComponent(demoOnly ? "demo-library" : "library"))
        guard let store else { error = "无法访问本地资料库"; return }
        sessions = store.sessions()
        if demoOnly { simulate(); return }
        Task { await refreshVoice() }
        if let s = sessions.first { select(s) }
        if PrivateSync.configured { cloud = PrivateSync(store:store) }
        if cloudEnabled { connect() }
        if direct { receiveDirect() }
        // Run in the existing app only. Let launch, pending imports and upgrade
        // verification finish before considering any expired session.
        retention = Task { [weak self] in
            do {
                try await Task.sleep(for:.seconds(90))
                while !Task.isCancelled {
                    await self?.maintainAudio()
                    try await Task.sleep(for:.seconds(15 * 60))
                }
            } catch { return }
        }
        for s in sessions where has(s.id,"lan") && direct && (has(s.id,"pending-import") || has(s.id,"pending-speakers")) { enqueue(s.id) }
    }
    private func maintainAudio() async {
        guard let store, !demoOnly, cleaning == nil else { return }
        let candidates = await Task.detached(priority:.background) {
            store.retentionCandidates()
        }.value
        var deferred = 0
        for s in candidates {
            guard !Task.isCancelled else { return }
            guard processing != s.id, !queue.contains(s.id), !blocked.contains(s.id), !voiceBusy, !has(s.id,"pending-speakers"),
                  !(current?.id == s.id && player?.isPlaying == true) else { continue }
            cleaning = s.id
            do {
                let done = try await store.retireAudio(s,feed:Feed(),output:output,
                                                       cloud:cloudEnabled ? cloud : nil,device:device)
                if done, current?.id == s.id { stopPlayback(); select(s) }
            } catch {
                deferred += 1
            }
            cleaning = nil
        }
        retentionStatus = deferred == 0 ? "" : "有 \(deferred) 场原声等待核对，将自动重试"
    }

    private func has(_ id:UUID,_ file:String) -> Bool {
        guard let store else { return false }
        return FileManager.default.fileExists(atPath:store.folder(id).appendingPathComponent(file).path)
    }
    private func read(_ id:UUID) throws -> Journal {
        guard let store, has(id,"journal.json") else { return Journal() }
        return try JSONDecoder().decode(Journal.self,from:Data(contentsOf:store.folder(id).appendingPathComponent("journal.json")))
    }
    func select(_ s:Session) {
        guard let store else { return }
        if current?.id != s.id {
            stopPlayback(); selected = nil; error = ""; owned = nil
            voiceNotice = ""
        }
        current = s
        isDemo = has(s.id,"synthetic")
        isDirect = has(s.id,"lan")
        owner = isDemo ? "合成数据" : isDirect ? "HTTPS 直连" : "私人 iCloud"
        clips = store.clips(s.id)
        audioExpired = store.audioExpired(s.id)
        audioDeadline = audioExpired ? nil : AudioRetention.expires(s,clips:clips)
        journal = (try? read(s.id)) ?? Journal()
        manifest = feed.manifest(s.id)
        status = "已转写 \(journal.entries.filter { $0.type == .transcript }.count) 段"
        if isCloud, cloudEnabled {
            Task {
                guard let state = await cloud?.state(s.id),current?.id == s.id else { return }
                owned = state.lease.device == device ? s.id : nil
                owner = state.lease.device == device ? "本机负责转写" : "其他 Mac 负责转写"
            }
        }
    }

    func simulate() {
        guard !running, let store else { return }
        running = true; error = ""; status = "正在合成语音，约 1 分钟后收到第一批"
        Task { [self] in
            do {
                try await Synthetic.play(to:store) { [weak self] batch in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        do {
                            let id = batch.session.id
                            try Data().write(to:store.folder(id).appendingPathComponent("synthetic"),options:.atomic)
                            self.sessions = store.sessions()
                            if self.demoID != id || self.current?.id == id { self.select(batch.session) }
                            self.demoID = id
                            self.enqueue(id)
                        } catch { self.error = "无法标记合成数据，已停止输出" }
                    }
                }
            } catch { self.error = "合成失败，请检查 Tingting 语音资源与本地空间" }
            running = false
        }
    }

    func receiveDirect() {
        listener?.cancel()
        guard !demoOnly else { return }
        guard direct, let store else { return }
        listener = Task {
            var retryAt = ContinuousClock.now + .seconds(60)
            while !Task.isCancelled {
                do {
                    let ids = try await Task.detached(priority:.utility) { try InboxFiles.importPackets(into:store) }.value
                    guard !Task.isCancelled else { return }
                    if !ids.isEmpty {
                        sessions = store.sessions()
                        if let next = sessions.first(where:{ids.contains($0.id)}),
                           current == nil || current?.id == next.id || current?.stopped == true && !next.stopped { select(next) }
                        for id in Set(ids) { enqueue(id) }
                    }
                    if ContinuousClock.now >= retryAt {
                        retryAt = .now + .seconds(60)
                        for session in sessions where has(session.id,"lan") && (has(session.id,"pending-import") || has(session.id,"pending-speakers")) {
                            enqueue(session.id)
                        }
                    }
                } catch { self.error = "直连收件异常，已保留待检查" }
                try? await Task.sleep(for:.seconds(3))
            }
        }
    }
    func connect() {
        syncing?.cancel()
        guard !demoOnly else { return }
        UserDefaults.standard.set(cloudEnabled,forKey:"cloud")
        guard cloudEnabled,let cloud,let store else { cloudStatus = "同步已关"; return }
        syncing = Task {
            while !Task.isCancelled {
                let result = await cloud.pull()
                guard !Task.isCancelled else { return }
                cloudStatus = result.message
                if result.quarantined { cloudEnabled = false; error = "账户变更，已暂停同步"; return }
                if !result.success {
                    try? await Task.sleep(for:.seconds(result.retryAfter ?? 15))
                    continue
                }
                sessions = store.sessions()
                let incoming = sessions.filter { has($0.id,"icloud-source") && !has($0.id,"lan") && !has($0.id,"synthetic") }
                for s in incoming {
                    guard !Task.isCancelled, cloudEnabled else { return }
                    if current == nil || current?.id == s.id || (current?.stopped == true && !s.stopped && s.id == incoming.first?.id) {
                        select(s)
                    }
                    if store.audioExpired(s.id) && has(s.id,"journal.json") { continue }
                    var cached = await cloud.state(s.id)
                    if cached == nil {
                        do { cached = try await cloud.update(s.id,device:device,onlyIfUnowned:true) }
                        catch {
                            cloudStatus = "等待 iCloud 确认转写设备，将自动重试"
                            continue
                        }
                    }
                    guard let state = cached, !Task.isCancelled, cloudEnabled else { continue }
                    if current?.id == s.id { owned = state.lease.device == device ? s.id : nil }
                    if let data = state.snapshot,let shared = try? JSONDecoder().decode(Journal.self,from:data) {
                        if state.lease.device != device && has(s.id,"pending-speakers") {
                            blocked.insert(s.id)
                            if current?.id == s.id { error = "转写设备已变化，本机的说话人修改暂时保留" }
                            continue
                        }
                        if state.lease.device != device || !has(s.id,"journal.json") {
                            try? data.write(to:store.folder(s.id).appendingPathComponent("journal.json"),options:.atomic)
                            if s.id == current?.id { journal = shared }
                        }
                    }
                    if store.retiring(s.id) {
                        // A fresh Mac may receive only metadata and the transcript.
                        // Do not queue empty audio for recognition or replace the text.
                        if !store.audioExpired(s.id), cleaning == nil, state.snapshot != nil {
                            cleaning = s.id
                            if (try? await store.retireAudio(s,feed:Feed(),output:output,cloud:cloud,device:device)) == true,
                               current?.id == s.id { select(s) }
                            cleaning = nil
                        }
                        continue
                    }
                    if state.lease.device == device && !blocked.contains(s.id) && (!has(s.id,"transcribed") || has(s.id,"pending-speakers")) {
                        let progress = CloudProgress(session:s, clips:store.clips(s.id),lease:state.lease)
                        if processed[s.id] != progress || (has(s.id,"pending-speakers") && processing != s.id) { enqueue(s.id) }
                    }
                }
                if result.more { continue }
                try? await Task.sleep(for:.seconds(incoming.contains(where:{!$0.stopped}) ? 15 : 60))
            }
        }
    }
    func claim() {
        guard isCloud,cloudEnabled,let id = current?.id,let cloud,let store, !store.retiring(id),
              processing != id, cleaning != id, !has(id,"pending-speakers") else { return }
        Task {
            let result = await cloud.pull()
            cloudStatus = result.message
            guard result.success, current?.id == id,cloudEnabled else { return }
            do {
                let state = try await cloud.update(id,device:device)
                if let data = state.snapshot {
                    _ = try JSONDecoder().decode(Journal.self,from:data)
                    try data.write(to:store.folder(id).appendingPathComponent("journal.json"),options:.atomic)
                }
                blocked.remove(id)
                processed[id] = nil
                if let s = store.session(id),current?.id == id { select(s) }
                enqueue(id)
            } catch { self.error = "接手未确认，请联网核对后重试" }
        }
    }

    func outputChanged() {
        guard !demoOnly else { return }
        if !output { publishAudio = false }
        UserDefaults.standard.set(output,forKey:"agent.output")
        UserDefaults.standard.set(publishAudio,forKey:"agent.audio")
        if output, let id = current?.id, !isDemo { enqueue(id) }
    }

    // Processing follows arrivals, independent of which session is visible in the window.
    func enqueue(_ id:UUID) {
        guard cleaning != id else { return }
        if !queue.contains(id) { queue.append(id) }
        guard !draining else { return }
        draining = true
        Task {
            defer { draining = false }
            while !queue.isEmpty {
                let next = queue.removeFirst()
                do { try await process(next) }
                catch { self.error = "转写或输出未完成，原始片段已保留。请检查语音资源和空间。" }
            }
        }
    }
    private func process(_ id:UUID) async throws {
        guard let store,let s = store.session(id) else { return }
        processing = id
        let backfill = labeling == id
        defer {
            processing = nil
            if backfill { labeling = nil }
        }
        if store.retiring(id) {
            if store.audioExpired(id), output {
                let m = try Feed().write(s,journal:read(id),archive:store,audio:false)
                if current?.id == id { manifest = m }
            }
            return
        }
        let synthetic = has(id,"synthetic")
        let lan = has(id,"lan")
        var lease: Lease?
        if !lan && !synthetic {
            guard cloudEnabled, !blocked.contains(id),let state = await cloud?.state(id),
                  state.lease.device == device else {
                if backfill { voiceNotice = "请在负责转写的 Mac 上补标，或先连接 iCloud。" }
                return
            }
            lease = state.lease
        }
        func permitted() -> Bool {
            !store.deleted(id) && !store.retiring(id) && (synthetic || (lan && direct) || (lease != nil && cloudEnabled && !blocked.contains(id)))
        }
        guard permitted() else { return }
        var profile: VoiceInfo?
        if !synthetic {
            await refreshVoice()
            if let currentProfile = voiceInfo, backfill || currentProfile.applies(to:s) { profile = currentProfile }
        }
        let generation = voiceGeneration
        guard permitted() else { return }
        let parts = store.clips(id)
        var value = try read(id)
        let destination = Feed(synthetic:synthetic)
        func save() throws {
            try JSONEncoder().encode(value).write(to:store.folder(id).appendingPathComponent("journal.json"),options:.atomic)
            if current?.id == id { journal = value; clips = parts; current = s }
        }
        func deliver() throws {
            guard permitted(),synthetic || output else { return }
            let m = try destination.write(s,journal:value,archive:store,audio:synthetic || publishAudio,clips:parts)
            if current?.id == id { manifest = m }
        }
        for mark in s.marks {
            if let c = parts.last(where:{ $0.startMS <= mark && mark <= $0.endMS }) {
                value.put(Event(.mark,"手动标记 · "+stamp(mark),c,origin:"手表标记",suffix:"-\(mark)"))
            }
        }
        try save()
        // Publish cloud transcripts only after conditional owner verification.
        if lease == nil { try deliver() }
        let done = Set(value.entries.filter { $0.type == .transcript }.flatMap(\.refs))
        var failed = 0, untagged = 0
        for c in parts where !done.contains(c.id) || (backfill && profile != nil) {
            guard permitted() else { return }
            let prior = done.contains(c.id) ? value.entries.first { $0.type == .transcript && $0.refs == [c.id] } : nil
            if let prior, prior.text.isEmpty || prior.verifiedTurns?.contains(where:\.manual) == true { continue }
            if current?.id == id {
                status = prior == nil ? "离线转写 · 第 \(c.sequence+1) 段" : "补标说话人 · \(c.sequence+1)/\(parts.count)"
            }
            let url = store.audio(c)
            var timed: TimedTranscript?
            if profile != nil && !voiceBusy { timed = try? await Mandarin().analyze(url) }
            let text: String
            if let prior { text = prior.text }
            else if let timed { text = timed.text }
            else {
                do { text = try await Mandarin().transcribe(url) }
                catch { failed += 1; continue }
            }
            guard permitted() else { return }
            var turns: [SpeakerTurn]?
            if let profile, !text.isEmpty, generation == voiceGeneration, !voiceBusy {
                do {
                    turns = try await voices.turns(store:store,clip:c,text:text,timed:timed,using:profile)
                } catch {
                    // A missing model or a locked Keychain must never block ASR.
                    untagged += 1
                }
            }
            guard permitted() else { return }
            if generation != voiceGeneration || voiceBusy { turns = nil }
            if let prior {
                guard let turns, value.annotate(prior,turns:turns) else { continue }
                try markVoicePending(id)
            } else { value.ingest(text,clip:c,turns:turns) }
            try save()
        }
        if current?.id == id && untagged > 0 { voiceNotice = "\(untagged) 段未能标记，已保留转写，可稍后补标。" }
        guard permitted() else { return }
        if let lease,let cloud {
            do {
                let data = try JSONEncoder().encode(value.sourceOnly())
                _ = try await cloud.update(id,device:device,submitting:lease,snapshot:data)
            } catch Failure.stale {
                blocked.insert(id)
                if current?.id == id { owner = "处理权已变化，请重新接手" }
                return
            } catch {
                // Local audio and transcripts remain useful if the upload fails.
                // Recheck the lease before the next commit, including after relaunch.
                processed[id] = nil
                cloudStatus = "转写已留在本机，等待 iCloud 确认"
                return
            }
        }
        guard permitted() else { return }
        try deliver()
        if has(id,"pending-speakers") {
            try FileManager.default.removeItem(at:store.folder(id).appendingPathComponent("pending-speakers"))
        }
        if current?.id == id && backfill && untagged == 0 && failed == 0 && generation == voiceGeneration {
            voiceNotice = "本场说话人已核对，原文与手动修改保持不变。"
        }
        if failed == 0 {
            if s.complete(parts) { try Data().write(to:store.folder(id).appendingPathComponent("transcribed")) }
            if let lease { processed[id] = CloudProgress(session:s,clips:parts,lease:lease) }
            if lan && store.session(id) == s && store.clips(id).count == parts.count {
                try? FileManager.default.removeItem(at:store.folder(id).appendingPathComponent("pending-import"))
            }
        }
        if current?.id == id {
            status = failed == 0 ? "已转写 \(parts.count) 段" : "有 \(failed) 段未转写，请检查简体中文资源"
        }
    }
    func play(_ id:String) {
        guard let store,let c = clips.first(where:{$0.id == id}), cleaning != c.session, !store.audioExpired(c.session) else { return }
        do {
            player = try AVAudioPlayer(contentsOf:store.audio(c))
            if player?.play() == true { selected = id; playback = id }
        } catch { self.error = "该段无法播放" }
    }
    func stopPlayback() { player?.stop(); playback = "" }
    func remove() {
        guard let store,let id = current?.id,!running, cleaning != id else { return }
        stopPlayback(); queue.removeAll { $0 == id }
        if labeling == id { labeling = nil }
        do {
            try feed.remove(id)
            // Include earlier local exports only when the user explicitly deletes that session.
            for name in ["Assistant","AgentFeed"] {
                try Feed(base:Archive.base.appendingPathComponent(name)).remove(id)
            }
            try store.remove(id)
            current = nil; journal = Journal(); clips = []; manifest = nil; audioExpired = false; audioDeadline = nil; isDemo = false; isDirect = false
            sessions = store.sessions()
            if let s = sessions.first { select(s) }
        } catch { self.error = "本机数据清理未完成" }
    }
}

extension Desk {
    var profileEditable: Bool {
        !demoOnly && !voiceBusy && processing == nil && cleaning == nil && labeling == nil
    }
    var canEnrollCurrent: Bool {
        guard let s = current, let store else { return false }
        return profileEditable && !isDemo && !store.retiring(s.id) && s.complete(clips) && !clips.isEmpty
    }
    var canAdjustSpeakers: Bool {
        guard let s = current, let store, !demoOnly, !isDemo, !voiceBusy, !store.retiring(s.id),
              !blocked.contains(s.id), cleaning != s.id, processing != s.id, labeling == nil,
              !queue.contains(s.id), s.complete(clips) else { return false }
        return isDirect ? direct : (cloudEnabled && owned == s.id)
    }
    var hasSpeech: Bool { !journal.lines.isEmpty }

    func refreshVoice() async {
        guard !demoOnly else { return }
        let generation = voiceGeneration
        do {
            let info = try await voices.info()
            guard generation == voiceGeneration else { return }
            voiceInfo = info
        } catch {
            guard generation == voiceGeneration else { return }
            voiceInfo = nil
            voiceNotice = (error as? VoiceIssue)?.errorDescription ?? "暂时无法读取声音设置。"
        }
    }
    @discardableResult
    func setVoice(from session: Session, clips selected: [Clip]) async -> Bool {
        guard canEnrollCurrent, let store, session.id == current?.id, !selected.isEmpty else { return false }
        stopPlayback()
        voiceBusy = true
        voiceGeneration += 1
        defer { voiceBusy = false }
        do {
            voiceInfo = try await voices.enroll(store:store,session:session,clips:selected,replacing:voiceInfo != nil)
            voiceNotice = "已启用，新录音会自动标记说话人。"
            return true
        } catch {
            voiceNotice = (error as? VoiceIssue)?.errorDescription ?? "未能保存本机声音样本。"
            return false
        }
    }
    func forgetVoice() async {
        guard profileEditable else { return }
        voiceBusy = true
        voiceGeneration += 1
        defer { voiceBusy = false }
        do {
            try await voices.forget()
            voiceInfo = nil
            voiceNotice = "已删除本机声音样本，原有转写和标签保留。"
        } catch { voiceNotice = "删除失败，声音样本仍保留。请解锁后重试。" }
    }
    func backfillSpeakers() {
        guard canAdjustSpeakers, let id = current?.id, voiceInfo != nil, hasSpeech else { return }
        voiceNotice = ""
        labeling = id
        enqueue(id)
    }
    private func markVoicePending(_ id: UUID) throws {
        guard let store, !store.deleted(id), !store.retiring(id) else { throw VoiceIssue.stale }
        let path = store.folder(id).appendingPathComponent("pending-speakers")
        if !has(id,"pending-speakers") { try Data().write(to:path,options:.atomic) }
    }
    func correctSpeaker(_ event: Event, at index: Int, to label: VoiceLabel) {
        guard let store, let id = current?.id, id == event.session, canAdjustSpeakers else { return }
        do {
            var updated = try read(id)
            guard updated.correctSpeaker(event,at:index,to:label) else { return }
            try markVoicePending(id)
            try JSONEncoder().encode(updated).write(to:store.folder(id).appendingPathComponent("journal.json"),options:.atomic)
            journal = updated
            voiceNotice = "本句标签已手动确认，不会用于更新声音样本。"
            enqueue(id)
        } catch { self.error = "无法保存说话人修改，请重试。" }
    }
}
