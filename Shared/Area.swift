import Foundation
import CryptoKit

/// The encrypted schema fixes the dimensions and centre format of each record.
enum AreaGrid: Int, Codable {
    case kilometer = 1
    case halfKilometer = 2
    case hundredMeters = 3

    static let current = AreaGrid.hundredMeters
    var meters: Int {
        switch self {
        case .kilometer: return 1000
        case .halfKilometer: return 500
        case .hundredMeters: return 100
        }
    }
    var label: String { self == .kilometer ? "1 公里" : "\(meters) 米" }
    var source: String {
        switch self {
        case .kilometer: return "StewardSync.iPhone.grid-km.v1"
        case .halfKilometer: return "StewardSync.iPhone.grid-500m.v2"
        case .hundredMeters: return "StewardSync.iPhone.grid-100m.v3"
        }
    }

    // Half of the mean Earth circumference in units of this cell's width.
    var rows: Int { 20_015_000 / meters }
    func columns(_ row: Int) -> Int {
        let angle = ((Double(row) + 0.5) / Double(rows) - 0.5) * .pi
        return max(1, Int((2 * Double(rows) * cos(angle)).rounded()))
    }
}

/// The only persisted spatial identifier is a cell. No coordinate, route, altitude,
/// motion, device identifier or place name from Core Location crosses this boundary.
struct AreaCell: Codable, Equatable {
    let row: Int
    let column: Int

    init?(latitude: Double, longitude: Double, grid: AreaGrid = .current) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        row = min(grid.rows - 1, Int((latitude + 90) / 180 * Double(grid.rows)))
        let width = grid.columns(row)
        column = longitude == 180 ? 0 : min(width - 1, Int((longitude + 180) / 360 * Double(width)))
    }

    func valid(in grid: AreaGrid) -> Bool {
        (0..<grid.rows).contains(row) && (0..<grid.columns(row)).contains(column)
    }

    /// Reconstruct the rounded centre from the version that produced the cell.
    func center(in grid: AreaGrid) -> String {
        guard valid(in: grid) else { return "无效网格" }
        let lat = (Double(row) + 0.5) * 180 / Double(grid.rows) - 90
        let lon = (Double(column) + 0.5) * 360 / Double(grid.columns(row)) - 180
        // Three decimals can collapse adjacent 100 m cells. Keep legacy checksum bytes intact.
        let format = grid == .hundredMeters ? "%.4f°, %.4f°" : "%.3f°, %.3f°"
        return String(format: format, locale: Locale(identifier: "en_US_POSIX"), lat, lon)
    }
}

struct AreaFix: Codable, Equatable {
    static let interval: TimeInterval = 600
    let schema: AreaGrid
    let sampledAt: Date
    let utcOffsetMinutes: Int
    let cell: AreaCell
    let uncertainty: Uncertainty

    enum Uncertainty: String, Codable {
        case m100, m500, km1, km3, km10, wider

        var upperBound: Double {
            switch self {
            case .m100: return 100
            case .m500: return 500
            case .km1: return 1000
            case .km3: return 3000
            case .km10: return 10000
            case .wider: return .infinity
            }
        }

        func label(for grid: AreaGrid) -> String {
            switch self {
            case .m100: return "约 100 米内"
            case .m500: return grid == .hundredMeters ? "100–500 米" : "约 500 米内"
            case .km1: return grid == .kilometer ? "约 1 公里内" : "500–1,000 米"
            case .km3: return "约 1–3 公里"
            case .km10: return "约 3–10 公里"
            case .wider: return "超过 10 公里"
            }
        }
    }

    static func due(now: Date, previous: Date?) -> Bool {
        guard let previous else { return true }
        return now.timeIntervalSince(previous) >= interval
    }

    init?(latitude: Double, longitude: Double, accuracy: Double, at: Date, now: Date,
          enabledSince: Date, previous: Date?, zone: TimeZone = .current) {
        let seconds = at.timeIntervalSince1970.rounded(.down)
        guard seconds.isFinite, accuracy.isFinite, accuracy >= 0,
              at >= enabledSince, now.timeIntervalSince(at) >= -5,
              now.timeIntervalSince(at) <= 180,
              let cell = AreaCell(latitude: latitude, longitude: longitude) else { return nil }
        let stamp = Date(timeIntervalSince1970: seconds)
        guard Self.due(now: stamp, previous: previous) else { return nil }
        schema = .current
        sampledAt = stamp
        utcOffsetMinutes = zone.secondsFromGMT(for: stamp) / 60
        self.cell = cell
        switch max(accuracy, Double(schema.meters)) {
        case ...100: uncertainty = .m100
        case ...500: uncertainty = .m500
        case ...1000: uncertainty = .km1
        case ...3000: uncertainty = .km3
        case ...10000: uncertainty = .km10
        default: uncertainty = .wider
        }
        guard valid(now: now) else { return nil }
    }

    func valid(now: Date) -> Bool {
        cell.valid(in: schema) && uncertainty.upperBound >= Double(schema.meters)
            && (-720...840).contains(utcOffsetMinutes)
            && sampledAt.timeIntervalSince1970 >= 1_577_836_800
            && sampledAt <= now.addingTimeInterval(300)
    }

    var localDay: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: min(max(utcOffsetMinutes, -720), 840) * 60)!
        let parts = calendar.dateComponents([.year, .month, .day], from: sampledAt)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
}

/// A separate encrypted namespace avoids treating an ordinary share as a location.
/// The ciphertext digest is the stable transport name. Only the phone's pending
/// copy and the receiver can derive a valid, time-bound acknowledgement.
enum AreaWire {
    static let channel = "StewardAreas"
    static let limit = 4096

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let result = try decoder.decode(type, from: data)
        // Reject unknown/duplicate fields, including any accidental raw coordinates.
        guard try encode(result) == data else { throw ParcelIssue.invalid }
        return result
    }

    static func read(_ url: URL) throws -> Data {
        try Storage.regular(url)
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...limit).contains(size)
        else { throw ParcelIssue.invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count == size else { throw ParcelIssue.invalid }
        return data
    }

    static func digest(_ data: Data) -> String { Storage.hex(SHA256.hash(data: data)) }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func keys(_ secret: Parcel.RecipientIdentity, _ other: Parcel.Public) throws -> (SymmetricKey, Data) {
        let shared = try secret.sharedSecretFromKeyAgreement(with: other)
        func key(_ scope: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("StewardAreas/1".utf8),
                                          sharedInfo: Data(scope.utf8), outputByteCount: 32)
        }
        return (key("cell"), key("receipt").withUnsafeBytes { Data($0) })
    }

    struct Pending: Codable {
        let sealed: Data
        let receiptKey: Data
        let sampledAt: Date
        var id: String { AreaWire.digest(sealed) }
    }

    static func seal(_ fix: AreaFix, to recipient: Parcel.Public) throws -> Pending {
        let sender = Parcel.RecipientIdentity()
        let (key, receipt) = try keys(sender, recipient)
        guard let sealed = try AES.GCM.seal(encode(fix), using: key).combined else { throw ParcelIssue.invalid }
        return Pending(sealed: sender.publicKey.rawRepresentation + sealed, receiptKey: receipt, sampledAt: fix.sampledAt)
    }

    static func open(_ data: Data, id: String, secret: Parcel.RecipientIdentity, now: Date) throws -> (AreaFix, Data) {
        guard (61...limit).contains(data.count), digest(data) == id else { throw ParcelIssue.invalid }
        let (key, receipt) = try keys(secret, Parcel.Public(rawRepresentation: data.prefix(32)))
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(32)), using: key)
        let fix = try decode(AreaFix.self, from: clear)
        guard fix.valid(now: now) else { throw ParcelIssue.invalid }
        return (fix, receipt)
    }

    struct Ack: Codable {
        let receivedAt: Date
        let proof: Data

        init(id: String, at: Date, key: Data) {
            receivedAt = at
            proof = Data(HMAC<SHA256>.authenticationCode(for: Self.message(id, at), using: SymmetricKey(data: key)))
        }

        private static func message(_ id: String, _ at: Date) -> Data {
            Data("\(id)/\(Int64(at.timeIntervalSince1970.rounded(.down)))".utf8)
        }

        func matches(id: String, key: Data) -> Bool {
            HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Self.message(id, receivedAt),
                                                   using: SymmetricKey(data: key))
        }
    }
}
