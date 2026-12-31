import Foundation

enum SharedIntake {
    static let groupID = Bundle.main.object(forInfoDictionaryKey: "StewardGroup") as? String ?? "group.org.example.stewardsync"
    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("PendingIntake", isDirectory: true)
    }
    static func save(_ data: Data) throws {
        guard data.count <= 32 * 1_024 * 1_024, let directory else {
            throw NSError(domain: "VitaShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "文件过大或共享空间不可用"])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var path = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try path.setResourceValues(values)
        let target = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("vitashare")
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
