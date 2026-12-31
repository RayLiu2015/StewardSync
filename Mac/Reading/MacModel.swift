import Foundation
import AppKit
import AVFoundation
import Combine
import ServiceManagement

enum CaptureFilter: Hashable {
    case all, kind(CaptureKind), book(UUID)
    func includes(_ capture: ReadingCapture) -> Bool {
        switch self {
        case .all: return true
        case .kind(let kind): return capture.recordingKind == kind
        case .book(let id): return capture.recordingKind == .reading && capture.bookID == id
        }
    }
}

@MainActor final class MacModel: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    let library: ReadingLibrary
    let cloud: ReadingCloudSync
    let site = SiteConnection()
    let speech = LocalTranscription()
    @Published var selectedCapture: UUID?
    @Published var filter: CaptureFilter = .all
    @Published var query = ""
    @Published var activity = ""
    @Published var error = ""
    @Published var isWorking = false
    @Published var showConnection = false
    @Published var showBookForm = false
    @Published var showSettings = false
    @Published var playingID: UUID?
    @Published var autoProcess: Bool { didSet { preferences.set(autoProcess, forKey: "autoProcess") } }
    @Published var proofreadingEnabled: Bool { didSet { preferences.set(proofreadingEnabled, forKey: "proofreadingEnabled") } }
    @Published private(set) var hasProofreadingKey = (try? ReadingKeychain.proofreading.load()) != nil
    func saveProofreadingKey(_ key: String) throws {
        try ReadingKeychain.proofreading.save(key)
        hasProofreadingKey = (try? ReadingKeychain.proofreading.load()) != nil
        if !hasProofreadingKey { proofreadingEnabled = false }
    }
    @Published var proofreadingID: UUID?
    @Published var recordingID: UUID?
    @Published var isStartingRecording = false
    @Published var recordingElapsed: TimeInterval = 0
    private var audioRecorder: AVAudioRecorder?
    private var recordingTimer: Timer?
    private let preferences: UserDefaults
    private let makePlayer: (URL) throws -> AVAudioPlayer
    private let correctTranscript: (String, String) async throws -> String
    private var player: AVAudioPlayer?
    private var loop: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private let offline: Bool
    init(library: ReadingLibrary, offline: Bool = false, preferences: UserDefaults = .standard,
         makePlayer: @escaping (URL) throws -> AVAudioPlayer = { try AVAudioPlayer(contentsOf: $0) },
         correctTranscript: @escaping (String, String) async throws -> String = { text, book in
             try await TranscriptPolisher().correct(text, bookTitle: book, apiKey: ReadingKeychain.proofreading.load())
         }) {
        self.library = library; self.offline = offline
        self.preferences = preferences; self.makePlayer = makePlayer
        self.correctTranscript = correctTranscript
        cloud = ReadingCloudSync(library: library, isMac: true)
        autoProcess = preferences.object(forKey: "autoProcess") as? Bool ?? true
        proofreadingEnabled = preferences.bool(forKey: "proofreadingEnabled") && (try? ReadingKeychain.proofreading.load()) != nil
        super.init()
        library.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        cloud.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        site.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
    }
    var visibleCaptures: [ReadingCapture] {
        library.captures.filter { capture in
            filter.includes(capture) && (query.isEmpty ||
                (capture.title + capture.transcript + (library.book(for: capture)?.title ?? "")).localizedCaseInsensitiveContains(query))
        }
    }
    var selection: ReadingCapture? { visibleCaptures.first { $0.id == selectedCapture } }
    var filterTitle: String {
        switch filter {
        case .all: return "全部记录"
        case .kind(let kind): return kind.title
        case .book(let id): return library.books.first { $0.id == id }?.title ?? "读书笔记"
        }
    }
    func selectKind(_ kind: CaptureKind) {
        guard recordingID == nil, !isStartingRecording else { return }
        do { try library.selectKind(kind) } catch { self.error = error.localizedDescription }
    }
    func startRecording() async {
        guard recordingID == nil, !isStartingRecording else { return }
        isStartingRecording = true; defer { isStartingRecording = false }
        let kind = library.recordingKind, book = library.snapshot.currentBookID
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            error = "请在系统设置 → 隐私与安全性 → 麦克风中允许归集录音。"; return
        }
        do {
            player?.stop(); playingID = nil
            let id = UUID()
            var capture = ReadingCapture(id: id, audioFile: id.uuidString + ".m4a", bookID: book, source: "Mac 录音", kind: kind)
            capture.state = .recording
            let recorder = try AVAudioRecorder(url: library.audioURL(for: capture), settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
            recorder.delegate = self
            guard recorder.prepareToRecord() else { throw LibraryError.message("录音没有准备好，请重试。") }
            try library.update(capture)
            guard recorder.record() else {
                capture.state = .failed; capture.error = "录音未能开始，请重新录制。"; try library.update(capture)
                throw LibraryError.message(capture.error)
            }
            audioRecorder = recorder; recordingID = id; recordingElapsed = 0; selectedCapture = id; filter = .kind(kind)
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.recordingElapsed = self?.audioRecorder?.currentTime ?? 0 }
            }
        } catch { self.error = error.localizedDescription }
    }
    func stopRecording(interrupted: Bool = false) {
        guard let id = recordingID else { return }
        let duration = audioRecorder?.currentTime ?? recordingElapsed
        recordingID = nil; recordingTimer?.invalidate(); recordingTimer = nil
        audioRecorder?.stop(); audioRecorder = nil
        do {
            guard var capture = library.captures.first(where: { $0.id == id }) else { return }
            capture.duration = duration; capture.state = .captured
            capture.error = interrupted ? "录音被中断，已保存录到的部分。" : ""
            try library.update(capture)
            Task { await tick() }
        } catch { self.error = "原录音已保留，但保存状态失败：\(error.localizedDescription)" }
    }
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let identifier = ObjectIdentifier(recorder)
        Task { @MainActor in
            guard let current = self.audioRecorder, ObjectIdentifier(current) == identifier else { return }
            self.stopRecording(interrupted: !flag)
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let identifier = ObjectIdentifier(recorder)
        Task { @MainActor in
            guard let current = self.audioRecorder, ObjectIdentifier(current) == identifier else { return }
            self.stopRecording(interrupted: true)
        }
    }
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
    func tick(forceProcessing: Bool = false) async {
        guard !isWorking else { return }; isWorking = true; defer { isWorking = false; activity = "" }
        let shouldProcess = autoProcess || forceProcessing
        // Existing local recordings can be transcribed while network requests are pending.
        async let network: Void = refreshNetwork()
        if shouldProcess { await processPending() }
        await network
        guard shouldProcess else { return }
        // Also handle recordings that arrived while the first batch was being transcribed.
        await processPending()
        await proofreadPending()
        await publishReady()
    }
    private func refreshNetwork() async {
        if !offline {
            await cloud.sync()
            guard site.started else { return }
            do {
                try await site.refreshBooks(in: library)
                site.connected = true; site.status = "已连接书房"
            } catch { site.connected = false; site.status = "书房暂未连接，联网后自动重试" }
        }
    }
    private func processPending() async {
        for id in library.captures.filter({ $0.state == .captured || ($0.state == .failed && ($0.retryAfter ?? .distantFuture) <= Date()) }).map(\.id) {
            await process(id)
        }
    }
    private func publishReady() async {
        if site.connected && site.publishEnabled {
            for capture in library.captures where capture.state == .ready && capture.canPublishToBooks && capture.publishedRevision < capture.revision {
                do {
                    activity = "正在归入书房"
                    let noteID = try await site.publish(capture, library: library)
                    try library.mutate { data in
                        if let i = data.captures.firstIndex(where: { $0.id == capture.id }) { data.captures[i].siteNoteID = noteID; data.captures[i].publishedRevision = capture.revision; data.captures[i].error = "" }
                    }
                } catch { self.error = "笔记已留在本机。归入书房时遇到问题，\(error.localizedDescription)"; break }
            }
        }
    }
    func process(_ id: UUID) async {
        guard var capture = library.captures.first(where: { $0.id == id }) else { return }
        do {
            capture.state = .transcribing; capture.error = ""; try library.update(capture)
            let text: String
            if capture.originalTranscript.isEmpty {
                text = try await speech.transcribe(library.audioURL(for: capture)) { [weak self] in self?.activity = $0 }
            } else { text = capture.originalTranscript }
            guard var latest = library.captures.first(where: { $0.id == id }) else { return }
            if let duration = try? await AVURLAsset(url: library.audioURL(for: latest)).load(.duration).seconds, duration.isFinite { latest.duration = duration }
            if latest.originalTranscript.isEmpty {
                latest.originalTranscript = text; latest.transcript = text
                let formatted = NoteFormatter.organize(text); latest.title = formatted.title; latest.body = formatted.body
                if proofreadingEnabled { latest.proofreading = ProofreadingRecord() }
            }
            latest.state = .ready; latest.retryAfter = nil; latest.error = ""
            try library.update(latest); try library.writeNoteArchive(latest)
        } catch {
            guard var latest = library.captures.first(where: { $0.id == id }) else { return }
            latest.state = .failed; latest.error = error.localizedDescription; latest.attempts += 1
            latest.retryAfter = latest.attempts < 4 ? Date().addingTimeInterval(min(3600, pow(2, Double(latest.attempts)) * 60)) : nil
            do { try library.update(latest) } catch { self.error = "无法保存状态：\(error.localizedDescription)" }
        }
    }
    func retry(_ id: UUID) async {
        guard !isWorking else { return }
        isWorking = true; defer { isWorking = false; activity = "" }
        do {
            try library.mutate { data in
                if let i = data.captures.firstIndex(where: { $0.id == id }) { data.captures[i].state = .captured; data.captures[i].attempts = 0; data.captures[i].retryAfter = nil }
            }
            await process(id)
            if proofreadingEnabled { await applyProofreading(id) }
            if autoProcess { await publishReady() }
        } catch { self.error = error.localizedDescription }
    }
    func importAudio(_ urls: [URL]) {
        let kind = library.recordingKind, book = library.snapshot.currentBookID
        Task {
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource(); defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let duration = try await AVURLAsset(url: url).load(.duration).seconds
                    let capture = try library.importAudio(from: url, bookID: book, duration: duration, kind: kind)
                    selectedCapture = capture.id; filter = .kind(kind)
                } catch { self.error = error.localizedDescription }
            }
            await tick()
        }
    }
    func saveEdit(id: UUID, title: String, body: String, bookID: UUID?, kind: CaptureKind? = nil) {
        do {
            guard var capture = library.captures.first(where: { $0.id == id }) else { return }
            let nextKind = kind ?? capture.recordingKind
            guard capture.siteNoteID == nil || nextKind == .reading else {
                throw LibraryError.message("这条记录已归入书房，暂时保留读书笔记类型，避免留下两份不同的归档。")
            }
            capture.title = title; capture.body = body; capture.transcript = body; capture.kind = nextKind
            capture.bookID = nextKind == .reading ? bookID : nil
            capture.revision += 1
            capture.editedAt = Date()
            // Manual edits are final until the user explicitly requests another correction.
            capture.proofreading = nil
            capture.state = .ready; capture.error = ""
            try library.update(capture); try library.writeNoteArchive(capture)
            Task { await tick() }
        } catch { self.error = error.localizedDescription }
    }
    private func proofreadPending() async {
        guard proofreadingEnabled else { return }
        let ids = library.captures.filter {
            $0.state == .ready && $0.editedAt == nil && $0.proofreading?.state == .pending &&
            ($0.proofreading?.retryAfter ?? .distantPast) <= Date()
        }.map(\.id)
        for id in ids {
            guard proofreadingEnabled else { break }
            await applyProofreading(id)
        }
    }
    func proofread(_ id: UUID) async {
        guard !isWorking, proofreadingEnabled else { return }
        isWorking = true; defer { isWorking = false; activity = "" }
        await applyProofreading(id)
        if autoProcess { await publishReady() }
    }
    private func applyProofreading(_ id: UUID) async {
        guard let before = library.captures.first(where: { $0.id == id }), before.state == .ready,
              !before.body.isEmpty else { return }
        proofreadingID = id; activity = "正在校对错字与标点"
        defer { proofreadingID = nil }
        do {
            let corrected = try await correctTranscript(before.body, before.recordingKind == .reading ? (library.book(for: before)?.title ?? "") : "")
            guard proofreadingEnabled, var latest = library.captures.first(where: { $0.id == id }),
                  latest.revision == before.revision, latest.body == before.body, latest.bookID == before.bookID,
                  latest.recordingKind == before.recordingKind else { return }
            let formatted = NoteFormatter.organize(corrected)
            let title = latest.editedAt == nil ? formatted.title : latest.title
            if latest.body != formatted.body || latest.title != title { latest.revision += 1 }
            latest.body = formatted.body; latest.transcript = corrected; latest.title = title
            latest.proofreading = ProofreadingRecord(state: .completed, model: TranscriptPolisher.model)
            try library.update(latest); try library.writeNoteArchive(latest)
        } catch {
            guard var latest = library.captures.first(where: { $0.id == id }), latest.revision == before.revision,
                  latest.body == before.body, latest.bookID == before.bookID else { return }
            var record = before.proofreading ?? ProofreadingRecord()
            record.attempts += 1; record.error = error.localizedDescription
            record.state = record.attempts < 3 ? .pending : .failed
            record.retryAfter = record.state == .pending ? Date().addingTimeInterval(pow(2, Double(record.attempts)) * 60) : nil
            latest.proofreading = record
            do { try library.update(latest) } catch { self.error = "无法保存校对状态：\(error.localizedDescription)" }
        }
    }
    func play(_ capture: ReadingCapture) {
        guard recordingID == nil, capture.state != .recording else { return }
        if playingID == capture.id { player?.stop(); playingID = nil; return }
        do {
            player?.stop(); playingID = nil
            let next = try makePlayer(library.audioURL(for: capture))
            next.delegate = self
            guard next.play() else { throw LibraryError.message("原录音暂时无法播放，请检查音频输出后重试。") }
            player = next; playingID = capture.id
        } catch { self.error = error.localizedDescription }
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identifier = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == identifier else { return }
            self.playingID = nil
            if !flag { self.error = "录音未能完整播放，原文件仍然保留。" }
        }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let identifier = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == identifier else { return }
            self.playingID = nil; self.error = "录音无法解码，请在 Finder 中检查原文件。"
        }
    }
    func reveal(_ capture: ReadingCapture) { NSWorkspace.shared.activateFileViewerSelecting([library.audioURL(for: capture)]) }
    func export(_ capture: ReadingCapture) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = capture.day + "-" + capture.recordingKind.title + ".md"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                var copy = capture; copy.audioFile = library.audioURL(for: capture).absoluteString
                try Data(NoteFormatter.markdown(capture: copy, book: library.book(for: capture)).utf8).write(to: url, options: .atomic)
            } catch { self.error = error.localizedDescription }
        }
    }
    func setLoginItem(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { self.error = error.localizedDescription }
        objectWillChange.send()
    }
}
