import Foundation

enum ExportFolderError: LocalizedError {
    case iCloudUnavailable
    case coordinationFailed(String)

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            "健康导出不可用。请先配置专用的 iCloud 容器并登录 iCloud。"
        case .coordinationFailed(let detail):
            "写入健康资料私有 iCloud 同步空间失败：\(detail)"
        }
    }
}

final class ExportFolderStore {
    static let shared = ExportFolderStore()
    static let inboxName = "VitaHealthInbox"

    func resolveFolder() async throws -> URL {
        let container = await Task.detached(priority: .utility) {
            StewardConfiguration.documents()
        }.value
        guard let container else { throw ExportFolderError.iCloudUnavailable }

        let folder = container.appendingPathComponent(Self.inboxName, isDirectory: true)
        do {
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }.value
            return folder
        } catch {
            throw ExportFolderError.coordinationFailed(error.localizedDescription)
        }
    }

    func write(_ data: Data, named fileName: String) async throws -> URL {
        let folder = try await resolveFolder()
        let target = folder.appendingPathComponent(fileName, isDirectory: false)

        return try await Task.detached(priority: .utility) {
            var coordinationError: NSError?
            var writeError: Error?
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { coordinatedURL in
                do {
                    try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    writeError = error
                }
            }
            if let writeError { throw writeError }
            if let coordinationError { throw ExportFolderError.coordinationFailed(coordinationError.localizedDescription) }
            return target
        }.value
    }
}
