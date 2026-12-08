import Foundation
import GRDB
import Testing
@testable import StashCore

/// Дата из текста для тестов.
func D(_ text: String) -> Day { try! Day(text) }

/// Временный сейф с короткими вставками. Числа выдуманные.
final class Book {
    let vault: Vault

    init(_ store: VaultStore) throws { vault = try store.create(name: "Тест", password: nil).0 }
    deinit { try? vault.close() }

    func run(_ sql: String, _ arguments: StatementArguments = []) throws {
        try vault.db.write { try $0.execute(sql: sql, arguments: arguments) }
    }

    @discardableResult
    func account(_ name: String, _ cls: String = "bank", _ currency: String = "RUB", archived: Bool = false) throws -> Int64 {
        try vault.db.write { db in
            try db.execute(sql: "INSERT INTO account (name, class, currency, archived) VALUES (?, ?, ?, ?)",
                           arguments: [name, cls, currency, archived])
            return db.lastInsertedRowID
        }
    }

    @discardableResult
    func category(_ name: String, _ kind: String, group: String = "Группа") throws -> Int64 {
        try vault.db.write { db in
            try db.execute(sql: "INSERT INTO category (name, kind, group_name) VALUES (?, ?, ?)", arguments: [name, kind, group])
            return db.lastInsertedRowID
        }
    }

    func op(_ date: String, _ minor: Int64, _ currency: String = "RUB", account: Int64, category: Int64? = nil, kind: String) throws {
        try run("INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind) VALUES (?, ?, ?, ?, ?, ?)",
                [date, minor, currency, account, category, kind])
    }

    func snapshot(_ account: Int64, _ date: String, _ minor: Int64) throws {
        try run("INSERT INTO balance_snapshot (account_id, date, amount_minor) VALUES (?, ?, ?)", [account, date, minor])
    }

    func fx(_ date: String, _ rate: Double, _ currency: String = "USD") throws {
        try run("INSERT INTO fx_rate (date, currency, rate) VALUES (?, ?, ?)", [date, currency, rate])
    }

    func period(from: String, to: String, category: Int64, _ minor: Int64, _ currency: String = "RUB") throws {
        try run("INSERT INTO period_entry (from_date, to_date, category_id, amount_minor, currency) VALUES (?, ?, ?, ?, ?)",
                [from, to, category, minor, currency])
    }

    @discardableResult
    func ledger<T>(_ body: (Ledger) throws -> T) throws -> T {
        try vault.db.read { try body(Ledger($0)) }
    }
}

@Suite struct LedgerTests {
    @Test func balanceWithoutSnapshotSumsAllOperations() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.op("2026-01-05", 100_000, account: a, kind: "income")
        try b.op("2026-01-10", -20_000, account: a, kind: "expense")
        try b.ledger { l throws in
            #expect(try l.balance(accountID: a, on: D("2026-01-04")) == 0)
            #expect(try l.balance(accountID: a, on: D("2026-01-05")) == 100_000)
            #expect(try l.balance(accountID: a, on: D("2026-01-31")) == 80_000)
        }
    }

    @Test func balanceWithSnapshotIgnoresOperationsUpToIt() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.op("2026-01-05", 100_000, account: a, kind: "income")   // до сверки
        try b.op("2026-01-08", -5_000, account: a, kind: "expense")   // в день сверки: уже учтена в ней
        try b.snapshot(a, "2026-01-08", 500_000)
        try b.op("2026-01-10", -20_000, account: a, kind: "expense")
        try b.ledger { l throws in
            #expect(try l.balance(accountID: a, on: D("2026-01-07")) == 100_000)   // сверка ещё не наступила
            #expect(try l.balance(accountID: a, on: D("2026-01-08")) == 500_000)
            #expect(try l.balance(accountID: a, on: D("2026-01-09")) == 500_000)
            #expect(try l.balance(accountID: a, on: D("2026-01-10")) == 480_000)
        }
    }

    @Test func balanceUsesLatestSnapshotOnOrBefore() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.snapshot(a, "2026-01-31", 100_000)
        try b.snapshot(a, "2026-02-28", 300_000)
        try b.op("2026-02-10", 1_000, account: a, kind: "income")
        try b.ledger { l throws in
            #expect(try l.balance(accountID: a, on: D("2026-02-15")) == 101_000)
            #expect(try l.balance(accountID: a, on: D("2026-03-05")) == 300_000)
        }
    }

    @Test func rateTakesLastKnownAcrossWeekend() throws {
        let t = try TempStore(), b = try Book(t.store)
        try b.fx("2026-11-27", 80)   // пятница
        try b.fx("2026-11-30", 82)   // понедельник
        try b.ledger { l throws in
            #expect(try l.rate("USD", on: D("2026-11-27")) == 80)
            #expect(try l.rate("USD", on: D("2026-11-28")) == 80)
            #expect(try l.rate("USD", on: D("2026-11-29")) == 80)
            #expect(try l.rate("USD", on: D("2026-11-30")) == 82)
            #expect(try l.rate("USD", on: D("2027-02-01")) == 82)
            #expect(try l.rate("RUB", on: D("2000-01-01")) == 1)
        }
    }

    @Test func missingRateIsNoFX() throws {
        let t = try TempStore(), b = try Book(t.store)
        try b.fx("2026-11-27", 80)
        try b.ledger { l throws in
            #expect(throws: APIError(.noFX, "Нет курса USD на 2026-11-26 или раньше")) { try l.rate("USD", on: D("2026-11-26")) }
        }
        let usd = try b.account("Валюта", "cash", "USD")
        try b.snapshot(usd, "2026-11-20", 10_000)
        try b.ledger { l throws in
            #expect(throws: APIError.self) { try l.capital(on: D("2026-11-26"), in: "RUB") }
            #expect(try l.capital(on: D("2026-11-27"), in: "RUB") == 800_000)
        }
    }

    @Test func zeroBalanceNeedsNoRate() throws {
        let t = try TempStore(), b = try Book(t.store)
        let rub = try b.account("Карта")
        try b.account("Валюта", "cash", "USD")
        try b.snapshot(rub, "2026-01-31", 1_000)
        try b.ledger { l throws in #expect(try l.capital(on: D("2026-01-31"), in: "RUB") == 1_000) }
    }

    @Test func capitalIncludesArchivedAccounts() throws {
        let t = try TempStore(), b = try Book(t.store)
        let card = try b.account("Карта")
        let old = try b.account("Старый доллар", "cash", "USD", archived: true)
        try b.snapshot(card, "2026-11-30", 100_000)
        try b.snapshot(old, "2026-11-30", 1_000)
        try b.fx("2026-11-30", 80)
        try b.ledger { l throws in
            #expect(try l.capital(on: D("2026-11-30"), in: "RUB") == 180_000)   // 1000.00 + 10.00 × 80
            #expect(try l.capital(on: D("2026-11-30"), in: "USD") == 2_250)     // 1000.00 / 80 + 10.00
        }
    }

    @Test func capitalRoundsEachAccountThenSums() throws {
        let t = try TempStore(), b = try Book(t.store)
        // 1 коп. при курсе 1/79,5: каждый счёт 0,01258… коп. → 0; сумма не должна набежать.
        for i in 0..<3 { try b.snapshot(try b.account("Рубли \(i)"), "2026-11-30", 1) }
        try b.fx("2026-11-30", 79.5)
        try b.ledger { l throws in #expect(try l.capital(on: D("2026-11-30"), in: "USD") == 0) }
    }

    @Test func reportingCurrencyMustBeRubOrUsd() throws {
        let t = try TempStore(), b = try Book(t.store)
        try b.ledger { l throws in
            #expect(throws: APIError.self) { try l.capital(on: D("2026-11-30"), in: "BTC") }
            #expect(throws: APIError.self) { try l.report(from: D("2026-11-01"), to: D("2026-11-30"), in: "EUR") }
        }
    }

    @Test func reversedRangeIsAnError() throws {
        let t = try TempStore(), b = try Book(t.store)
        try b.ledger { l throws in
            #expect(throws: APIError.self) { try l.report(from: D("2026-11-30"), to: D("2026-11-01"), in: "RUB") }
            #expect(throws: APIError.self) { try l.decomposition(from: D("2026-11-30"), to: D("2026-11-01"), in: "RUB") }
        }
    }
}
