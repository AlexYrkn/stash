import Foundation
import GRDB
import Testing
@testable import StashCore

@Suite struct DemoGeneratorTests {
    static let today = "2026-12-04"

    /// Содержимое всех таблиц текстом: файл зашифрован со случайной солью, поэтому сравниваем данные, а не байты.
    static func dump(_ vault: Vault) throws -> String {
        try vault.db.read { db in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'grdb_%' ORDER BY name")
            return try tables.map { table in
                let rows = try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1, 2")
                return "## \(table)\n" + rows.map(\.description).joined(separator: "\n")
            }.joined(separator: "\n")
        }
    }

    @Test func sameSeedGivesSameData() throws {
        let a = try TempStore(), b = try TempStore()
        let va = try DemoGenerator.recreate(in: a.store, today: Self.today)
        let vb = try DemoGenerator.recreate(in: b.store, today: Self.today)
        let (da, db) = (try Self.dump(va), try Self.dump(vb))
        #expect(da == db)
        #expect(da.count > 10_000)

        let c = try TempStore()
        let vc = try DemoGenerator.recreate(in: c.store, seed: 1, today: Self.today)
        #expect(try Self.dump(vc) != da)
    }

    /// Капитал на конец = капитал на начало + сбережения + эффект курса + необъяснённое (рынок), |необъяснённое| ≤ 2 % — в ₽ и в $.
    @Test(arguments: ["RUB", "USD"]) func capitalIsConsistentEveryMonth(currency: String) throws {
        let t = try TempStore()
        let vault = try DemoGenerator.recreate(in: t.store, today: Self.today)
        let d = try vault.db.read { db in
            let opening = try String.fetchOne(db, sql: "SELECT MIN(date) FROM balance_snapshot")!
            return try Ledger(db).decomposition(from: try Day(opening).next, to: try Day(Self.today), in: currency)
        }
        #expect(d.months.count == 25)   // 24 закрытых месяца + текущий
        for m in d.months {
            let (start, unexplained) = (try Money.parse(m.capitalStart, scale: 2), try Money.parse(m.unexplained, scale: 2))
            #expect(abs(unexplained) * 50 <= start, "\(m.month): необъяснённое \(m.unexplained) \(currency) при капитале \(m.capitalStart)")
        }
    }

    @Test func failedPopulateLeavesNoVault() throws {
        let t = try TempStore()
        #expect(throws: (any Error).self) { try DemoGenerator.recreate(in: t.store, today: "не дата") }
        #expect(!t.store.exists(DemoGenerator.vaultName))
    }

    @Test func demoMarketTargetsAreHeldAndReadyForRefresh() throws {
        let t = try TempStore()
        let vault = try DemoGenerator.recreate(in: t.store, today: Self.today)
        let today = try Day(Self.today)
        try vault.db.read { db in
            let targets = try Market.targets(db, today: today, only: nil)
            #expect(Set(targets.filter { $0.source == "tinvest" }.map(\.name)) == ["ОФЗ 26238", "ЛУКОЙЛ"])
            #expect(Set(targets.filter { $0.source == "coingecko" }.map(\.key)) == ["bitcoin", "ethereum"])
            let holdings = try [Portfolio.Group.securities, .crypto].flatMap {
                try Portfolio.summary(db, group: $0, from: today.monthStart(), to: today, in: "RUB").holdings
            }
            #expect(Set(targets.map(\.id)).isSubset(of: Set(holdings.map(\.instrumentId))))
            #expect(targets.allSatisfy { $0.from == today.previous })
            #expect(try TInvest.storedToken(db) == nil)
            #expect(try Int.fetchOne(db, sql: """
                SELECT count(*) FROM payout JOIN instrument ON instrument.id = payout.instrument_id
                WHERE instrument.source <> 'manual'
                """) == 0)
        }
    }

    @Test func recreateReplacesExistingDemo() throws {
        let t = try TempStore()
        let first = try DemoGenerator.recreate(in: t.store, today: Self.today)
        try first.db.write { try $0.execute(sql: "DELETE FROM operation") }
        try first.close()
        let second = try DemoGenerator.recreate(in: t.store, today: Self.today)
        #expect(try second.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM operation") }! > 1_000)
    }
}
