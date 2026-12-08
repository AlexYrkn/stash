import Foundation
import GRDB

public enum VaultError: Error, Equatable, LocalizedError {
    case invalidName
    case alreadyExists(String)
    case notFound(String)
    case wrongPassword
    case wrongRecoveryKey
    case notPasswordProtected
    case passwordProtected
    case keysMissing
    case keysCorrupt(String)
    case touchIDUnavailable
    case touchIDNotEnabled
    case touchIDFailed(String)
    case cancelled
    case crypto(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName: "Недопустимое имя сейфа"
        case .alreadyExists(let n): "Сейф «\(n)» уже есть"
        case .notFound(let n): "Сейф «\(n)» не найден"
        case .wrongPassword: "Неверный пароль"
        case .wrongRecoveryKey: "Неверный ключ восстановления"
        case .notPasswordProtected: "Сейф открывается без пароля"
        case .passwordProtected: "Сейф защищён паролем"
        case .keysMissing: "Нет файла ключей keys.json — без него сейф не открыть"
        case .keysCorrupt(let d): "Файл ключей повреждён (\(d))"
        case .touchIDUnavailable: "Touch ID недоступен на этом Mac"
        case .touchIDNotEnabled: "Touch ID для сейфа не включён"
        case .touchIDFailed: "Touch ID не сработал — войдите паролем"
        case .cancelled: "Отменено"
        case .crypto(let d): "Ошибка шифрования: \(d)"
        }
    }
}

/// `keys.json` рядом с `data.db`: параметры KDF и обёртки ключа данных (решение Р4).
struct KeysFile: Codable, Equatable {
    static let currentVersion = 1

    struct KDF: Codable, Equatable {
        var alg = "pbkdf2-sha256"
        var iterations: UInt32
        var salt: Data
    }

    struct TouchIDWrap: Codable, Equatable {
        var seKey: Data
        var ephemeralPub: Data
        var box: Data
    }

    struct Wraps: Codable, Equatable {
        var password: Data?
        var recovery: Data?
        var touchid: TouchIDWrap?
        /// Только у сейфа без пароля (демо, решение Р9): ключ данных открытым текстом.
        var plain: Data?
    }

    var version = currentVersion
    var kdf: KDF?
    var wraps: Wraps

    static let passwordPurpose = "stash/v1/password"
    static let recoveryPurpose = "stash/v1/recovery"
}

public enum VaultProtection: Sendable, Equatable {
    case password
    case none
}

public struct VaultInfo: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let url: URL
    public let protection: VaultProtection
    public let touchIDEnabled: Bool
    public let sizeBytes: Int64
}

/// Имя сборки: папка данных в Application Support и команда в `~/.local/bin`. Задаёт `scripts/bundle.sh`
/// ключом `StashDataFolder` в Info.plist: `stash` у рабочей сборки, `stash-dev` у сборки для разработки —
/// так сборка из репо не видит настоящие сейфы. Без Info.plist (`swift run`, тесты) — `stash`.
public enum BuildFlavor {
    public static var name: String { Bundle.main.object(forInfoDictionaryKey: "StashDataFolder") as? String ?? "stash" }
}

/// Папка с сейфами (по умолчанию `~/Library/Application Support/<BuildFlavor.name>`). Сейф — пакет `<имя>.stash/` (Р6).
public struct VaultStore: Sendable {
    public static let fileExtension = "stash"
    public static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: BuildFlavor.name, directoryHint: .isDirectory)
    }

    public let root: URL
    /// `nil` — калибровка под ~0,5 с. Тесты ставят маленькое число.
    let kdfIterations: UInt32?

    public init(root: URL = VaultStore.defaultRoot) {
        self.init(root: root, kdfIterations: nil)
    }

    init(root: URL, kdfIterations: UInt32?) {
        self.root = root
        self.kdfIterations = kdfIterations
    }

    public func url(for name: String) -> URL {
        root.appending(path: "\(name).\(Self.fileExtension)", directoryHint: .isDirectory)
    }

    public func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(for: name).path)
    }

    public func list() throws -> [VaultInfo] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == Self.fileExtension }
            .compactMap { url in
                let name = url.deletingPathExtension().lastPathComponent
                guard let keys = try? readKeys(name) else { return nil }
                return VaultInfo(name: name, url: url,
                                 protection: keys.kdf == nil ? .none : .password,
                                 touchIDEnabled: keys.wraps.touchid != nil,
                                 sizeBytes: Self.size(of: url))
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: создание

    /// `password == nil` — сейф без пароля (демо). Иначе возвращается ключ восстановления: показать один раз.
    @discardableResult
    public func create(name: String, password: String?) throws -> (Vault, RecoveryKey?) {
        try Self.validate(name)
        let dir = url(for: name)
        if FileManager.default.fileExists(atPath: dir.path) { throw VaultError.alreadyExists(name) }

        let dataKey = DataKey.random()
        var keys = KeysFile(wraps: .init())
        var recovery: RecoveryKey?
        if let password {
            let salt = randomBytes(16)
            let iterations = kdfIterations ?? PasswordKDF.calibrate()
            keys.kdf = .init(iterations: iterations, salt: salt)
            let kek = try PasswordKDF.derive(password: password, salt: salt, iterations: iterations)
            keys.wraps.password = try KeyWrap.seal(dataKey, with: kek, purpose: KeysFile.passwordPurpose)
            let rk = RecoveryKey.random()
            keys.wraps.recovery = try KeyWrap.seal(dataKey, with: rk.kek, purpose: KeysFile.recoveryPurpose)
            recovery = rk
        } else {
            keys.wraps.plain = dataKey.bytes
        }

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try writeKeys(keys, name: name)
            return (try Vault(store: self, name: name, dataKey: dataKey), recovery)
        } catch {
            try? FileManager.default.removeItem(at: dir) // недосозданный сейф не оставляем
            throw error
        }
    }

    // MARK: открытие

    public func open(name: String, password: String) throws -> Vault {
        let keys = try readKeys(name)
        guard let kdf = keys.kdf, let box = keys.wraps.password else { throw VaultError.notPasswordProtected }
        let kek = try PasswordKDF.derive(password: password, salt: kdf.salt, iterations: kdf.iterations)
        guard let dataKey = KeyWrap.open(box, with: kek, purpose: KeysFile.passwordPurpose)
        else { throw VaultError.wrongPassword }
        return try Vault(store: self, name: name, dataKey: dataKey)
    }

    public func open(name: String, recoveryKey: RecoveryKey) throws -> Vault {
        let keys = try readKeys(name)
        guard let box = keys.wraps.recovery else { throw VaultError.notPasswordProtected }
        guard let dataKey = KeyWrap.open(box, with: recoveryKey.kek, purpose: KeysFile.recoveryPurpose)
        else { throw VaultError.wrongRecoveryKey }
        return try Vault(store: self, name: name, dataKey: dataKey)
    }

    /// Показывает запрос отпечатка и блокирует поток — вызывать не с main.
    public func openWithTouchID(name: String, reason: String) throws -> Vault {
        let keys = try readKeys(name)
        guard let wrap = keys.wraps.touchid else { throw VaultError.touchIDNotEnabled }
        return try Vault(store: self, name: name, dataKey: TouchID.unwrap(wrap, reason: reason))
    }

    public func openUnprotected(name: String) throws -> Vault {
        let keys = try readKeys(name)
        guard keys.kdf == nil, let raw = keys.wraps.plain, raw.count == 32 else { throw VaultError.passwordProtected }
        return try Vault(store: self, name: name, dataKey: DataKey(.init(data: raw)))
    }

    /// Удаляет сейф целиком. Используется для «Пересоздать демо».
    public func delete(name: String) throws {
        try Self.validate(name)
        try FileManager.default.removeItem(at: url(for: name))
    }

    // MARK: keys.json

    func keysURL(_ name: String) -> URL { url(for: name).appending(path: "keys.json") }
    func dataURL(_ name: String) -> URL { url(for: name).appending(path: "data.db") }

    func readKeys(_ name: String) throws -> KeysFile {
        guard FileManager.default.fileExists(atPath: url(for: name).path) else { throw VaultError.notFound(name) }
        guard let data = try? Data(contentsOf: keysURL(name)) else { throw VaultError.keysMissing }
        let keys: KeysFile
        do { keys = try JSONDecoder().decode(KeysFile.self, from: data) } catch {
            throw VaultError.keysCorrupt("не читается JSON")
        }
        guard keys.version == KeysFile.currentVersion else { throw VaultError.keysCorrupt("версия \(keys.version)") }
        return keys
    }

    /// Атомарно (temp + rename); прежняя версия остаётся в `keys.json.bak`.
    func writeKeys(_ keys: KeysFile, name: String) throws {
        let url = keysURL(name)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let bak = url.appendingPathExtension("bak")
            try? fm.removeItem(at: bak)
            try fm.copyItem(at: url, to: bak)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(keys).write(to: url, options: .atomic)
    }

    static func validate(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name, !name.hasPrefix("."),
              !name.contains("/"), !name.contains(":"), name.count <= 64
        else { throw VaultError.invalidName }
    }

    static func size(of dir: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// Открытый сейф. Ключ данных живёт, пока жив объект; `close()` закрывает базу.
public final class Vault: Sendable {
    public let name: String
    public let store: VaultStore
    public let db: DatabasePool
    let dataKey: DataKey

    init(store: VaultStore, name: String, dataKey: DataKey) throws {
        self.store = store
        self.name = name
        self.dataKey = dataKey
        var config = Configuration()
        let literal = dataKey.sqlcipherLiteral
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA key = \"\(literal)\"")
        }
        db = try DatabasePool(path: store.dataURL(name).path, configuration: config)
        try Schema.migrator.migrate(db)
    }

    public var url: URL { store.url(for: name) }

    public var protection: VaultProtection {
        ((try? store.readKeys(name))?.kdf == nil) ? .none : .password
    }

    public var touchIDEnabled: Bool { (try? store.readKeys(name))?.wraps.touchid != nil }

    public func close() throws { try db.close() }

    /// Смена пароля: перезаворачиваем ключ данных, файл базы не трогаем (Р4).
    public func changePassword(to newPassword: String) throws {
        var keys = try store.readKeys(name)
        guard keys.kdf != nil else { throw VaultError.notPasswordProtected }
        let salt = randomBytes(16)
        let iterations = store.kdfIterations ?? PasswordKDF.calibrate()
        let kek = try PasswordKDF.derive(password: newPassword, salt: salt, iterations: iterations)
        keys.kdf = .init(iterations: iterations, salt: salt)
        keys.wraps.password = try KeyWrap.seal(dataKey, with: kek, purpose: KeysFile.passwordPurpose)
        try store.writeKeys(keys, name: name)
    }

    /// Новый ключ восстановления; старый перестаёт работать.
    public func regenerateRecoveryKey() throws -> RecoveryKey {
        var keys = try store.readKeys(name)
        guard keys.kdf != nil else { throw VaultError.notPasswordProtected }
        let rk = RecoveryKey.random()
        keys.wraps.recovery = try KeyWrap.seal(dataKey, with: rk.kek, purpose: KeysFile.recoveryPurpose)
        try store.writeKeys(keys, name: name)
        return rk
    }

    /// Включить или пересоздать Touch ID (например, после смены отпечатков).
    public func enableTouchID() throws {
        var keys = try store.readKeys(name)
        guard keys.kdf != nil else { throw VaultError.notPasswordProtected }
        keys.wraps.touchid = try TouchID.wrap(dataKey)
        try store.writeKeys(keys, name: name)
    }

    public func disableTouchID() throws {
        var keys = try store.readKeys(name)
        keys.wraps.touchid = nil
        try store.writeKeys(keys, name: name)
    }

    public static var isTouchIDAvailable: Bool { TouchID.isAvailable }
}
