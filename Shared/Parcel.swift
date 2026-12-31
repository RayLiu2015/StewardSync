import Foundation
import CryptoKit

enum Shelf: String, Codable, CaseIterable {
    case general = "日常", reading = "阅读", health = "健康", finance = "财务"
}

struct Card: Codable, Identifiable, Equatable {
    let id: UUID
    let batch: UUID
    let position: Int
    let created: Date
    let shelf: Shelf
    let originalName: String
    let type: String
    let memo: String
    let bytes: Int
    let sha256: String
    let challenge: UUID
    var file: String {
        let ext = (originalName as NSString).pathExtension.lowercased()
        let safe = ["txt","md","pdf","jpg","heif","heic","jpeg","png","gif","tiff","webp","json","csv","mp3","m4a","wav","aac","mov","mp4","m4v","zip","docx","xlsx","pptx","epub","rtf","html","caf","avif"]
        return "原件." + (safe.contains(ext) ? ext : "bin")
    }
}
struct Receipt: Codable {
    let id: UUID
    let challenge: UUID
    let at: Date
    func matches(_ item: Card) -> Bool { id == item.id && challenge == item.challenge }
}
enum ParcelIssue: LocalizedError {
    case invalid, key, unavailable, conflict, limit
    var errorDescription: String? {
        switch self {
        case .invalid: return "资料格式不完整，未确认收件"
        case .key: return "请核对这台 Mac 的接收密钥"
        case .unavailable: return "收件目录或 iCloud 暂不可用"
        case .conflict: return "发现同一编号的不同版本，已保留原件"
        case .limit: return "单份文件最大 1 GB，请分开分享"
        }
    }
}

enum Storage {
    static let fm = FileManager.default
    static func regular(_ url: URL) throws {
        let r = try url.resourceValues(forKeys: [.isSymbolicLinkKey,.isRegularFileKey])
        guard r.isSymbolicLink != true, r.isRegularFile == true else { throw ParcelIssue.invalid }
    }
    static func directory(_ url: URL, create: Bool = false) throws -> URL {
        if create && !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        }
        let r = try url.resourceValues(forKeys: [.isSymbolicLinkKey,.isDirectoryKey])
        guard r.isSymbolicLink != true, r.isDirectory == true else { throw ParcelIssue.unavailable }
        return url
    }
    static func write(_ data: Data, _ url: URL) throws {
        try data.write(to:url, options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    static func read<T:Decodable>(_ url: URL, as type:T.Type) throws -> T {
        try regular(url)
        guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 256*1024 else { throw ParcelIssue.invalid }
        return try JSONDecoder().decode(type,from:Data(contentsOf:url))
    }
    static func digest(_ url: URL) throws -> String {
        try regular(url)
        let f = try FileHandle(forReadingFrom:url)
        defer { try? f.close() }
        var h = SHA256()
        while let b = try f.read(upToCount:524288), !b.isEmpty { h.update(data:b) }
        return hex(h.finalize())
    }
    private static let hexDigits = Array("0123456789abcdef".utf8)
    static func hex(_ digest: SHA256.Digest) -> String {
        var result = [UInt8]()
        result.reserveCapacity(64)
        for byte in digest {
            result.append(hexDigits[Int(byte >> 4)])
            result.append(hexDigits[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

// One ephemeral X25519 key per file. Each frame binds the sequence and final-frame
// flag. A mandatory encrypted footer commits the size, digest and receipt challenge.
enum Parcel {
    typealias RecipientIdentity = Curve25519.KeyAgreement.PrivateKey
    typealias Public = Curve25519.KeyAgreement.PublicKey
    static let frame = 512*1024, limit = 1 << 30
    static var recipient: Public? {
        guard let s = Bundle.main.object(forInfoDictionaryKey:"StewardKey") as? String,
              let d = Data(base64Encoded: s.replacingOccurrences(of: "_", with: "/")) else { return nil }
        return try? Public(rawRepresentation:d)
    }
    static func key(_ sk:RecipientIdentity, _ pk:Public, _ id:UUID) throws -> SymmetricKey {
        try sk.sharedSecretFromKeyAgreement(with:pk).hkdfDerivedSymmetricKey(using:SHA256.self,
            salt:Data(id.uuidString.utf8),sharedInfo:Data("StewardSync/1".utf8),outputByteCount:32)
    }
    static func create(_ target:URL) throws -> FileHandle {
        guard !Storage.fm.fileExists(atPath:target.path),
              Storage.fm.createFile(atPath:target.path, contents:nil, attributes:[.posixPermissions:0o600]) else { throw ParcelIssue.conflict }
        return try FileHandle(forWritingTo:target)
    }
    static func pack(_ source:URL, into target:URL, recipient:Public, id:UUID, batch:UUID,
                     position:Int, name:String, type:String, memo:String, shelf:Shelf) throws -> Card {
        try Storage.regular(source)
        let secret = RecipientIdentity(), k = try key(secret,recipient,id)
        let input = try FileHandle(forReadingFrom:source)
        defer { try? input.close() }
        let out = try create(target)
        defer { try? out.close() }
        try out.write(contentsOf:secret.publicKey.rawRepresentation)
        var n = 0, total = 0, hash = SHA256()
        func seal(_ bytes:Data, last:Bool) throws {
            let sealed = try AES.GCM.seal(bytes,using:k,authenticating:Data("\(n):\(last)".utf8))
            guard let data = sealed.combined else { throw ParcelIssue.invalid }
            var header = (UInt32(data.count) | (last ? 0x80000000 : 0)).bigEndian
            try withUnsafeBytes(of:&header) { try out.write(contentsOf:$0) }
            try out.write(contentsOf:data)
            n += 1
        }
        while let data = try input.read(upToCount:frame), !data.isEmpty {
            total += data.count
            guard total <= limit else { throw ParcelIssue.limit }
            hash.update(data:data)
            try seal(data,last:false)
        }
        guard total > 0 else { throw ParcelIssue.invalid }
        let card = Card(id:id,batch:batch,position:position,created:Date(),shelf:shelf,
                        originalName:String(name.prefix(240)),type:String(type.prefix(150)),memo:String(memo.prefix(1000)),
                        bytes:total,sha256:Storage.hex(hash.finalize()),challenge:UUID())
        try seal(JSONEncoder().encode(card),last:true)
        try out.synchronize()
        return card
    }
    static func unpack(_ source:URL, into target:URL, secret:RecipientIdentity, id:UUID) throws -> Card {
        try Storage.regular(source)
        let file = try FileHandle(forReadingFrom:source)
        defer { try? file.close() }
        func read(_ count:Int) throws -> Data {
            guard let bytes = try file.read(upToCount:count), bytes.count == count else { throw ParcelIssue.invalid }
            return bytes
        }
        let k = try key(secret,Public(rawRepresentation:read(32)),id)
        let out = try create(target)
        defer { try? out.close() }
        var n = 0, hash = SHA256(), total = 0
        while true {
            let value = try read(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let last = value & 0x80000000 != 0, count = Int(value & 0x7fffffff)
            guard count > 28, count <= (last ? 65536 : frame+28) else { throw ParcelIssue.invalid }
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined:read(count)),using:k,authenticating:Data("\(n):\(last)".utf8))
            if last {
                let card = try JSONDecoder().decode(Card.self,from:data)
                guard card.id == id, total > 0, total == card.bytes, card.sha256 == Storage.hex(hash.finalize()),
                      (try file.read(upToCount:1) ?? Data()).isEmpty else { throw ParcelIssue.invalid }
                try out.synchronize()
                return card
            }
            total += data.count
            guard total <= limit else { throw ParcelIssue.limit }
            try out.write(contentsOf:data)
            hash.update(data:data)
            n += 1
        }
    }
}
