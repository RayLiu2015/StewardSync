import Foundation

/// Configuration is expanded in the app's own Info.plist at build time.
/// Never fall back to a different iCloud container if no identifier was supplied.
enum StewardConfiguration {
    static var documentID: String? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "StewardDocumentContainer") as? String,
              id.hasPrefix("iCloud."), !id.contains("$") else { return nil }
        return id
    }

    static func documents() -> URL? {
        guard let id = documentID else { return nil }
        return FileManager.default.url(forUbiquityContainerIdentifier: id)
    }

    static var paired: Bool { documentID != nil && Parcel.recipient != nil }

    #if os(macOS)
    static var support: URL { URL.applicationSupportDirectory.appendingPathComponent("StewardSyncOpen") }
    static var workspace: URL { support.appendingPathComponent("Workspace", isDirectory: true) }

    /// Create only the structure for this distribution. Never infer another
    /// installation's path or overwrite an existing file.
    static func prepareWorkspace(in support: URL) throws -> URL {
        let parent = try Storage.directory(support, create: true)
        let root = try Storage.directory(parent.appendingPathComponent("Workspace", isDirectory: true), create: true)
        for path in ["收件箱", "AgentFeed/sessions", "Archive/recordings", "Archive/journals/备忘录", "Archive/calendars", "Vita/健康档案",
                     "Vita/private-data/inbox/manual", "Archive/messages/wechat/inbox/media",
                     "Archive/messages/wechat/originals", "Archive/messages/wechat/attachments"] {
            var directory = root
            for segment in path.split(separator: "/") {
                directory = try Storage.directory(directory.appendingPathComponent(String(segment)), create: true)
            }
        }
        _ = try Storage.directory(parent.appendingPathComponent("Reading"), create: true)
        _ = try Storage.directory(parent.appendingPathComponent("WristNote"), create: true)
        return root
    }
    #endif
}
