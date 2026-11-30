import Foundation
import LazyLinkFfi
import Security

/// Signs for the key of a keychain identity, which the link core never holds: ECDSA on P-256 over the SHA-256 of the message, DER encoded.
final class KeychainSigner: SendSigner, @unchecked Sendable {
    private let key: SecKey
    private let lock = NSLock()

    init(key: SecKey) {
        self.key = key
    }

    // Handshakes come in on several threads of the core, and a key in the Secure Enclave or the keychain is not asked from two at once.
    func sign(message: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, &error) as Data? else {
            throw SendFailure.Invalid(reason: error?.takeRetainedValue().localizedDescription ?? "The key could not sign.")
        }
        return signature
    }
}

public enum HostIdentity {
    /// The identity the link core serves: the certificate of `identity`, signed for by its keychain key through `KeychainSigner`, so the
    /// fingerprint the guests pinned stays the same. A key that is gone, or is not the certificate's, is found here and not at the first
    /// guest's handshake; no new key is made, since that would unpair every guest.
    public static func make(_ identity: SecIdentity) throws -> SendIdentity {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate = certificate else {
            throw SelfSignedCertificateError("The certificate of this device cannot be read.")
        }
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key = key else {
            throw SelfSignedCertificateError("The key of this device cannot be read.")
        }
        guard let publicKey = SecCertificateCopyKey(certificate) else { throw SelfSignedCertificateError("The certificate of this device has no public key.") }
        let signer = KeychainSigner(key: key)
        var probe = Data(count: 32)
        let status = probe.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw SelfSignedCertificateError("The system has no random numbers.") }
        do {
            let signature = try signer.sign(message: probe)
            var error: Unmanaged<CFError>?
            guard SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, probe as CFData, signature as CFData, &error) else {
                throw SelfSignedCertificateError("The key of this device does not belong to its certificate.")
            }
            return try SendIdentity.fromSigner(certificate: SecCertificateCopyData(certificate) as Data, signer: signer)
        } catch let failure as SendFailure {
            throw SelfSignedCertificateError("The key of this device could not be used: \(failure.localizedDescription)")
        }
    }
}
