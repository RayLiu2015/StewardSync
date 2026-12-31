import CryptoKit
import Foundation
import Security
import WristCore

/// Nothing is paired by a normal launch. The setup utility explicitly starts
/// enrollment over Xcode's already paired device connection.
enum WatchEnrollment {
    private static let directory = URL.applicationSupportDirectory
    private static let publicFile = directory.appendingPathComponent("WristNote.public")
    private static let requestFile = directory.appendingPathComponent("WristNote.sealed")
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "WristNote.Enroll",
        kSecAttrAccount as String: "one-time"
    ]

    static func prepare() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        var entry = query
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        entry[kSecValueData as String] = key.rawRepresentation
        SecItemDelete(query as CFDictionary)
        guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        try key.publicKey.rawRepresentation.write(to: publicFile, options: .atomic)
    }

    static func accept(in archive: Archive) throws -> Bool {
        guard FileManager.default.fileExists(atPath: requestFile.path) else { return false }
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data else { throw Failure.unavailable }
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
        let ticket = try Enrollment.open(Data(contentsOf: requestFile), using: key)
        let pair = try Pair(code: ticket.code)
        let defaults = UserDefaults.standard
        if let target = defaults.string(forKey: "automaticRoute"), target != pair.route { throw Failure.conflict }
        if let prior = Pair.read(), prior.route != pair.route { throw Failure.conflict }
        try pair.save()
        defaults.set(pair.route, forKey: "automaticRoute")
        defaults.set("direct", forKey: "destination")
        try pair.adoptLocalSessions(in: archive, received: ticket.received)
        try FileManager.default.removeItem(at: requestFile)
        try? FileManager.default.removeItem(at: publicFile)
        SecItemDelete(query as CFDictionary)
        return true
    }
}
