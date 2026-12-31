import Foundation

struct VitaIntakeBundle: Encodable {
    let schemaVersion = 1
    let batchID: String
    let receivedAt: String
    let sourceTitle: String
    let events: [VitaHealthEvent]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case batchID = "batch_id"
        case receivedAt = "received_at"
        case sourceTitle = "source_title"
        case events
    }
}

struct VitaHealthEvent: Encodable {
    let schemaVersion = 1
    let id: String
    let eventType: String
    let occurredAt: String
    let occurredAtPrecision: String?
    let sleepDateBasis: String?
    let recordedAt: String
    let source: VitaSource
    let deviceContext: VitaDeviceContext
    let facts: [VitaFact]
    let visibility: String
    let publicSummary: VitaPublicSummary
    let factCorrections: [VitaFactCorrection]?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id
        case eventType = "event_type"
        case occurredAt = "occurred_at"
        case occurredAtPrecision = "occurred_at_precision"
        case sleepDateBasis = "sleep_date_basis"
        case recordedAt = "recorded_at"
        case source
        case deviceContext = "device_context"
        case facts
        case visibility
        case publicSummary = "public_summary"
        case factCorrections = "fact_corrections"
    }

    init(
        id: String,
        eventType: String,
        occurredAt: String,
        occurredAtPrecision: String? = nil,
        sleepDateBasis: String? = nil,
        recordedAt: String,
        source: VitaSource,
        deviceContext: VitaDeviceContext,
        facts: [VitaFact],
        visibility: String = "publishable",
        publicSummary: VitaPublicSummary,
        factCorrections: [VitaFactCorrection]? = nil
    ) {
        self.id = id
        self.eventType = eventType
        self.occurredAt = occurredAt
        self.occurredAtPrecision = occurredAtPrecision
        self.sleepDateBasis = sleepDateBasis
        self.recordedAt = recordedAt
        self.source = source
        self.deviceContext = deviceContext
        self.facts = facts
        self.visibility = visibility
        self.publicSummary = publicSummary
        self.factCorrections = factCorrections
    }
}

struct VitaSource: Encodable {
    let kind = "device"
    let title: String
    let sourceRef: String

    enum CodingKeys: String, CodingKey {
        case kind, title
        case sourceRef = "source_ref"
    }
}

struct VitaDeviceContext: Encodable {
    let sourceDevice: String
    let sourceApp: String?
    let startTime: String
    let endTime: String
    let aggregationMethod: String
    let sampleCount: Int?

    enum CodingKeys: String, CodingKey {
        case sourceDevice = "source_device"
        case sourceApp = "source_app"
        case startTime = "start_time"
        case endTime = "end_time"
        case aggregationMethod = "aggregation_method"
        case sampleCount = "sample_count"
    }
}

enum VitaScalar: Encodable, Equatable {
    case number(Double)
    case text(String)
    case boolean(Bool)

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value): try container.encode(value)
        case .text(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        }
    }
}

struct VitaFact: Encodable, Equatable {
    let domain: String
    let name: String
    let metricID: String?
    let value: VitaScalar
    let unit: String?
    let status: String
    let publish: Bool

    enum CodingKeys: String, CodingKey {
        case domain, name, value, unit, status, publish
        case metricID = "metric_id"
    }

    init(domain: String, name: String, metricID: String? = nil, value: VitaScalar, unit: String? = nil, status: String = "context", publish: Bool) {
        self.domain = domain
        self.name = name
        self.metricID = metricID
        self.value = value
        self.unit = unit
        self.status = status
        self.publish = publish
    }
}

struct VitaFactCorrection: Encodable {
    let targetEventID: String
    let domain: String
    let name: String
    let operation = "retract"

    enum CodingKeys: String, CodingKey {
        case targetEventID = "target_event_id"
        case domain, name, operation
    }
}

struct VitaPublicSummary: Encodable {
    let title: String
    let summary: String
    let status = "recorded"
}

enum VitaIdentifier {
    static func sampleEvent(metric: String, uuid: UUID) -> String {
        "evt-hk-\(sanitize(metric))-\(uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
    }

    static func deletionEvent(metric: String, uuid: UUID) -> String {
        "evt-hk-delete-\(sanitize(metric))-\(uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
    }

    static func dailyEvent(metric: String, dateKey: String) -> String {
        "evt-hk-daily-\(sanitize(metric))-\(dateKey.replacingOccurrences(of: "-", with: ""))"
    }

    static func batchID(now: Date = Date(), uuid: UUID = UUID()) -> String {
        let timestamp = compactTimestamp(now)
        let suffix = uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        return "batch-hk-\(timestamp)-\(suffix)"
    }

    static func fileName(now: Date = Date(), sequence: Int = 1, uuid: UUID = UUID()) -> String {
        let timestamp = compactTimestamp(now)
        let suffix = uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8)
        return "vita-health-\(timestamp)-\(String(format: "%03d", sequence))-\(suffix).json"
    }

    private static func compactTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date).lowercased()
    }

    private static func sanitize(_ value: String) -> String {
        value.lowercased().map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "-"
        }.reduce(into: "") { result, character in
            if character != "-" || result.last != "-" { result.append(character) }
        }.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

enum VitaDate {
    static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func string(_ date: Date) -> String {
        iso8601.string(from: date)
    }

    static func dateKey(_ date: Date, calendar: Calendar = .shanghai) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

extension Calendar {
    static var shanghai: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return calendar
    }
}
