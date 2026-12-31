import Foundation

struct AreaRecord: Codable, Equatable, Identifiable {
    struct Entry: Codable, Equatable {
        let source: String
        let transportSHA256: String
        let fix: AreaFix
        let gridCenterWGS84: String
        // Omitted for v1 so its canonical JSON and existing checksum stay intact.
        let gridMeters: Int?
        let receivedAt: Date
    }
    let entry: Entry
    let sha256: String
    var id: String { entry.transportSHA256 }
    var fix: AreaFix { entry.fix }
    var receivedAt: Date { entry.receivedAt }

    init(id: String, fix: AreaFix, now: Date) throws {
        entry = Entry(source: fix.schema.source, transportSHA256: id, fix: fix,
                      gridCenterWGS84: fix.cell.center(in: fix.schema),
                      gridMeters: fix.schema == .kilometer ? nil : fix.schema.meters,
                      receivedAt: Date(timeIntervalSince1970: floor(now.timeIntervalSince1970)))
        sha256 = AreaWire.digest(try AreaWire.encode(entry))
    }

    static func checked(_ url: URL, now: Date) throws -> AreaRecord {
        let record = try AreaWire.decode(AreaRecord.self, from: AreaWire.read(url))
        guard AreaWire.validID(record.id), record.id + ".json" == url.lastPathComponent,
              record.fix.valid(now: now), record.fix.localDay == url.deletingLastPathComponent().lastPathComponent,
              try AreaRecord(id: record.id, fix: record.fix, now: record.receivedAt) == record else {
            throw ParcelIssue.conflict
        }
        return record
    }
}

struct AreaArchive {
    let base: URL

    private func privateFolder(_ url: URL, create: Bool = false) throws -> URL {
        _ = try Storage.directory(url, create: create)
        let attributes = try Storage.fm.attributesOfItem(atPath: url.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else { throw ParcelIssue.unavailable }
        return url
    }

    func directory(create: Bool = false) throws -> URL? {
        let archive = try Storage.directory(try Storage.directory(base).appendingPathComponent("Archive"))
        let root = archive.appendingPathComponent("locations")
        if !create && !Storage.fm.fileExists(atPath: root.path) { return nil }
        return try privateFolder(root, create: create)
    }

    func store(id: String, fix: AreaFix, now: Date) throws -> AreaRecord {
        guard AreaWire.validID(id), fix.valid(now: now), let root = try directory(create: true)
        else { throw ParcelIssue.invalid }
        let day = try privateFolder(root.appendingPathComponent(fix.localDay), create: true)
        let path = day.appendingPathComponent(id + ".json")
        if !Storage.fm.fileExists(atPath: path.path) {
            let stage = day.appendingPathComponent(".pending-" + UUID().uuidString)
            defer { try? Storage.fm.removeItem(at: stage) }
            let record = try AreaRecord(id: id, fix: fix, now: now)
            try Storage.write(AreaWire.encode(record), stage)
            try Storage.fm.moveItem(at: stage, to: path)
        }
        let local = try AreaRecord.checked(path, now: now)
        guard local.id == id, local.fix == fix else { throw ParcelIssue.conflict }
        return local
    }

    private static func isDay(_ name: String) -> Bool {
        name.utf8.count == 10 && name.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil
    }

    func days() throws -> [String] {
        guard let folder = try directory() else { return [] }
        return try Storage.fm.contentsOfDirectory(atPath: folder.path).filter(Self.isDay).sorted(by: >)
    }

    func records(on day: String, now: Date = Date()) throws -> [AreaRecord] {
        guard Self.isDay(day), let folder = try directory() else { throw ParcelIssue.invalid }
        let directory = try privateFolder(folder.appendingPathComponent(day))
        return try Storage.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .map { try AreaRecord.checked($0, now: now) }
            .sorted { $0.fix.sampledAt > $1.fix.sampledAt }
    }

    // Travel across the date line can put the newest reading under yesterday.
    func latest() throws -> AreaRecord? {
        var latest: AreaRecord?
        for day in try days().prefix(3) {
            if let row = try records(on: day).first, latest == nil || row.fix.sampledAt > latest!.fix.sampledAt {
                latest = row
            }
        }
        return latest
    }
}

struct AreaReceiver {
    let archive: AreaArchive
    let cloud: URL
    let secret: Parcel.RecipientIdentity

    init(_ receiver: Receiver) {
        archive = AreaArchive(base: receiver.base)
        cloud = receiver.cloud.deletingLastPathComponent().appendingPathComponent(AreaWire.channel)
        secret = receiver.secret
    }

    @discardableResult
    func accept(_ source: URL, now: Date = Date()) throws -> AreaRecord {
        let id = source.deletingPathExtension().lastPathComponent
        guard source.pathExtension == "area", AreaWire.validID(id) else { throw ParcelIssue.invalid }
        let (fix, key) = try AreaWire.open(AreaWire.read(source), id: id, secret: secret, now: now)
        let record = try archive.store(id: id, fix: fix, now: now)
        let receipt = cloud.appendingPathComponent(id + ".ack")
        let ack = AreaWire.Ack(id: id, at: record.receivedAt, key: key)
        try Storage.write(AreaWire.encode(ack), receipt)
        let saved = try AreaWire.decode(AreaWire.Ack.self, from: AreaWire.read(receipt))
        guard saved.matches(id: id, key: key), saved.receivedAt == record.receivedAt else { throw ParcelIssue.conflict }
        return record
    }

    struct Result {
        var latest: AreaRecord?
        var waiting = 0
        var failed = 0
    }

    func receive() throws -> Result {
        var result = Result()
        _ = try Storage.directory(cloud.deletingLastPathComponent())
        guard Storage.fm.fileExists(atPath: cloud.path) else { return result }
        let entries = try Storage.fm.contentsOfDirectory(at: Storage.directory(cloud), includingPropertiesForKeys: nil)
        for entry in entries where entry.pathExtension == "area" || entry.lastPathComponent.hasSuffix(".area.icloud") {
            try Task.checkCancellation()
            do {
                let attrs = try entry.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                if entry.pathExtension == "icloud" || (attrs.isUbiquitousItem == true && attrs.ubiquitousItemDownloadingStatus == .notDownloaded) {
                    try Storage.fm.startDownloadingUbiquitousItem(at: entry)
                    result.waiting += 1
                    continue
                }
                var error: NSError?
                var issue: Error?
                NSFileCoordinator().coordinate(writingItemAt: entry, options: .forDeleting, error: &error) { path in
                    do {
                        let record = try accept(path)
                        if result.latest == nil || record.fix.sampledAt > result.latest!.fix.sampledAt { result.latest = record }
                        // Discard only the transport copy, after verifying both the archive and its signed receipt.
                        try Storage.fm.removeItem(at: path)
                    } catch { issue = error }
                }
                if error != nil || issue != nil { result.failed += 1 }
            } catch { result.failed += 1 }
        }
        return result
    }
}
