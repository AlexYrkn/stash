import CommonCrypto
import CryptoKit
import Foundation

/// Ключ данных сейфа: 32 случайных байта, ими SQLCipher шифрует `data.db`.
/// Хранится только завёрнутым (`KeysFile.Wraps`), в памяти — пока сейф открыт.
public struct DataKey: Sendable {
    let key: SymmetricKey

    init(_ key: SymmetricKey) { self.key = key }

    static func random() -> DataKey { DataKey(SymmetricKey(size: .bits256)) }

    var bytes: Data { key.withUnsafeBytes { Data($0) } }

    /// `x'…'` для `PRAGMA key`: сырой ключ, без KDF внутри SQLCipher.
    var sqlcipherLiteral: String { "x'" + bytes.map { String(format: "%02x", $0) }.joined() + "'" }
}

/// PBKDF2-HMAC-SHA256 (решение Р5).
enum PasswordKDF {
    static let minimumIterations: UInt32 = 600_000

    /// Сколько итераций занимает ~`milliseconds` на этом маке, но не меньше минимума.
    static func calibrate(milliseconds: UInt32 = 500) -> UInt32 {
        let rounds = CCCalibratePBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), 16, 16,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 32, milliseconds)
        return max(rounds, minimumIterations)
    }

    static func derive(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        // NFC: один и тот же пароль, набранный по-разному (ё, й), даёт один ключ.
        let pw = Data(password.precomposedStringWithCanonicalMapping.utf8)
        var out = Data(count: 32)
        let rc = out.withUnsafeMutableBytes { outPtr in
            pw.withUnsafeBytes { pwPtr in
                salt.withUnsafeBytes { saltPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr.baseAddress?.assumingMemoryBound(to: CChar.self), pw.count,
                        saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                        outPtr.baseAddress?.assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        guard rc == kCCSuccess else { throw VaultError.crypto("PBKDF2 \(rc)") }
        return SymmetricKey(data: out)
    }
}

/// Заворачивание ключа данных: AES-256-GCM. `purpose` идёт в associated data,
/// чтобы обёртку пароля нельзя было подставить на место обёртки восстановления и наоборот.
enum KeyWrap {
    static func seal(_ dataKey: DataKey, with kek: SymmetricKey, purpose: String) throws -> Data {
        let box = try AES.GCM.seal(dataKey.bytes, using: kek, authenticating: Data(purpose.utf8))
        guard let combined = box.combined else { throw VaultError.crypto("AES-GCM combined") }
        return combined
    }

    /// `nil` — ключ не подошёл (тег GCM не сошёлся).
    static func open(_ combined: Data, with kek: SymmetricKey, purpose: String) -> DataKey? {
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let raw = try? AES.GCM.open(box, using: kek, authenticating: Data(purpose.utf8)),
              raw.count == 32
        else { return nil }
        return DataKey(SymmetricKey(data: raw))
    }
}

/// Ключ восстановления: 256 случайных бит, показываются один раз как base32 группами по 4.
public struct RecoveryKey: Sendable, Equatable {
    let bytes: Data

    static func random() -> RecoveryKey {
        RecoveryKey(bytes: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    /// Например `ABCD-EFGH-…` (13 групп).
    public var display: String {
        let s = Base32.encode(bytes)
        return stride(from: 0, to: s.count, by: 4).map { i in
            let a = s.index(s.startIndex, offsetBy: i)
            return String(s[a..<s.index(a, offsetBy: min(4, s.count - i))])
        }.joined(separator: "-")
    }

    /// Принимает ввод пользователя: регистр, пробелы и дефисы не важны.
    public init?(parsing text: String) {
        let cleaned = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard let data = Base32.decode(cleaned), data.count == 32 else { return nil }
        bytes = data
    }

    init(bytes: Data) { self.bytes = bytes }

    /// Энтропии 256 бит хватает: KDF не нужен, только HKDF для разделения назначения.
    var kek: SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes),
                               info: Data("stash recovery v1".utf8), outputByteCount: 32)
    }
}

enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func encode(_ data: Data) -> String {
        var out = "", buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte); bits += 8
            while bits >= 5 { bits -= 5; out.append(alphabet[(buffer >> bits) & 31]) }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    static func decode(_ text: String) -> Data? {
        var out = Data(), buffer = 0, bits = 0
        for ch in text {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | v; bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((buffer >> bits) & 0xFF)) }
            buffer &= (1 << bits) - 1
        }
        return out
    }
}

func randomBytes(_ count: Int) -> Data {
    var d = Data(count: count)
    let rc = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
    precondition(rc == errSecSuccess, "SecRandomCopyBytes failed")
    return d
}
