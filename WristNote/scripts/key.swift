import Security
import Foundation
var q:[String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"StewardSyncOpen.WristNote.Receiver", kSecAttrAccount as String:"client"]
if CommandLine.arguments.last == "init" {
    q[kSecValueData as String] = FileHandle.standardInput.readDataToEndOfFile()
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { exit(1) }
} else {
    q[kSecReturnData as String] = true
    var ref:CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary,&ref) == errSecSuccess, let data = ref as? Data else { exit(1) }
    FileHandle.standardOutput.write(data)
}
