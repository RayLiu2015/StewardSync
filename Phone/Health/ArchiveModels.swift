import Foundation

enum ArchiveChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case photo, camera, file, share, health, calendar, reminder, manual
    var id: String { rawValue }
    var title: String {
        switch self {
        case .photo: "相册"
        case .camera: "拍照"
        case .file: "文件导入"
        case .share: "系统分享"
        case .health: "Apple 健康"
        case .calendar: "日历"
        case .reminder: "提醒事项"
        case .manual: "本人记录"
        }
    }
    var isConnected: Bool { [.health, .calendar, .reminder].contains(self) }
}

enum ArchiveCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case examination, lab, imaging, visit, prescription, discharge, diet, sleep, exercise, measurement, symptom, plan, profile, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .examination: "体检报告"
        case .lab: "化验报告"
        case .imaging: "影像报告"
        case .visit: "门诊与医嘱"
        case .prescription: "处方"
        case .discharge: "出院资料"
        case .diet: "饮食"
        case .sleep: "睡眠"
        case .exercise: "运动"
        case .measurement: "身体测量"
        case .symptom: "身体感受"
        case .plan: "日程与待办"
        case .profile: "健康背景"
        case .other: "待整理"
        }
    }
    var symbol: String {
        switch self {
        case .examination, .lab, .imaging: "doc.text.magnifyingglass"
        case .visit, .prescription, .discharge: "cross.case"
        case .diet: "fork.knife"
        case .sleep: "moon.zzz"
        case .exercise: "figure.walk"
        case .measurement: "waveform.path.ecg"
        case .symptom: "heart.text.square"
        case .plan: "calendar"
        case .profile: "person.text.rectangle"
        case .other: "tray"
        }
    }
    var isMedical: Bool { [.examination, .lab, .imaging, .visit, .prescription, .discharge].contains(self) }
}

struct ArchiveFact: Codable, Equatable, Identifiable, Sendable {
    var id: String { name + "|" + (unit ?? "") }
    var name: String
    var value: String
    var unit: String?
    var referenceRange: String?
    var evidence: String
}

struct ImageClassification: Codable, Equatable, Sendable {
    var title: String
    var categories: [ArchiveCategory]
    var occurredOn: String?
    var institution: String?
    var documentNumber: String?
    var summary: String
    var facts: [ArchiveFact]
    var uncertainties: [String]
    var confidence: Double

    func validated(ocr: String) throws -> Self {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 160, !categories.isEmpty, categories.count <= 5,
              confidence.isFinite, (0...1).contains(confidence), facts.count <= 150,
              Set(facts.map(\.id)).count == facts.count else { throw ArchiveError.invalidModelResult }
        var result = self
        if let day = occurredOn, !ArchiveDate.isValidDay(day) {
            result.occurredOn = nil
            result.uncertainties.append("资料日期无法确认")
        }
        // Group only when an explicit document number is also present in local OCR.
        if let number = documentNumber, number.count < 6 || !ocr.contains(number) {
            result.documentNumber = nil
        }
        if confidence < 0.8 {
            result.categories = [.other]
            result.uncertainties.append("分类需要确认")
        }
        return result
    }
}

struct ArchiveRevision: Codable, Identifiable, Sendable {
    var id = UUID()
    var at: Date
    var reason: String
    var title: String
    var categories: [ArchiveCategory]
    var occurredOn: String?
    var text: String
    var facts: [ArchiveFact]
    var verified: Bool
    var verificationBasis: VerificationBasis?
    var sourceDeleted: Bool
    var rawBlob: String?
    var classification: ImageClassification?
}

struct ArchiveRecord: Codable, Identifiable, Sendable {
    var id: UUID = UUID()
    var channel: ArchiveChannel
    var sourceID: String
    var sourceName: String
    var title: String
    var categories: [ArchiveCategory]
    var occurredAt: Date?
    var occurredOn: String?
    var timeZoneIdentifier: String
    var importedAt: Date
    var updatedAt: Date
    var sourceModifiedAt: Date?
    var originalBlob: String?
    var mimeType: String?
    var text: String
    var facts: [ArchiveFact] = []
    var classification: ImageClassification?
    var verified = false
    // A migrated self-report keeps its provenance; import is not a new user review.
    var verificationBasis: VerificationBasis?
    var sourceDeleted = false
    var evidenceRole: ArchiveEvidenceRole?
    var batchID: UUID?
    var groupID: String?
    var revisions: [ArchiveRevision] = []
    var intakeOccurrences: [IntakeOccurrence]?
    var planningAssessment: PlanningAssessment?
    var planningSchedule: ArchivePlanningSchedule?

    var category: ArchiveCategory { categories.first ?? .other }
    var needsReview: Bool { !verified && !isSystemPlan && !sourceDeleted && evidenceRole != .historicalAdvice }
    var supportsAIExtraction: Bool {
        guard originalBlob != nil, evidenceRole != .historicalAdvice,
              !channel.isConnected, channel != .manual, let mimeType else { return false }
        return mimeType.hasPrefix("image/") || mimeType == "application/pdf" || mimeType == "text/plain"
    }
    var isPlan: Bool { channel == .calendar || channel == .reminder || category == .plan }
    var displayDate: String {
        if let occurredOn { return occurredOn }
        if let occurredAt { return occurredAt.formatted(date: .abbreviated, time: .shortened) }
        return "发生日期待确认"
    }
    var evidenceStatus: String {
        if sourceDeleted { return "来源已删除 · 历史记录" }
        if evidenceRole == .historicalAdvice { return "历史建议 · 不代表事实或实际执行" }
        if isPlan { return "计划或反馈 · 不代表实际执行" }
        if verified {
            if channel == .health { return "设备记录" }
            if verificationBasis == .priorUserStatement { return "既有本人自述 · 保留原日期" }
            return "本人已核对"
        }
        if classification == nil && !facts.isEmpty { return "已录入内容 · 待核对" }
        return classification == nil ? "已保存原件 · 待整理" : "AI 已整理 · 内容待核对"
    }
    mutating func checkpoint(_ reason: String, at: Date = Date()) {
        revisions.append(ArchiveRevision(at: at, reason: reason, title: title, categories: categories,
                                        occurredOn: occurredOn, text: text, facts: facts, verified: verified,
                                        verificationBasis: verificationBasis, sourceDeleted: sourceDeleted,
                                        rawBlob: originalBlob, classification: classification))
        updatedAt = at
    }
}

enum VerificationBasis: String, Codable, Sendable {
    case priorUserStatement
}

enum ArchiveEvidenceRole: String, Codable, Sendable {
    case historicalAdvice
}

struct IntakeOccurrence: Codable, Identifiable, Sendable {
    var id = UUID()
    var channel: ArchiveChannel
    var at: Date
}

enum AdviceArea: String, Codable, CaseIterable, Identifiable, Sendable {
    case medical, lifestyle, exercise
    var id: String { rawValue }
    var title: String {
        switch self { case .medical: "检查与就医"; case .lifestyle: "作息与饮食"; case .exercise: "运动" }
    }
}

struct AdviceItem: Codable, Identifiable, Sendable {
    var id = UUID()
    var area: AdviceArea
    var title: String
    var reason: String
    var action: String
    var lighterOption: String
    var reviewWhen: String
    var stopWhen: String
    var evidenceIDs: [String]
    var referenceIDs: [String]
    enum CodingKeys: String, CodingKey { case area, title, reason, action, lighterOption, reviewWhen, stopWhen, evidenceIDs, referenceIDs }
}

struct AdviceResponse: Codable, Sendable {
    var summary: String
    var uncertainties: [String]
    var items: [AdviceItem]
}

struct AdviceReport: Codable, Identifiable, Sendable {
    var id = UUID()
    var createdAt: Date
    var archiveRevision: Int
    var recordIDs: [UUID]
    var model: String
    var response: AdviceResponse
    var contextFingerprint: String?
    var selectionSummary: String?
    var reviewedRecordCount: Int?
}

struct ArchiveState: Codable, Sendable {
    var schemaVersion = 1
    var revision = 0
    var records: [ArchiveRecord] = []
    var suppressedSourceIDs: Set<String> = []
    var healthAnchors: [String: Data] = [:]
    var syncDates: [String: Date] = [:]
    var advice: [AdviceReport] = []
}

struct ArchiveBackup: Codable {
    var format = "vita-native-backup-v1"
    var state: ArchiveState
    var originals: [String: Data]
}

enum ArchiveDate {
    static func isValidDay(_ text: String) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard text.count == 10, let date = formatter.date(from: text) else { return false }
        return formatter.string(from: date) == text
    }
}

enum ArchiveError: LocalizedError {
    case invalidModelResult, unsupportedFile, oversizedFile, missingRecord, corruptedArchive, missingKey, consentRequired, requestFailed(Int), unfinishedResponse, changedDuringAnalysis, noAdviceEvidence
    var errorDescription: String? {
        switch self {
        case .invalidModelResult: "模型返回的内容不符合资料格式，原件已保留，可以重试。"
        case .unsupportedFile: "请选择图片、PDF 或纯文本文件。"
        case .oversizedFile: "单份资料过大，请拆成较小的文件后导入。"
        case .missingRecord: "这份资料已删除或暂不可用。"
        case .corruptedArchive: "本地档案暂时无法读取，已停止写入以保护原有资料。"
        case .missingKey: "请先在连接页面设置 DeepSeek API 密钥。"
        case .consentRequired: "请先在连接页面确认云端分析的数据范围。"
        case .requestFailed(let code): "DeepSeek 请求未完成（\(code)），资料仍保存在本机，可稍后重试。"
        case .unfinishedResponse: "模型回复未完整返回，未写入识别结果，请重试。"
        case .changedDuringAnalysis: "分析期间资料发生变化，请基于最新资料重新生成。"
        case .noAdviceEvidence: "还没有可用于建议的资料。已识别报告完成核对后，会自动纳入分析。"
        }
    }
}
