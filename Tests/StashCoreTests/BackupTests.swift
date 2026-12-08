import Foundation
import GRDB
import Testing
@testable import StashCore

@Suite struct BackupTests {
    @Test func backupOpensAsVaultWithSamePassword() throws {
        let t = try TempStore()
        let (v, _) = try t.store.create(name: "Личный", password: "pw")
        try v.db.write { try $0.execute(sql: "INSERT INTO account (name, class, currency) VALUES ('Карта', 'bank', 'RUB')") }
        let dir = t.store.root.appending(path: "Backups")

        let url = try v.backup(to: dir, day: Day(y: 2026, m: 12, d: 6))
        #expect(url.lastPathComponent == "Личный 2026-12-06.stash")
        try v.close()

        // Восстановление — пакет из папки бэкапов в папке сейфов.
        try FileManager.default.copyItem(at: url, to: t.store.url(for: "Копия"))
        let copy = try t.store.open(name: "Копия", password: "pw")
        #expect(try copy.db.read { try String.fetchOne($0, sql: "SELECT name FROM account") } == "Карта")
        try copy.close()
    }

    @Test func sameDayReplacesAndOldOnesRotate() throws {
        let t = try TempStore()
        let (v, _) = try t.store.create(name: "Личный", password: nil)
        let dir = t.store.root.appending(path: "Backups")
        for d in 1...5 { try v.backup(to: dir, day: Day(y: 2026, m: 12, d: d), keep: 3) }
        try v.backup(to: dir, day: Day(y: 2026, m: 12, d: 5), keep: 3)
        // Чужой сейф в той же папке не трогаем.
        try FileManager.default.createDirectory(at: dir.appending(path: "Другой 2026-01-01.stash"), withIntermediateDirectories: true)

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["Другой 2026-01-01.stash", "Личный 2026-12-03.stash", "Личный 2026-12-04.stash", "Личный 2026-12-05.stash"])
        #expect(try Vault.lastBackup(of: "Личный", in: dir) == Day(y: 2026, m: 12, d: 5))
        #expect(try Vault.lastBackup(of: "Нет", in: dir) == nil)
        try v.close()
    }
}
