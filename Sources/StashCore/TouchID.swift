import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Обёртка ключа данных под Touch ID (решение Р3): ключ P-256 в Secure Enclave с доступом
/// `biometryCurrentSet`; ключ данных шифруется на его публичный ключ (ECDH + HKDF + AES-GCM).
/// Связка ключей не нужна, поэтому работает при ad-hoc подписи.
enum TouchID {
    static let purpose = "stash/v1/touchid"

    static var isAvailable: Bool {
        guard SecureEnclave.isAvailable else { return false }
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    /// Создать ключ в Secure Enclave и завернуть на него ключ данных. Отпечаток не нужен.
    static func wrap(_ dataKey: DataKey) throws -> KeysFile.TouchIDWrap {
        guard isAvailable else { throw VaultError.touchIDUnavailable }
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], nil)
        else { throw VaultError.crypto("SecAccessControlCreateWithFlags") }
        let seKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let ephemeralPub = ephemeral.publicKey.x963Representation
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: seKey.publicKey)
        let box = try KeyWrap.seal(dataKey, with: kek(secret, ephemeralPub), purpose: purpose)
        return .init(seKey: seKey.dataRepresentation, ephemeralPub: ephemeralPub, box: box)
    }

    /// Показывает системный запрос отпечатка. Блокирует поток — вызывать не с main.
    static func unwrap(_ wrap: KeysFile.TouchIDWrap, reason: String) throws -> DataKey {
        let context = LAContext()
        context.localizedReason = reason
        do {
            let seKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: wrap.seKey, authenticationContext: context)
            let eph = try P256.KeyAgreement.PublicKey(x963Representation: wrap.ephemeralPub)
            let secret = try seKey.sharedSecretFromKeyAgreement(with: eph)
            guard let key = KeyWrap.open(wrap.box, with: kek(secret, wrap.ephemeralPub), purpose: purpose)
            else { throw VaultError.keysCorrupt("touchid box") }
            return key
        } catch let e as LAError where e.code == .userCancel || e.code == .appCancel || e.code == .systemCancel {
            throw VaultError.cancelled
        } catch let e as VaultError {
            throw e
        } catch {
            // Отпечатки поменялись (biometryCurrentSet), ключ SE с другого мака и т. п. — входить паролем.
            throw VaultError.touchIDFailed(String(describing: error))
        }
    }

    private static func kek(_ secret: SharedSecret, _ ephemeralPub: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephemeralPub,
                                       sharedInfo: Data("stash vault key v1".utf8), outputByteCount: 32)
    }
}
