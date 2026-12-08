import Foundation
import GRDB
import Testing
@testable import StashCore

/// Ручной ввод ⌘K. Сейф — `makeVault` (Карта/Наличные ₽, Доллары $, «Еда», «Зарплата», тег «отпуск»), числа выдуманные.
@Suite struct ManualTests {
    let today = D("2026-12-05")

    private func vault(_ t: borrowing TempStore) throws -> Vault {
        let v = try makeVault(t)
        try v.db.write { db in
            try db.execute(sql: "INSERT INTO fx_rate (date, currency, rate) VALUES ('2026-11-01', 'USD', 80.0)")
        }
        return v
    }

    private func add(_ v: Vault, _ entry: ManualEntry) throws -> ManualReceipt {
        try v.db.write { try Manual.add($0, entry) }
    }

    private func rows(_ v: Vault) throws -> [Int] {
        try v.db.read { db in
            try ["operation", "operation_tag", "balance_snapshot", "planned", "account", "batch"].map {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1
            }
        }
    }

    private func balance(_ v: Vault, _ name: String, _ day: String = "2026-12-05") throws -> Int64 {
        try v.db.read { db in
            let id = try Int64.fetchOne(db, sql: "SELECT id FROM account WHERE name = ?", arguments: [name])!
            return try Ledger(db).balance(accountID: id, on: D(day))
        }
    }

    private func expense(_ amount: String = "150.50", account: String = "Карта", category: String = "Еда", tag: String? = nil) -> ManualEntry {
        .expense(date: D("2026-12-04"), account: account, amount: amount, category: category, merchant: "Лавка", note: "хлеб", tag: tag)
    }

    private func expectBad(_ v: Vault, _ entry: ManualEntry, _ code: APIError.Code, sourceLocation: SourceLocation = #_sourceLocation) throws {
        func failure(_ body: () throws -> Void) -> APIError.Code? {
            do { try body() } catch let e as APIError { return e.code } catch { return nil }
            return nil
        }
        let before = try rows(v)
        #expect(failure { _ = try v.db.write { try Manual.add($0, entry) } } == code, "add \(entry)", sourceLocation: sourceLocation)
        #expect(failure { _ = try v.db.read { try Manual.preview($0, entry, today: today) } } == code, "preview \(entry)", sourceLocation: sourceLocation)
        #expect(try rows(v) == before, sourceLocation: sourceLocation)
    }

    // MARK: Добавление

    @Test func expenseWritesNegativeOperationWithTag() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, expense(tag: "отпуск"))
        #expect(receipt.operations.count == 1)
        try v.db.read { db in
            let r = try Row.fetchOne(db, sql: "SELECT * FROM operation WHERE id = ?", arguments: [receipt.operations[0]])!
            #expect(r["amount_minor"] as Int64 == -15050)
            #expect(r["kind"] as String == "expense")
            #expect(r["currency"] as String == "RUB")
            #expect(r["batch_id"] as Int64? == nil)
            #expect(r["merchant"] as String? == "Лавка")
            #expect(r["note"] as String? == "хлеб")
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM operation_tag WHERE operation_id = ?", arguments: [receipt.operations[0]]) == 1)
        }
        #expect(try balance(v, "Карта") == -15050)
    }

    @Test func incomeWritesPositiveOperation() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, .income(date: D("2026-12-01"), account: "Карта", amount: "1000", category: "Зарплата", merchant: nil, note: nil))
        try v.db.read { db in
            let r = try Row.fetchOne(db, sql: "SELECT * FROM operation WHERE id = ?", arguments: [receipt.operations[0]])!
            #expect(r["amount_minor"] as Int64 == 100000)
            #expect(r["kind"] as String == "income")
            #expect(r["batch_id"] as Int64? == nil)
        }
    }

    @Test func balanceAddsSnapshot() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, .balance(date: D("2026-12-04"), account: "Доллары", amount: "12.34"))
        #expect(receipt.snapshots.count == 1)
        #expect(receipt.replacedSnapshot == nil)
        #expect(try balance(v, "Доллары") == 1234)
    }

    @Test func balanceReplacesExistingSnapshotOnSameDate() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "500"))
        let receipt = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "700"))
        #expect(receipt.replacedSnapshot?.amountMinor == 50000)
        #expect(try rows(v)[2] == 1)
        #expect(try balance(v, "Карта") == 70000)
    }

    @Test func balanceCreatesNewAccountWithSnapshotAndUndoRemovesIt() throws {
        let t = try TempStore(); let v = try vault(t)
        let before = try rows(v)
        let entry = ManualEntry.balance(date: D("2026-12-04"), account: "Вклад", amount: "1000",
                                        newAccount: .init(accountClass: "deposit", currency: "USD"))
        let preview = try v.db.read { try Manual.preview($0, entry, today: today) }
        #expect(preview.accounts == [.init(account: "Вклад", currency: "USD", before: "0.00", after: "1000.00")])
        #expect(preview.notes == ["Новый счёт «Вклад»"])
        #expect(preview.capitalAfter == "80000.00")

        let receipt = try add(v, entry)
        #expect(receipt.accounts.count == 1)
        try v.db.read { db in
            let acc = try Row.fetchOne(db, sql: "SELECT class, currency FROM account WHERE name = 'Вклад'")!
            #expect(acc["class"] as String == "deposit" && acc["currency"] as String == "USD")
        }
        #expect(try balance(v, "Вклад") == 100000)

        try v.db.write { try Manual.undo($0, receipt) }
        #expect(try rows(v) == before)
    }

    @Test func debtIssuedCreatesReceivableAccountAndTransfer() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, .debt(date: D("2026-12-04"), from: "Доллары", person: "Дима", amount: "50", returned: false, note: "до зарплаты"))
        #expect(receipt.accounts.count == 1)
        try v.db.read { db in
            let acc = try Row.fetchOne(db, sql: "SELECT class, currency FROM account WHERE name = 'Дима'")!
            #expect(acc["class"] as String == "receivable")
            #expect(acc["currency"] as String == "USD")
            let ops = try Row.fetchAll(db, sql: "SELECT * FROM operation ORDER BY id")
            #expect(ops.count == 2)
            #expect(ops.map { $0["kind"] as String } == ["transfer", "transfer"])
            #expect(ops.map { $0["amount_minor"] as Int64 } == [-5000, 5000])
            #expect(ops.map { $0["link_id"] as Int64? } == [receipt.operations[0], receipt.operations[0]])
            #expect(ops.allSatisfy { ($0["batch_id"] as Int64?) == nil && ($0["category_id"] as Int64?) == nil })
        }
        #expect(try balance(v, "Дима") == 5000)
        #expect(try balance(v, "Доллары") == -5000)
    }

    @Test func debtReturnedReversesDirectionOnExistingAccount() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .debt(date: D("2026-12-01"), from: "Карта", person: "Дима", amount: "300", returned: false, note: nil))
        let receipt = try add(v, .debt(date: D("2026-12-04"), from: "Карта", person: "Дима", amount: "100", returned: true, note: nil))
        #expect(receipt.accounts.isEmpty)
        #expect(try balance(v, "Дима") == 20000)
        #expect(try balance(v, "Карта") == -20000)
    }

    @Test func transferSameCurrencyDefaultsAmountTo() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, .transfer(date: D("2026-12-04"), from: "Карта", to: "Наличные", amount: "200", amountTo: nil, note: nil))
        #expect(receipt.operations.count == 2)
        #expect(try balance(v, "Карта") == -20000)
        #expect(try balance(v, "Наличные") == 20000)
        try v.db.read { db in
            let links = try Int64.fetchAll(db, sql: "SELECT link_id FROM operation ORDER BY id")
            #expect(links == [receipt.operations[0], receipt.operations[0]])
        }
    }

    @Test func transferAcrossCurrencies() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .transfer(date: D("2026-12-04"), from: "Карта", to: "Доллары", amount: "8000", amountTo: "99.50", note: nil))
        #expect(try balance(v, "Карта") == -800000)
        #expect(try balance(v, "Доллары") == 9950)
    }

    @Test func plannedOnceAndMonthly() throws {
        let t = try TempStore(); let v = try vault(t)
        let once = try add(v, .planned(name: "Отпуск", kind: "expense", category: "Еда", amount: "5000", currency: "RUB",
                                       schedule: "once", date: D("2027-01-10"), dayOfMonth: 5, tag: "отпуск"))
        let monthly = try add(v, .planned(name: "Аванс", kind: "income", category: nil, amount: "100.25", currency: "USD",
                                          schedule: "monthly", date: D("2027-01-10"), dayOfMonth: 25, tag: nil))
        try v.db.read { db in
            let a = try Row.fetchOne(db, sql: "SELECT * FROM planned WHERE id = ?", arguments: [once.planned[0]])!
            #expect(a["amount_minor"] as Int64 == 500000)
            #expect(a["date"] as String? == "2027-01-10")
            #expect(a["day_of_month"] as Int? == nil)
            #expect(a["source"] as String == "plan")
            #expect(a["batch_id"] as Int64? == nil)
            #expect(a["tag_id"] as Int64? != nil)
            let b = try Row.fetchOne(db, sql: "SELECT * FROM planned WHERE id = ?", arguments: [monthly.planned[0]])!
            #expect(b["amount_minor"] as Int64 == 10025)
            #expect(b["date"] as String? == nil)
            #expect(b["day_of_month"] as Int? == 25)
        }
    }

    // MARK: Превью

    @Test func previewWritesNothingAndShowsBeforeAfter() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .balance(date: D("2026-12-01"), account: "Карта", amount: "1000"))
        _ = try add(v, .balance(date: D("2026-12-01"), account: "Доллары", amount: "10"))
        let before = try rows(v)
        let p = try v.db.read { try Manual.preview($0, expense("150.50"), today: today) }
        #expect(try rows(v) == before)
        #expect(p.accounts == [.init(account: "Карта", currency: "RUB", before: "1000.00", after: "849.50")])
        #expect(p.capitalBefore == "1800.00")
        #expect(p.capitalAfter == "1649.50")
        #expect(p.notes.isEmpty)

        // Совпадает с тем, что получится после записи.
        _ = try add(v, expense("150.50"))
        let capital = try v.db.read { try Ledger($0).capital(on: today, in: "RUB") }
        #expect(Money.format(capital, scale: 2) == p.capitalAfter)
    }

    @Test func previewFutureDateUsesEntryDate() throws {
        let t = try TempStore(); let v = try vault(t)
        let p = try v.db.read {
            try Manual.preview($0, .income(date: D("2026-12-20"), account: "Карта", amount: "10", category: "Зарплата", merchant: nil, note: nil),
                               today: today)
        }
        #expect(p.accounts.first?.after == "10.00")
    }

    @Test func previewDebtNotesNewAccountAndSnapshotReplacement() throws {
        let t = try TempStore(); let v = try vault(t)
        let debt = try v.db.read {
            try Manual.preview($0, .debt(date: D("2026-12-04"), from: "Карта", person: "Дима", amount: "100", returned: false, note: nil), today: today)
        }
        #expect(debt.notes == ["Новый счёт «Дима» (мне должны)"])
        #expect(debt.accounts.map(\.account) == ["Карта", "Дима"])
        #expect(debt.accounts.map(\.after) == ["-100.00", "100.00"])
        #expect(debt.capitalBefore == debt.capitalAfter)

        _ = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "500"))
        let replace = try v.db.read { try Manual.preview($0, .balance(date: D("2026-12-04"), account: "Карта", amount: "700"), today: today) }
        #expect(replace.notes == ["Заменит сверку на 2026-12-04 (было 500.00)"])
        #expect(replace.accounts == [.init(account: "Карта", currency: "RUB", before: "500.00", after: "700.00")])
    }

    @Test func previewOperationOlderThanSnapshotDoesNotChangeBalance() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "500"))
        let p = try v.db.read {
            try Manual.preview($0, .expense(date: D("2026-12-01"), account: "Карта", amount: "10", category: "Еда", merchant: nil, note: nil, tag: nil),
                               today: today)
        }
        #expect(p.accounts.first?.before == "500.00")
        #expect(p.accounts.first?.after == "500.00")
    }

    // MARK: Отмена

    @Test func undoRestoresExactState() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .balance(date: D("2026-12-01"), account: "Карта", amount: "500"))
        let before = try rows(v)
        let cardBefore = try balance(v, "Карта")

        let entries: [ManualEntry] = [
            expense(tag: "отпуск"),
            .income(date: D("2026-12-04"), account: "Карта", amount: "1", category: "Зарплата", merchant: nil, note: nil),
            .debt(date: D("2026-12-04"), from: "Карта", person: "Дима", amount: "100", returned: false, note: nil),
            .transfer(date: D("2026-12-04"), from: "Карта", to: "Наличные", amount: "10", amountTo: nil, note: nil),
            .planned(name: "План", kind: "income", category: nil, amount: "1", currency: "RUB", schedule: "monthly", date: nil, dayOfMonth: 1, tag: nil),
            .balance(date: D("2026-12-01"), account: "Карта", amount: "900"),
        ]
        for entry in entries {
            let receipt = try add(v, entry)
            try v.db.write { try Manual.undo($0, receipt) }
            #expect(try rows(v) == before, "\(entry)")
            #expect(try balance(v, "Карта") == cardBefore, "\(entry)")
        }
        try v.db.read { db in
            let snapshot = try Row.fetchOne(db, sql: "SELECT amount_minor FROM balance_snapshot")!
            #expect(snapshot["amount_minor"] as Int64 == 50000)
        }
    }

    @Test func undoKeepsCreatedAccountThatGotMoreHistory() throws {
        let t = try TempStore(); let v = try vault(t)
        let receipt = try add(v, .debt(date: D("2026-12-04"), from: "Карта", person: "Дима", amount: "100", returned: false, note: nil))
        _ = try add(v, .balance(date: D("2026-12-05"), account: "Дима", amount: "100"))
        try v.db.write { try Manual.undo($0, receipt) }
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM account WHERE name = 'Дима'") } == 1)
    }

    @Test func receiptRoundTripsThroughJSON() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "500"))
        let receipt = try add(v, .balance(date: D("2026-12-04"), account: "Карта", amount: "900"))
        let decoded = try JSONDecoder().decode(ManualReceipt.self, from: JSONEncoder().encode(receipt))
        #expect(decoded == receipt)
        let entry = expense(tag: "отпуск")
        #expect(try JSONDecoder().decode(ManualEntry.self, from: JSONEncoder().encode(entry)) == entry)
    }

    // MARK: Проверки

    @Test func validations() throws {
        let t = try TempStore(); let v = try vault(t)
        try v.db.write { try Dictionaries.archiveAccount($0, name: "Наличные") }
        let day = D("2026-12-04")

        try expectBad(v, expense(account: "Нет"), .notFound)
        try expectBad(v, expense(category: "Нет"), .notFound)
        try expectBad(v, expense(category: "Зарплата"), .badInput)           // доходная категория для траты
        try expectBad(v, expense(tag: "нет"), .notFound)
        try expectBad(v, expense("-5"), .badInput)                           // знак задаёт тип
        try expectBad(v, expense("0"), .badInput)
        try expectBad(v, expense("1.234"), .badInput)                        // больше знаков, чем у валюты
        try expectBad(v, expense("abc"), .badInput)
        try expectBad(v, expense(account: "Наличные"), .badInput)            // архивный
        try expectBad(v, .income(date: day, account: "Карта", amount: "5", category: "Еда", merchant: nil, note: nil), .badInput)
        try expectBad(v, .balance(date: day, account: "Нет", amount: "5"), .notFound)
        try expectBad(v, .balance(date: day, account: "Наличные", amount: "5"), .badInput)
        try expectBad(v, .balance(date: day, account: "Карта", amount: "5", newAccount: .init(accountClass: "bank", currency: "RUB")), .conflict)
        try expectBad(v, .balance(date: day, account: " ", amount: "5", newAccount: .init(accountClass: "bank", currency: "RUB")), .badInput)
        try expectBad(v, .balance(date: day, account: "Новый", amount: "5", newAccount: .init(accountClass: "nope", currency: "RUB")), .badInput)
        try expectBad(v, .balance(date: day, account: "Новый", amount: "5", newAccount: .init(accountClass: "bank", currency: "XYZ")), .notFound)
        try expectBad(v, .transfer(date: day, from: "Карта", to: "Карта", amount: "5", amountTo: nil, note: nil), .badInput)
        try expectBad(v, .transfer(date: day, from: "Карта", to: "Доллары", amount: "5", amountTo: nil, note: nil), .badInput)
        try expectBad(v, .transfer(date: day, from: "Карта", to: "Наличные", amount: "5", amountTo: nil, note: nil), .badInput)
        try expectBad(v, .transfer(date: day, from: "Карта", to: "Доллары", amount: "5", amountTo: "-1", note: nil), .badInput)
        try expectBad(v, .debt(date: day, from: "Карта", person: "Карта", amount: "5", returned: false, note: nil), .badInput)
        try expectBad(v, .debt(date: day, from: "Карта", person: "Доллары", amount: "5", returned: false, note: nil), .badInput)  // не receivable
        try expectBad(v, .debt(date: day, from: "Карта", person: " ", amount: "5", returned: false, note: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: nil, amount: "5", currency: "RUB", schedule: "once", date: nil, dayOfMonth: 3, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: nil, amount: "5", currency: "RUB", schedule: "monthly", date: day, dayOfMonth: nil, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: nil, amount: "5", currency: "RUB", schedule: "monthly", date: nil, dayOfMonth: 32, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: nil, amount: "5", currency: "RUB", schedule: "weekly", date: nil, dayOfMonth: 1, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "debt", category: nil, amount: "5", currency: "RUB", schedule: "once", date: day, dayOfMonth: nil, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: "Зарплата", amount: "5", currency: "RUB", schedule: "once", date: day, dayOfMonth: nil, tag: nil), .badInput)
        try expectBad(v, .planned(name: "П", kind: "expense", category: nil, amount: "5", currency: "XYZ", schedule: "once", date: day, dayOfMonth: nil, tag: nil), .notFound)
    }

    @Test func debtToReceivableInOtherCurrencyIsRejected() throws {
        let t = try TempStore(); let v = try vault(t)
        _ = try add(v, .debt(date: D("2026-12-01"), from: "Доллары", person: "Дима", amount: "5", returned: false, note: nil))
        try expectBad(v, .debt(date: D("2026-12-02"), from: "Карта", person: "Дима", amount: "5", returned: false, note: nil), .badInput)
    }
}
