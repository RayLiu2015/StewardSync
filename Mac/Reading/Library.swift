import Foundation
import Combine

struct ReadingBook: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID
    var title: String
    var author: String
    var siteID: Int?
    init(id: UUID = UUID(), title: String, author: String = "", siteID: Int? = nil) {
        self.id = id; self.title = title; self.author = author; self.siteID = siteID
    }
}

enum CaptureState: String, Codable, Sendable { case recording, captured, transcribing, ready, failed }

enum CaptureKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case idea, diary, reading
    var id: String { rawValue }
    var title: String {
        switch self { case .idea: return "随手想法"; case .diary: return "日记"; case .reading: return "读书笔记" }
    }
    var symbol: String {
        switch self { case .idea: return "lightbulb"; case .diary: return "sun.max"; case .reading: return "book.closed" }
    }
    var archiveFolder: String {
        switch self { case .idea: return "Ideas"; case .diary: return "Diary"; case .reading: return "Inbox" }
    }
}

struct ReadingCapture: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var createdAt: Date
    var duration: Double
    var audioFile: String
    var bookID: UUID?
    var source: String
    var state: CaptureState = .captured
    var originalTranscript: String = ""
    var transcript: String = ""
    var title: String = ""
    var body: String = ""
    var error: String = ""
    var uploadedAt: Date?
    var siteNoteID: Int?
    var revision: Int = 1
    var publishedRevision: Int = 0
    var attempts: Int = 0
    var retryAfter: Date?
    var proofreading: ProofreadingRecord?
    var editedAt: Date?
    // Absent in older libraries and CloudKit records: preserve their reading classification.
    var kind: CaptureKind?
    var recordingKind: CaptureKind { kind ?? .reading }
    var canPublishToBooks: Bool { recordingKind == .reading && bookID != nil }
    var archiveFolder: String { recordingKind == .reading ? (bookID?.uuidString ?? "Inbox") : recordingKind.archiveFolder }
    init(id: UUID = UUID(), createdAt: Date = Date(), duration: Double = 0, audioFile: String, bookID: UUID? = nil, source: String, kind: CaptureKind = .reading) {
        self.id = id; self.createdAt = createdAt; self.duration = duration
        self.audioFile = audioFile; self.bookID = kind == .reading ? bookID : nil; self.source = source; self.kind = kind
    }
    var displayTitle: String { title.isEmpty ? "一段读书想法" : title }
    var day: String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai"); formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: createdAt)
    }
}

struct LibrarySnapshot: Codable, Sendable {
    var version = 1
    var books: [ReadingBook] = []
    var captures: [ReadingCapture] = []
    var currentBookID: UUID?
    var cloudToken: Data?
    var cloudAccount: String?
    var recordingKind: CaptureKind?
}

enum LibraryError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

enum NoteFormatter {
    static func organize(_ transcript: String) -> (title: String, body: String) {
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = cleaned.components(separatedBy: CharacterSet(charactersIn: "。！？\n")).first ?? cleaned
        let title = first.count > 28 ? String(first.prefix(28)) + "…" : first
        // Keep every word. Paragraphing is mechanical, never a generated interpretation.
        let body = cleaned.replacingOccurrences(of: "\r\n", with: "\n")
        return (title.isEmpty ? "一段读书想法" : title, body)
    }
    static func markdown(capture: ReadingCapture, book: ReadingBook?) -> String {
        let classification = capture.recordingKind == .reading ? "书籍：\(book?.title ?? "待归类")" : "类型：\(capture.recordingKind.title)"
        return "# \(capture.displayTitle)\n\n\(classification)\n日期：\(capture.day)\n来源：\(capture.source)\n\n## \(capture.recordingKind.title)\n\n\(capture.body)\n\n## 转写原文\n\n\(capture.originalTranscript)\n\n[原录音](\(capture.audioFile))\n\n<!-- stewardsync-capture:\(capture.id.uuidString) -->\n"
    }
    static func html(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .components(separatedBy: "\n").map { "<p>\($0)</p>" }.joined()
    }
}

@MainActor final class ReadingLibrary: ObservableObject {
    @Published private(set) var snapshot: LibrarySnapshot
    let root: URL
    var books: [ReadingBook] { snapshot.books }
    var captures: [ReadingCapture] { snapshot.captures.sorted { $0.createdAt > $1.createdAt } }
    var currentBook: ReadingBook? { books.first { $0.id == snapshot.currentBookID } }
    var recordingKind: CaptureKind { snapshot.recordingKind ?? .reading }
    func contextLabel(for capture: ReadingCapture) -> String {
        capture.recordingKind == .reading ? (book(for: capture)?.title ?? "读书笔记 · 待归类") : capture.recordingKind.title
    }
    var recordingLabel: String { recordingKind == .reading ? (currentBook?.title ?? "读书笔记 · 稍后选书") : recordingKind.title }
    var audioDirectory: URL { root.appendingPathComponent("Audio", isDirectory: true) }
    private var manifest: URL { root.appendingPathComponent("library.json") }
    init(root: URL? = nil) throws {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StewardSyncOpen/Reading", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        let url = self.root.appendingPathComponent("library.json")
        if FileManager.default.fileExists(atPath: url.path) {
            snapshot = try JSONDecoder().decode(LibrarySnapshot.self, from: Data(contentsOf: url))
            guard snapshot.version == 1 else { throw LibraryError.message("资料来自较新的版本，请更新栖集。") }
        } else { snapshot = LibrarySnapshot(); snapshot.recordingKind = .idea }
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        // A terminated transcription is safe to retry; a recording remains available for recovery.
        for i in snapshot.captures.indices {
            if snapshot.captures[i].state == .transcribing { snapshot.captures[i].state = .captured }
            if snapshot.captures[i].state == .recording {
                snapshot.captures[i].state = .captured
                snapshot.captures[i].error = "上次录音意外中断，已保留现有音频。"
            }
        }
        try commit(snapshot)
    }
    func audioURL(for capture: ReadingCapture) -> URL { audioDirectory.appendingPathComponent(capture.audioFile) }
    func book(for capture: ReadingCapture) -> ReadingBook? { books.first { $0.id == capture.bookID } }
    func mutate(_ change: (inout LibrarySnapshot) throws -> Void) throws {
        var next = snapshot; try change(&next); try commit(next)
    }
    func update(_ capture: ReadingCapture) throws {
        try mutate { data in
            if let i = data.captures.firstIndex(where: { $0.id == capture.id }) { data.captures[i] = capture }
            else { data.captures.append(capture) }
        }
    }
    @discardableResult func addBook(_ title: String, author: String = "", siteID: Int? = nil) throws -> ReadingBook {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 200 else { throw LibraryError.message("请填写 1—200 字的书名。") }
        if let found = books.first(where: { $0.title == clean }) { return found }
        let book = ReadingBook(title: clean, author: author, siteID: siteID)
        try mutate { $0.books.append(book); if $0.currentBookID == nil { $0.currentBookID = book.id } }
        return book
    }
    func selectBook(_ id: UUID?) throws { try mutate { $0.currentBookID = id } }
    func selectKind(_ kind: CaptureKind) throws { try mutate { $0.recordingKind = kind } }
    func importAudio(from source: URL, bookID: UUID?, duration: Double = 0, kind: CaptureKind = .reading) throws -> ReadingCapture {
        let id = UUID()
        let file = id.uuidString + "." + (source.pathExtension.isEmpty ? "m4a" : source.pathExtension.lowercased())
        let target = audioDirectory.appendingPathComponent(file)
        try FileManager.default.copyItem(at: source, to: target)
        let capture = ReadingCapture(id: id, duration: duration, audioFile: file, bookID: bookID, source: "Mac 导入", kind: kind)
        try update(capture)
        return capture
    }
    func acceptRemote(_ capture: ReadingCapture, asset: URL) throws {
        if snapshot.captures.contains(where: { $0.id == capture.id }) { return }
        guard capture.audioFile == URL(fileURLWithPath: capture.audioFile).lastPathComponent,
              capture.audioFile.hasPrefix(capture.id.uuidString) else { throw LibraryError.message("录音文件名不合法。") }
        let target = audioURL(for: capture)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: asset, to: target) }
        guard (try Data(contentsOf: target)).count > 0 else { throw LibraryError.message("收到的录音还不完整。") }
        var local = capture; local.state = .captured; local.uploadedAt = Date()
        try update(local)
    }
    func writeNoteArchive(_ capture: ReadingCapture) throws {
        let folder = root.appendingPathComponent("Notes", isDirectory: true).appendingPathComponent(capture.archiveFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var exported = capture; exported.audioFile = "../../Audio/" + capture.audioFile
        let text = NoteFormatter.markdown(capture: exported, book: book(for: capture))
        try Data(text.utf8).write(to: folder.appendingPathComponent(capture.id.uuidString + ".md"), options: .atomic)
        // Reclassification moves this capture's archive, without leaving a stale diary/book copy.
        let notes = root.appendingPathComponent("Notes", isDirectory: true)
        for sibling in try FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: [.isDirectoryKey]) where sibling.standardizedFileURL.path != folder.standardizedFileURL.path {
            let old = sibling.appendingPathComponent(capture.id.uuidString + ".md")
            if FileManager.default.fileExists(atPath: old.path) { try FileManager.default.removeItem(at: old) }
        }
    }
    private func commit(_ value: LibrarySnapshot) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(value)
        // Atomic replacement prevents half-written manifests. A decode failure never resets the library.
        try bytes.write(to: manifest, options: .atomic)
        snapshot = value
    }
}
