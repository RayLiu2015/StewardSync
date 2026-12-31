import Foundation
import Security
import CryptoKit

public struct Pair: Sendable {
    public let host: String
    let pin: String
    let key: String
    public var route: String { "direct-" + pin }
    /// Called only for an explicit personal enrollment. Never redirect a
    /// session associated with another certificate or a cloud account.
    public func adoptLocalSessions(in archive: Archive, received: [String:[String]]) throws {
        for session in archive.sessions() {
            let path = archive.folder(session.id).appendingPathComponent("route")
            let old = try? String(contentsOf: path, encoding: .utf8)
            guard old == "local" || old == route else { continue }
            let hashes = received[session.id.uuidString] ?? []
            if !hashes.isEmpty {
                for part in archive.clips(session.id) where hashes.indices.contains(part.sequence) {
                    if hashes[part.sequence] == part.sha256 && !archive.has(part, "direct") {
                        try archive.receipt(part, "direct")
                    }
                }
            }
            if old != route { try route.write(to: path, atomically: true, encoding: .utf8) }
        }
    }
    public init(code:String) throws {
        let parts = code.trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"/")
        guard parts.count == 3, parts[1].count == 32, parts[2].count == 32,
              (parts[1]+parts[2]).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw Failure.invalid }
        let ip = parts[0].split(separator:".").compactMap { UInt8($0) }
        guard ip.count == 4, ip.map(String.init).joined(separator:".") == parts[0],
              ip[0] == 10 || (ip[0] == 192 && ip[1] == 168) || (ip[0] == 172 && (16...31).contains(ip[1])) || parts[0] == "127.0.0.1"
        else { throw Failure.unsafeEndpoint }
        host = parts[0]; pin = parts[1].lowercased(); key = parts[2].lowercased()
    }
    private static var query:[String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"StewardSyncOpen.WristNote.Direct",
         kSecAttrAccount as String:"receiver"]
    }
    public func save() throws {
        var q = Self.query
        let value = Data("\(host)/\(pin)/\(key)".utf8)
        let result = SecItemUpdate(q as CFDictionary,[kSecValueData:value] as CFDictionary)
        if result == errSecItemNotFound {
            q[kSecValueData as String] = value
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { throw Failure.unavailable }
        } else if result != errSecSuccess { throw Failure.unavailable }
    }
    public static func read() -> Pair? {
        var q = query; q[kSecReturnData as String] = true
        var value:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&value) == errSecSuccess,let bytes = value as? Data else { return nil }
        return try? Pair(code:String(decoding:bytes,as:UTF8.self))
    }
}

final class TrustedReceiver:NSObject,URLSessionTaskDelegate {
    let pair:Pair
    init(_ pair:Pair) { self.pair = pair }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session:URLSession,didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping (URLSession.AuthChallengeDisposition,URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, space.host == pair.host,
              let trust = space.serverTrust,let cert = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              digest(SecCertificateCopyData(cert) as Data).hasPrefix(pair.pin),
              SecTrustSetAnchorCertificates(trust,[cert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust,true) == errSecSuccess,
              SecTrustSetPolicies(trust,SecPolicyCreateSSL(true,pair.host as CFString)) == errSecSuccess,
              SecTrustEvaluateWithError(trust,nil) else { completionHandler(.cancelAuthenticationChallenge,nil); return }
        completionHandler(.useCredential,URLCredential(trust:trust))
    }
}
struct Parcel:Codable {
    let session:Session
    var clip:Clip?
    var bytes:Data?
}
public actor Direct {
    private let store:Archive
    private let pair:Pair
    private let port:Int
    public init(store:Archive,pair:Pair,port:Int = 18443) { self.store = store; self.pair = pair; self.port = port }
    private func post(_ parcel:Parcel, via client:URLSession) async throws {
        let data = try JSONEncoder().encode(parcel)
        let timestamp = Int(Date().timeIntervalSince1970)
        let nonce = UUID().uuidString
        let hash = digest(data)
        let message = "\(timestamp).\(nonce).\(hash)"
        let tag = HMAC<SHA256>.authenticationCode(for:Data(message.utf8),using:SymmetricKey(data:Data(pair.key.utf8)))
        let mac = tag.map { String(format:"%02x",$0) }.joined()
        guard let url = URL(string:"https://\(pair.host):\(port)/v1/voice") else { throw Failure.invalid }
        var req = URLRequest(url:url,timeoutInterval:12)
        req.httpMethod = "POST"
        req.setValue("\(timestamp).\(nonce).\(mac)",forHTTPHeaderField:"X-Voice")
        let (reply,response) = try await client.upload(for:req,from:data)
        guard (response as? HTTPURLResponse)?.statusCode == 200,reply == Data(hash.utf8) else { throw Failure.unavailable }
    }
    public func upload() async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil; config.connectionProxyDictionary = [:]
        let client = URLSession(configuration:config,delegate:TrustedReceiver(pair),delegateQueue:nil)
        defer { client.invalidateAndCancel() }
        let sessions = store.sessions().filter {
            !store.retiring($0.id) && (try? String(contentsOf:store.folder($0.id).appendingPathComponent("route"),encoding:.utf8)) == pair.route
        }
        let clips = BatchPolicy.order(sessions.flatMap { store.clips($0.id) }.filter { !store.has($0,"direct") })
        for c in clips.prefix(32) {
            guard let s = sessions.first(where:{ $0.id == c.session }) else { throw Failure.invalid }
            try await post(Parcel(session:s,clip:c,bytes:Data(contentsOf:store.audio(c))),via:client)
            try store.receipt(c,"direct")
        }
        for s in sessions {
            let receipt = store.folder(s.id).appendingPathComponent("direct-\(s.revision)")
            if !FileManager.default.fileExists(atPath:receipt.path) {
                try await post(Parcel(session:s),via:client)
                try Data().write(to:receipt,options:.atomic)
            }
        }
        return max(0,clips.count-32)
    }
}

#if os(macOS)
public enum InboxFiles {
    public static let directory = Archive.base.appendingPathComponent("receiver/inbox")
    public static func ingest(into archive: Archive,from dir:URL = directory) throws -> Int {
        try importPackets(into:archive,from:dir).count
    }
    public static func importPackets(into archive: Archive,from dir:URL = directory) throws -> [UUID] {
        let fm = FileManager.default
        guard fm.fileExists(atPath:dir.path) else { return [] }
        let paths = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).filter { $0.pathExtension == "packet" }
        var imported = [UUID]()
        for file in paths.prefix(64) {
            guard let size = try file.resourceValues(forKeys:[.fileSizeKey]).fileSize, size < 6_000_000 else { throw Failure.invalid }
            let parcel = try JSONDecoder().decode(Parcel.self,from:Data(contentsOf:file))
            let s = parcel.session
            if !archive.deleted(s.id) && !archive.retiring(s.id) {
                try archive.save(s)
                try Data().write(to:archive.folder(s.id).appendingPathComponent("lan"),options:.atomic)
                try Data().write(to:archive.folder(s.id).appendingPathComponent("pending-import"),options:.atomic)
                if let c = parcel.clip,let bytes = parcel.bytes {
                    guard c.session == s.id,c.source == s.source else { throw Failure.invalid }
                    let temp = dir.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at:temp) }
                    try bytes.write(to:temp,options:.atomic)
                    try archive.receive(c,from:temp)
                }
                imported.append(s.id)
            }
            try fm.removeItem(at:file)
        }
        return imported
    }
}
#endif
