import Foundation
import CloudKit
import Combine

@MainActor final class ReadingCloudSync: ObservableObject {
    @Published var status = "等待 iCloud"
    @Published var isSyncing = false
    @Published var lastSync: Date?
    private let library: ReadingLibrary
    private let containerID = Bundle.main.object(forInfoDictionaryKey: "ReadingContainer") as? String ?? ""
    private lazy var container = CKContainer(identifier: containerID)
    private let zoneID = CKRecordZone.ID(zoneName: "ReadingCapture")
    private var database: CKDatabase { container.privateCloudDatabase }
    private let isMac: Bool
    init(library: ReadingLibrary, isMac: Bool) { self.library = library; self.isMac = isMac }

    func sync() async {
        guard !isSyncing else { return }
        guard containerID.hasPrefix("iCloud.") else {
            status = "本地模式"; return
        }
        isSyncing = true; defer { isSyncing = false }
        do {
            guard try await container.accountStatus() == .available else {
                throw LibraryError.message("请在系统设置登录 iCloud，录音仍保存在这台设备。")
            }
            let account = try await container.userRecordID().recordName
            if let previous = library.snapshot.cloudAccount, previous != account {
                throw LibraryError.message("iCloud 账户已改变。为避免把旧录音传到另一个账户，已暂停同步。")
            }
            try library.mutate { $0.cloudAccount = account }
            status = "正在同步"
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            if isMac { try await syncCatalog() }
            var token = try library.snapshot.cloudToken.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
            do { try await receive(since: token) }
            catch let error as CKError where error.code == .changeTokenExpired {
                token = nil; try await receive(since: nil)
            }
            for capture in library.captures where capture.uploadedAt == nil && capture.state != .recording {
                try await upload(capture)
            }
            lastSync = Date(); status = "已同步"
        } catch { status = friendly(error) }
    }

    private func upload(_ capture: ReadingCapture) async throws {
        let url = library.audioURL(for: capture)
        guard FileManager.default.fileExists(atPath: url.path) else { throw LibraryError.message("原录音暂时找不到，尚未标记同步成功。") }
        let id = CKRecord.ID(recordName: capture.id.uuidString, zoneID: zoneID)
        // Immutable capture records: replaying a successful-but-unacknowledged upload is harmless.
        let record: CKRecord
        do { record = try await database.record(for: id) }
        catch let error as CKError where error.code == .unknownItem { record = CKRecord(recordType: "Capture", recordID: id) }
        record["audio"] = CKAsset(fileURL: url)
        record["createdAt"] = capture.createdAt
        record["duration"] = capture.duration
        record["audioFile"] = capture.audioFile
        record["bookID"] = capture.bookID?.uuidString ?? ""
        record["source"] = capture.source
        record["kind"] = capture.recordingKind.rawValue
        _ = try await database.save(record)
        // Keep changes made while the network operation was running.
        try library.mutate { data in
            if let i = data.captures.firstIndex(where: { $0.id == capture.id }) { data.captures[i].uploadedAt = Date() }
        }
    }

    private func receive(since initial: CKServerChangeToken?) async throws {
        var token = initial
        repeat {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token,
                desiredKeys: isMac ? nil : ["books", "currentBookID"])
            for (_, result) in page.modificationResultsByID {
                let record = try result.get().record
                if record.recordType == "Catalog", !isMac, let data = record["books"] as? Data {
                    let books = try JSONDecoder().decode([ReadingBook].self, from: data)
                    try library.mutate { snapshot in
                        let wasEmpty = snapshot.books.isEmpty
                        snapshot.books = books
                        if (wasEmpty && snapshot.currentBookID == nil) || (snapshot.currentBookID != nil && !books.contains(where: { $0.id == snapshot.currentBookID })) {
                            snapshot.currentBookID = (record["currentBookID"] as? String).flatMap(UUID.init(uuidString:))
                        }
                    }
                }
                if record.recordType == "Capture", isMac {
                   guard let id = UUID(uuidString: record.recordID.recordName),
                   let asset = record["audio"] as? CKAsset, let url = asset.fileURL,
                   let createdAt = record["createdAt"] as? Date, let file = record["audioFile"] as? String else {
                       throw LibraryError.message("iCloud 中有一段录音还不完整，稍后会重新接收。")
                   }
                    let rawKind = record["kind"] as? String
                    guard rawKind == nil || CaptureKind(rawValue: rawKind!) != nil else {
                        throw LibraryError.message("这段录音使用了较新的记录类型，请更新归集后再同步。")
                    }
                    let capture = ReadingCapture(id: id, createdAt: createdAt, duration: record["duration"] as? Double ?? 0,
                        audioFile: file, bookID: (record["bookID"] as? String).flatMap(UUID.init(uuidString:)), source: record["source"] as? String ?? "Apple Watch",
                        kind: rawKind.flatMap(CaptureKind.init(rawValue:)) ?? .reading)
                    try library.acceptRemote(capture, asset: url)
                }
            }
            // Advance only after every record and its asset has been durably processed.
            let bytes = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            try library.mutate { $0.cloudToken = bytes }
            token = page.changeToken
            if !page.moreComing { break }
        } while true
    }

    private func syncCatalog() async throws {
        let id = CKRecord.ID(recordName: "catalog", zoneID: zoneID)
        let record: CKRecord
        do { record = try await database.record(for: id) }
        catch let error as CKError where error.code == .unknownItem { record = CKRecord(recordType: "Catalog", recordID: id) }
        if let data = record["books"] as? Data {
            let remoteBooks = try JSONDecoder().decode([ReadingBook].self, from: data)
            try library.mutate { snapshot in
                for remote in remoteBooks where !snapshot.books.contains(where: { $0.id == remote.id }) {
                    if let index = snapshot.books.firstIndex(where: { $0.title == remote.title || (remote.siteID != nil && $0.siteID == remote.siteID) }) {
                        let oldID = snapshot.books[index].id
                        snapshot.books[index].id = remote.id
                        if snapshot.currentBookID == oldID { snapshot.currentBookID = remote.id }
                        for i in snapshot.captures.indices where snapshot.captures[i].bookID == oldID { snapshot.captures[i].bookID = remote.id }
                    } else { snapshot.books.append(remote) }
                }
            }
        }
        let encoded = try JSONEncoder().encode(library.books)
        let current = library.snapshot.currentBookID?.uuidString ?? ""
        guard record["books"] as? Data != encoded || record["currentBookID"] as? String != current else { return }
        record["books"] = encoded; record["currentBookID"] = current
        _ = try await database.save(record)
    }
    private func friendly(_ error: Error) -> String {
        if let cloud = error as? CKError {
            switch cloud.code {
            case .networkFailure, .networkUnavailable: return "暂时离线，联网后再同步"
            case .notAuthenticated: return "请先登录 iCloud"
            case .quotaExceeded: return "iCloud 空间不足，原录音已保留"
            case .serverRejectedRequest, .serviceUnavailable, .requestRateLimited, .zoneBusy:
                return "iCloud 暂时未能完成同步，原录音已保留"
            case .badContainer, .missingEntitlement, .permissionFailure: return "iCloud 尚未配置完成：\(cloud.localizedDescription)"
            default: break
            }
        }
        return error.localizedDescription
    }
}
