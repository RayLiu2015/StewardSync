import Foundation
import Security

/// One local credential per service, scoped to this copy of the app.
struct ReadingKeychain {
    let account: String
    static let proofreading = Self(account: "proofreading")
    static func bookshelf(_ host: String) -> Self { Self(account: "bookshelf@" + host) }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.stewardsync.mac") + ".reading",
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true]
    }

    func load() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let bytes = item as? Data, let value = String(data: bytes, encoding: .utf8), !value.isEmpty
        else { throw LibraryError.message("本机钥匙串中没有可用的密钥。") }
        return value
    }

    func save(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count < 4096, value.rangeOfCharacter(from: .newlines) == nil
        else { throw LibraryError.message("请核对密钥格式。") }
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw LibraryError.message("未能从钥匙串删除密钥。")
            }
            return
        }
        let changes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(changes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LibraryError.message("未能保存到本机钥匙串，请核对应用签名。") }
    }
}

final class SiteRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
