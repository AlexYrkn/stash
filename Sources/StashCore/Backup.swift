import Foundation
import GRDB

/// Бэкап сейфа (И4, И5): пакет `<имя> <ГГГГ-ММ-ДД>.stash/` в папке бэкапов — тот же сейф, тот же ключ.
/// Восстановление — перенести пакет в папку сейфов.
extension Vault {
    /// Копирует открытый сейф: `data.db` через backup API (согласованно при работающих записях) и `keys.json`.
    /// Бэкап того же дня заменяется; у сейфа остаются `keep` последних.
    @discardableResult
    public func backup(to dir: URL, day: Day, keep: Int = 14) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appending(path: "\(name) \(day.text).\(VaultStore.fileExtension)", directoryHint: .isDirectory)
        let temp = dir.appending(path: ".\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }

        var config = Configuration()
        let literal = dataKey.sqlcipherLiteral
        config.prepareDatabase { try $0.execute(sql: "PRAGMA key = \"\(literal)\"") }
        let copy = try DatabaseQueue(path: temp.appending(path: "data.db").path, configuration: config)
        try db.backup(to: copy)
        try copy.close()
        try fm.copyItem(at: store.keysURL(name), to: temp.appending(path: "keys.json"))

        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: temp, to: target)

        for old in try Self.backups(of: name, in: dir).dropLast(keep) {
            try fm.removeItem(at: dir.appending(path: "\(name) \(old.text).\(VaultStore.fileExtension)"))
        }
        return target
    }

    /// День последнего бэкапа сейфа в папке, `nil` — бэкапов нет.
    public static func lastBackup(of name: String, in dir: URL) throws -> Day? {
        try backups(of: name, in: dir).last
    }

    /// Дни бэкапов сейфа по возрастанию.
    static func backups(of name: String, in dir: URL) throws -> [Day] {
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        let prefix = name + " ", suffix = "." + VaultStore.fileExtension
        return try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
            .compactMap { try? Day(String($0.dropFirst(prefix.count).dropLast(suffix.count))) }
            .sorted()
    }
}
