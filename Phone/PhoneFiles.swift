import Foundation

enum PhoneFiles {
    // Security-scoped files may need a coordinated iCloud download. Keep access
    // and reading in the same background job, including the backup size check.
    static func read(_ url: URL, limit: Int) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
                throw ArchiveError.oversizedFile
            }
            let data = try Data(contentsOf: url)
            guard data.count <= limit else { throw ArchiveError.oversizedFile }
            return data
        }.value
    }
}
