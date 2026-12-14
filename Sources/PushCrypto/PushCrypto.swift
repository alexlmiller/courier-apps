import Foundation
import CryptoKit
import Security

/// One key per local account. A push reveals only a random-account fingerprint to route decryption.
public enum PushCrypto {
    public enum Failure: Error { case unavailable, invalidEnvelope }

    public static func recipient(_ account: String) -> String {
        Data(SHA256.hash(data: Data(account.utf8)).prefix(16)).base64EncodedString()
    }

    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service + ".push.v1",
         kSecAttrAccount as String: recipient(account),
         kSecUseDataProtectionKeychain as String: true]
    }

    private static func load(service: String, account: String) throws -> P256.KeyAgreement.PrivateKey? {
        var lookup = query(service, account)
        lookup[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure.unavailable }
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: data)
    }

    public static func registrationKey(service: String, account: String) throws -> String {
        var key = try load(service: service, account: account)
        if key == nil {
            var item = query(service, account)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = P256.KeyAgreement.PrivateKey().rawRepresentation
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw Failure.unavailable }
            key = try load(service: service, account: account)
        }
        guard let key else { throw Failure.unavailable }
        return recipient(account) + "." + key.publicKey.x963Representation.base64EncodedString()
    }

    public static func forget(service: String, account: String) throws {
        let status = SecItemDelete(query(service, account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }

    public static func open(_ info: [AnyHashable: Any], service: String, account: String) throws -> [String: Any] {
        guard info["recipient"] as? String == recipient(account),
              let key = try load(service: service, account: account),
              let peer = info["ephemeral"] as? String, let bytes = Data(base64Encoded: peer),
              let ciphertext = info["sealed"] as? String, let combined = Data(base64Encoded: ciphertext) else {
            throw Failure.invalidEnvelope
        }
        let plain = try decrypt(combined, peer: bytes, key: key)
        guard let result = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else { throw Failure.invalidEnvelope }
        return result
    }

    static func decrypt(_ combined: Data, peer: Data, key: P256.KeyAgreement.PrivateKey) throws -> Data {
        let secret = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: peer))
        let aes = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: peer,
                                                 sharedInfo: Data("courier-push-v1".utf8), outputByteCount: 32)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: aes)
    }
}
