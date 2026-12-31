import Foundation
import CryptoKit

/// Sent only via the development connection to this app's private container.
/// The initial receiver secret is encrypted to a one-time Watch key.
public struct Enrollment: Codable {
    public let code: String
    public let received: [String: [String]]

    public init(code: String, received: [String: [String]]) {
        self.code = code
        self.received = received
    }

    private static func key(_ sender: Curve25519.KeyAgreement.PrivateKey, _ recipient: Data) throws -> SymmetricKey {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient)
        return try sender.sharedSecretFromKeyAgreement(with: peer)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("WristNote.enrollment.v1".utf8),
                                      sharedInfo: Data(), outputByteCount: 32)
    }

    public func seal(to recipient: Data) throws -> Data {
        let sender = Curve25519.KeyAgreement.PrivateKey()
        let key = try Self.key(sender, recipient)
        let box = try ChaChaPoly.seal(JSONEncoder().encode(self), using: key)
        return sender.publicKey.rawRepresentation + box.combined
    }

    public static func open(_ payload: Data, using recipient: Curve25519.KeyAgreement.PrivateKey) throws -> Self {
        let key = try key(recipient, Data(payload.prefix(32)))
        let box = try ChaChaPoly.SealedBox(combined: payload.dropFirst(32))
        return try JSONDecoder().decode(Self.self, from: ChaChaPoly.open(box, using: key))
    }
}
