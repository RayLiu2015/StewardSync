import Foundation
import CryptoKit
import Darwin

// Run explicitly on the receiving Mac. No key material is printed or sent.
func setup(in support: URL, configuration: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: support, withIntermediateDirectories: true,
                           attributes: [.posixPermissions: 0o700])
    let info = try support.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    guard info.isDirectory == true && info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
    let file = support.appendingPathComponent("receiver.key")
    let existing = fm.fileExists(atPath: configuration.path)
    if !fm.fileExists(atPath: file.path) {
        guard !existing else { throw CocoaError(.fileReadNoSuchFile) }
        let fresh = Curve25519.KeyAgreement.PrivateKey()
        try fresh.rawRepresentation.write(to: file, options: .withoutOverwriting)
    }
    let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
    guard values.isRegularFile == true && values.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    let identity = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(contentsOf: file))
    // Avoid xcconfig's double-slash comment syntax. Parcel decodes this substitution.
    let address = identity.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "/", with: "_")
    let expected = Data("STEWARD_PUBLIC_KEY = \(address)\n".utf8)
    if existing {
        let values = try configuration.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              try Data(contentsOf: configuration) == expected else { throw CocoaError(.fileWriteFileExists) }
    } else {
        try expected.write(to: configuration, options: .withoutOverwriting)
    }
}

umask(0o077)
let fm = FileManager.default
do {
    switch Array(CommandLine.arguments.dropFirst()) {
    case ["--prepare"]:
        let root = URL(fileURLWithPath: fm.currentDirectoryPath)
        guard fm.fileExists(atPath: root.appendingPathComponent("Config/Defaults.xcconfig").path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try setup(in: URL.applicationSupportDirectory.appendingPathComponent("StewardSyncOpen"),
                  configuration: root.appendingPathComponent("Config/LocalReceiver.xcconfig"))
        print("已核对本机接收身份。请单独备份私钥，勿提交本机配置。")
    case ["--test"]:
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let config = folder.appendingPathComponent("LocalReceiver.xcconfig")
        let file = folder.appendingPathComponent("receiver.key")
        try setup(in: folder, configuration: config)
        let first = try Data(contentsOf: file)
        let address = try Data(contentsOf: config)
        try setup(in: folder, configuration: config)
        let after = try Data(contentsOf: file)
        precondition(first == after && first.count == 32)
        let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
        try Data("unrelated".utf8).write(to: config)
        do { try setup(in: folder, configuration: config); fatalError("Mismatched configuration accepted") }
        catch CocoaError.fileWriteFileExists {}
        try address.write(to: config)
        try fm.removeItem(at: file)
        do { try setup(in: folder, configuration: config); fatalError("Missing identity was replaced") }
        catch CocoaError.fileReadNoSuchFile {}
        precondition(!fm.fileExists(atPath: file.path))
        print("临时接收身份及恢复检查通过")
    default:
        print("swift Scripts/receiver.swift --prepare | --test")
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("未写入新配置。请核对工作目录、文件权限和原有接收身份，缺失时从备份恢复。\n".utf8))
    exit(1)
}
