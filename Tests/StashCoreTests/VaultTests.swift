import Foundation
import GRDB
import Testing
@testable import StashCore

/// Временная папка сейфов + быстрый KDF (калибровка на 0,5 с в тестах ни к чему).
struct TempStore: ~Copyable {
    let store: VaultStore
    init() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stash-tests-\(UUID().uuidString)")
        store = VaultStore(root: root, kdfIterations: 1_000)
    }
    deinit { try? FileManager.default.removeItem(at: store.root) }
}

@Suite struct VaultTests {
    @Test func createCloseOpenWithPassword() throws {
        let t = try TempStore()
        let (v, rk) = try t.store.create(name: "Личный", password: "correct horse")
        #expect(rk != nil)
        try v.db.write { try $0.execute(sql: "INSERT INTO account (name, class, currency) VALUES ('Карта', 'bank', 'RUB')") }
        try v.close()

        let v2 = try t.store.open(name: "Личный", password: "correct horse")
        #expect(try v2.db.read { try String.fetchOne($0, sql: "SELECT name FROM account") } == "Карта")
        try v2.close()
    }

    @Test func wrongPasswordDoesNotOpen() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "right").0.close()
        #expect(throws: VaultError.wrongPassword) { try t.store.open(name: "Личный", password: "wrong") }
    }

    @Test func passwordIsUnicodeNormalized() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "ёлка").0.close() // NFC
        let decomposed = "ёлка".decomposedStringWithCanonicalMapping   // е + U+0308
        #expect(decomposed.unicodeScalars.count != "ёлка".unicodeScalars.count)
        try t.store.open(name: "Личный", password: decomposed).close()
    }

    @Test func recoveryKeyOpensAndResetsPassword() throws {
        let t = try TempStore()
        let (v, rk) = try t.store.create(name: "Личный", password: "old")
        try v.close()
        let typed = try #require(RecoveryKey(parsing: rk!.display.lowercased().replacingOccurrences(of: "-", with: " ")))

        let v2 = try t.store.open(name: "Личный", recoveryKey: typed)
        try v2.changePassword(to: "new")
        try v2.close()

        #expect(throws: VaultError.wrongPassword) { try t.store.open(name: "Личный", password: "old") }
        try t.store.open(name: "Личный", password: "new").close()
    }

    @Test func wrongRecoveryKeyFails() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        #expect(throws: VaultError.wrongRecoveryKey) { try t.store.open(name: "Личный", recoveryKey: .random()) }
    }

    @Test func regeneratedRecoveryKeyReplacesOld() throws {
        let t = try TempStore()
        let (v, old) = try t.store.create(name: "Личный", password: "p")
        let new = try v.regenerateRecoveryKey()
        try v.close()
        #expect(throws: VaultError.wrongRecoveryKey) { try t.store.open(name: "Личный", recoveryKey: old!) }
        try t.store.open(name: "Личный", recoveryKey: new).close()
    }

    @Test func changePasswordKeepsDatabaseFileBytes() throws {
        let t = try TempStore()
        let (v, _) = try t.store.create(name: "Личный", password: "old")
        try v.close()
        let before = try Data(contentsOf: t.store.dataURL("Личный"))
        let v2 = try t.store.open(name: "Личный", password: "old")
        try v2.changePassword(to: "new")
        try v2.close()
        // checkpoint при закрытии может переписать страницы; сравниваем только заголовок-соль SQLCipher
        let after = try Data(contentsOf: t.store.dataURL("Личный"))
        #expect(before.prefix(16) == after.prefix(16))
        #expect(FileManager.default.fileExists(atPath: t.store.keysURL("Личный").appendingPathExtension("bak").path))
    }

    @Test func databaseFileIsEncrypted() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        let head = try Data(contentsOf: t.store.dataURL("Личный")).prefix(16)
        #expect(!head.starts(with: Data("SQLite format 3".utf8)))
    }

    @Test func unprotectedVaultOpensWithoutPassword() throws {
        let t = try TempStore()
        let (v, rk) = try t.store.create(name: "Демо", password: nil)
        #expect(rk == nil)
        #expect(v.protection == .none)
        try v.close()
        try t.store.openUnprotected(name: "Демо").close()
        #expect(throws: VaultError.notPasswordProtected) { try t.store.open(name: "Демо", password: "x") }
        // демо тоже зашифрован (Р9)
        let head = try Data(contentsOf: t.store.dataURL("Демо")).prefix(16)
        #expect(!head.starts(with: Data("SQLite format 3".utf8)))
    }

    @Test func protectedVaultRefusesUnprotectedOpen() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        #expect(throws: VaultError.passwordProtected) { try t.store.openUnprotected(name: "Личный") }
    }

    @Test func missingOrCorruptKeysFile() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        let keys = t.store.keysURL("Личный")
        let data = try Data(contentsOf: t.store.dataURL("Личный"))

        try Data("{ not json".utf8).write(to: keys)
        #expect(throws: VaultError.keysCorrupt("не читается JSON")) { try t.store.open(name: "Личный", password: "p") }

        try FileManager.default.removeItem(at: keys)
        #expect(throws: VaultError.keysMissing) { try t.store.open(name: "Личный", password: "p") }
        #expect(try Data(contentsOf: t.store.dataURL("Личный")) == data) // данные не тронуты
    }

    @Test func createRejectsDuplicatesAndBadNames() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        #expect(throws: VaultError.alreadyExists("Личный")) { try t.store.create(name: "Личный", password: "p") }
        for bad in ["", " x", ".hidden", "a/b", "a:b"] {
            #expect(throws: VaultError.invalidName) { try t.store.create(name: bad, password: "p") }
        }
        #expect(throws: VaultError.notFound("Нет")) { try t.store.open(name: "Нет", password: "p") }
    }

    @Test func listShowsVaults() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        try t.store.create(name: "Демо", password: nil).0.close()
        let list = try t.store.list()
        #expect(list.map(\.name) == ["Демо", "Личный"])
        #expect(list.map(\.protection) == [.none, .password])
        #expect(list.allSatisfy { !$0.touchIDEnabled && $0.sizeBytes > 0 })
    }

    @Test func migrationIsIdempotentAndSchemaComplete() throws {
        let t = try TempStore()
        try t.store.create(name: "Личный", password: "p").0.close()
        let v = try t.store.open(name: "Личный", password: "p")
        let tables = try v.db.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'grdb_%' ORDER BY name") }
        #expect(tables == ["account", "balance_snapshot", "batch", "category", "currency", "fx_rate", "holdings_snapshot",
                           "instrument", "operation", "operation_tag", "payout", "period_entry", "period_entry_tag",
                           "planned", "position", "price", "rule", "setting", "tag"])
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM currency") } == 6)
        #expect(try v.db.read { try Bool.fetchOne($0, sql: "PRAGMA foreign_keys") } == true)
        try v.close()
    }

    @Test func batchUndoCascades() throws {
        let t = try TempStore()
        let (v, _) = try t.store.create(name: "Личный", password: "p")
        try v.db.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, name, class, currency) VALUES (1, 'Карта', 'bank', 'RUB');
                INSERT INTO batch (id, kind, source_file, sha256, created_at) VALUES (7, 'ops', 'nov.pdf', 'x', '2026-12-01');
                INSERT INTO operation (date, amount_minor, currency, account_id, kind, batch_id) VALUES ('2026-11-02', -50000, 'RUB', 1, 'expense', 7);
                INSERT INTO operation (date, amount_minor, currency, account_id, kind) VALUES ('2026-11-03', -100, 'RUB', 1, 'expense');
                DELETE FROM batch WHERE id = 7;
                """)
        }
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM operation") } == 1)
        try v.close()
    }
}

@Suite struct CryptoTests {
    @Test func base32RoundTrip() {
        for n in [0, 1, 5, 31, 32] {
            let d = randomBytes(n)
            #expect(Base32.decode(Base32.encode(d)) == d)
        }
    }

    @Test func recoveryKeyDisplayParses() throws {
        let rk = RecoveryKey.random()
        #expect(rk.display.split(separator: "-").count == 13)
        #expect(RecoveryKey(parsing: rk.display) == rk)
        #expect(RecoveryKey(parsing: "not a key") == nil)
    }

    @Test func wrapPurposeIsBound() throws {
        let dk = DataKey.random()
        let kek = SymmetricKeyFixture.key
        let box = try KeyWrap.seal(dk, with: kek, purpose: KeysFile.passwordPurpose)
        #expect(KeyWrap.open(box, with: kek, purpose: KeysFile.passwordPurpose)?.bytes == dk.bytes)
        #expect(KeyWrap.open(box, with: kek, purpose: KeysFile.recoveryPurpose) == nil)
    }

    @Test func calibratedIterationsRespectMinimum() {
        #expect(PasswordKDF.calibrate(milliseconds: 1) >= PasswordKDF.minimumIterations)
    }
}

import CryptoKit
enum SymmetricKeyFixture { static let key = SymmetricKey(size: .bits256) }
