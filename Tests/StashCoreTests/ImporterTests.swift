import Foundation
import GRDB
import Testing
@testable import StashCore

/// Сейф с выдуманным справочником: счета «Карта»/«Наличные» (RUB), «Доллары» (USD), категории «Еда» (расход),
/// «Зарплата» (доход), тег «отпуск».
func makeVault(_ t: borrowing TempStore) throws -> Vault {
    let v = try t.store.create(name: "Тест", password: nil).0
    try v.db.write { db in
        try Dictionaries.addAccount(db, name: "Карта", class: "bank", currency: "RUB")
        try Dictionaries.addAccount(db, name: "Наличные", class: "cash", currency: "RUB")
        try Dictionaries.addAccount(db, name: "Доллары", class: "cash", currency: "USD")
        try Dictionaries.addCategory(db, name: "Еда", kind: "expense", group: "Быт")
        try Dictionaries.addCategory(db, name: "Зарплата", kind: "income", group: "Работа")
        try Dictionaries.addTag(db, name: "отпуск")
    }
    return v
}

private func importFile(
    _ v: Vault, _ kind: ImportKind, _ json: String, source: String = "t.json", dryRun: Bool = false, now: Date = .now
) throws -> ImportResult {
    try v.db.write { try Importer.run($0, kind: kind, file: Data(json.utf8), source: source, dryRun: dryRun, now: now) }
}

/// Число строк во всех таблицах, куда пишет импорт.
private func rowCounts(_ v: Vault) throws -> [Int] {
    try v.db.read { db in
        try ["operation", "operation_tag", "balance_snapshot", "period_entry", "period_entry_tag", "planned", "fx_rate", "batch"].map {
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1
        }
    }
}

/// Импорт даёт ровно этот конфликт и ничего не пишет.
private func expectConflict(
    _ v: Vault, _ kind: ImportKind, _ json: String, _ code: ImportConflict.Code, section: String? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let before = try rowCounts(v)
    let result = try importFile(v, kind, json)
    #expect(result.batchId == nil, sourceLocation: sourceLocation)
    #expect(result.conflicts.map(\.code) == [code], "\(result.conflicts)", sourceLocation: sourceLocation)
    if let section { #expect(result.conflicts.first?.section == section, sourceLocation: sourceLocation) }
    #expect(try rowCounts(v) == before, sourceLocation: sourceLocation)
}

private func expectConflict(
    _ v: Vault, _ json: String, _ code: ImportConflict.Code, section: String? = nil, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    try expectConflict(v, .ops, json, code, section: section, sourceLocation: sourceLocation)
}

private func op(
    _ kind: String = "expense", amount: String = "-100.00", account: String = "Карта", currency: String = "RUB",
    date: String = "2026-11-01", category: String? = "Еда", merchant: String? = "Лавка", extra: String = ""
) -> String {
    var fields = ["\"date\": \"\(date)\"", "\"amount\": \"\(amount)\"", "\"currency\": \"\(currency)\"",
                  "\"account\": \"\(account)\"", "\"kind\": \"\(kind)\""]
    if let category { fields.append("\"category\": \"\(category)\"") }
    if let merchant { fields.append("\"merchant\": \"\(merchant)\"") }
    if !extra.isEmpty { fields.append(extra) }
    return "{" + fields.joined(separator: ", ") + "}"
}

private func ops(_ items: String...) -> String { "{\"operations\": [\(items.joined(separator: ", "))]}" }

@Suite struct ImporterTests {
    // MARK: Успех, dry-run, откат

    @Test func importWritesRowsWithBatchId() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = try importFile(v, .ops, ops(
            op(extra: "\"tags\": [\"отпуск\"], \"note\": \"n\""),
            op("income", amount: "5000.50", category: "Зарплата", merchant: nil)), source: "bank.json", now: now)
        let batchId = try #require(result.batchId)
        #expect(result.conflicts.isEmpty)
        #expect(result.counts == ["operations": 2])
        let rows = try v.db.read { try Queries.ops($0, from: Day("2026-01-01"), to: Day("2026-12-31")) }
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.batchId == batchId })
        #expect(rows[0].amount == "-100.00" && rows[0].tags == ["отпуск"] && rows[0].category == "Еда")
        #expect(rows[1].amount == "5000.50")
        let batch = try v.db.read { try Batches.list($0) }
        #expect(batch.count == 1 && batch[0].source == "bank.json" && batch[0].kind == "ops" && batch[0].sha256.count == 64)
        #expect(batch[0].createdAt == now.formatted(.iso8601) && !batch[0].undone && batch[0].counts == ["operations": 2])
    }

    @Test func dryRunWritesNothing() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let before = try rowCounts(v)
        let json = ops(op())
        let dry = try importFile(v, .ops, json, dryRun: true)
        #expect(dry.batchId == nil && dry.conflicts.isEmpty && dry.counts == ["operations": 1])
        #expect(try rowCounts(v) == before)
        // dry-run не занимает sha256: настоящий импорт того же файла проходит
        #expect(try importFile(v, .ops, json).batchId != nil)
    }

    @Test func dryRunReportsConflicts() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let result = try importFile(v, .ops, ops(op(account: "Нет такого")), dryRun: true)
        #expect(result.conflicts.map(\.code) == [.notFound])
    }

    @Test func undoRestoresDatabaseAndReimportPasses() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let before = try rowCounts(v)
        let json = ops(op(extra: "\"tags\": [\"отпуск\"]"))
        let id = try #require(try importFile(v, .ops, json).batchId)
        try v.db.write { try Batches.undo($0, id: id) }
        let after = try rowCounts(v)
        #expect(after[0...6] == before[0...6])  // партия осталась как история
        #expect(after[7] == before[7] + 1)
        let info = try v.db.read { try Batches.list($0) }
        #expect(info[0].undone && info[0].undoneAt != nil && info[0].counts.isEmpty)
        #expect(try importFile(v, .ops, json).batchId != nil)
    }

    @Test func undoTwiceIsConflict() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let id = try #require(try importFile(v, .ops, ops(op())).batchId)
        try v.db.write { try Batches.undo($0, id: id) }
        #expect(throws: APIError.self) { try v.db.write { try Batches.undo($0, id: id) } }
        do { try v.db.write { try Batches.undo($0, id: id) } } catch let e as APIError { #expect(e.code == .conflict) }
        do { try v.db.write { try Batches.undo($0, id: 999) } } catch let e as APIError { #expect(e.code == .notFound) }
    }

    @Test func showReturnsBatchRows() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let id = try #require(try importFile(v, .balances, #"{"balances": [{"date": "2026-11-30", "account": "Доллары", "amount": "12.5"}]}"#).batchId)
        let detail = try v.db.read { try Batches.show($0, id: id) }
        #expect(detail.info.kind == "balances" && detail.balances == [BalanceRow(id: 1, date: "2026-11-30", account: "Доллары", amount: "12.50", currency: "USD")])
        #expect(detail.operations.isEmpty)
    }

    // MARK: Проверки

    @Test func sameFile() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let json = ops(op())
        let id = try #require(try importFile(v, .ops, json).batchId)
        let before = try rowCounts(v)
        let again = try importFile(v, .ops, json)
        #expect(again.conflicts.first?.code == .sameFile && again.batchId == nil)  // плюс дубли операций
        #expect(try rowCounts(v) == before)
        try v.db.write { try Batches.undo($0, id: id) }
        #expect(try importFile(v, .ops, json).conflicts.isEmpty)
    }

    @Test func notFoundAccountCategoryTagCurrency() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try expectConflict(v, ops(op(account: "Нет такого")), .notFound, section: "operations")
        try expectConflict(v, ops(op(category: "Нет такой")), .notFound)
        try expectConflict(v, ops(op(extra: "\"tags\": [\"нет\"]")), .notFound)
        try expectConflict(v, ops(op(currency: "XXX")), .notFound)
    }

    @Test func badInputCases() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try expectConflict(v, ops(op(category: "Зарплата")), .badInput)                                       // категория не того вида
        try expectConflict(v, ops(op("income", amount: "10.00", category: "Еда")), .badInput)
        try expectConflict(v, ops(op(account: "Доллары")), .badInput)                                          // валюта ≠ валюте счёта
        try expectConflict(v, ops(op(amount: "100.00")), .badInput)                                            // трата > 0
        try expectConflict(v, ops(op("income", amount: "-10.00", category: "Зарплата")), .badInput)
        try expectConflict(v, ops(op("refund", amount: "-10.00", extra: "\"refund_of_op\": 1")), .badInput)
        try expectConflict(v, ops(op(category: nil)), .badInput)                                               // нет категории
        try expectConflict(v, ops(op("transfer", amount: "10.00", category: "Еда", extra: "\"link\": \"a\"")), .badInput)
        try expectConflict(v, ops(op(date: "2026-13-01")), .badInput)
        try expectConflict(v, ops(op("gift")), .badInput)
        try expectConflict(v, .periods, #"{"periods": [{"from": "2026-11-30", "to": "2026-11-01", "kind": "expense", "category": "Еда", "amount": "1", "currency": "RUB"}]}"#, .badInput)
    }

    @Test func tooManyDecimalsRejected() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try expectConflict(v, ops(op(amount: "-10.001")), .badInput)
        try expectConflict(v, .balances, #"{"balances": [{"date": "2026-11-30", "account": "Карта", "amount": "1.234"}]}"#, .badInput)
        try expectConflict(v, .migration, #"{"fx": [{"date": "2026-11-30", "currency": "USD", "rate": "1.123456789"}]}"#, .badInput)
    }

    @Test func duplicateOperation() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        _ = try importFile(v, .ops, ops(op()))
        try expectConflict(v, ops(op(extra: "\"note\": \"другой файл\"")), .duplicate)
        // другой мерчант или сумма — не дубль, allow_duplicate снимает проверку
        #expect(try importFile(v, .ops, ops(op(merchant: "Рынок"), op(amount: "-101.00"))).batchId != nil)
        #expect(try importFile(v, .ops, ops(op(extra: "\"allow_duplicate\": true"), op(extra: "\"allow_duplicate\": true"))).batchId != nil)
    }

    @Test func duplicateInsideFile() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        try expectConflict(v, ops(op(), op()), .duplicate)
    }

    @Test func duplicateSnapshot() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let one = #"{"balances": [{"date": "2026-11-30", "account": "Карта", "amount": "10"}]}"#
        _ = try importFile(v, .balances, one)
        try expectConflict(v, .balances, one.replacingOccurrences(of: "10", with: "11"), .duplicate, section: "balances")
        try expectConflict(v, .balances, #"{"balances": [{"date": "2026-10-31", "account": "Карта", "amount": "1"}, {"date": "2026-10-31", "account": "Карта", "amount": "2"}]}"#, .duplicate)
    }

    @Test func duplicatePeriodEntry() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let p = #"{"periods": [{"from": "2026-10-24", "to": "2026-11-23", "kind": "expense", "category": "Еда", "amount": "500", "currency": "RUB"}]}"#
        _ = try importFile(v, .periods, p)
        try expectConflict(v, .periods, p.replacingOccurrences(of: "500", with: "600"), .duplicate, section: "periods")
        // другой `to` — можно; доход может быть отрицательным
        let income = #"{"periods": [{"from": "2026-10-24", "to": "2026-11-23", "kind": "income", "category": "Зарплата", "amount": "-5.25", "currency": "USD"}]}"#
        #expect(try importFile(v, .periods, income).batchId != nil)
        // та же категория и `to`, но другое событие — не дубль (разовые строки листа)
        let trip = p.replacingOccurrences(of: #""currency": "RUB"}"#, with: #""currency": "RUB", "tags": ["отпуск"]}"#)
        #expect(try importFile(v, .periods, trip).batchId != nil)
        try expectConflict(v, .periods, trip.replacingOccurrences(of: "500", with: "700"), .duplicate, section: "periods")
    }

    @Test func duplicateFX() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let fx = #"{"fx": [{"date": "2026-11-30", "currency": "USD", "rate": "92.35"}]}"#
        _ = try importFile(v, .migration, fx)
        try expectConflict(v, .migration, fx.replacingOccurrences(of: "92.35", with: "93"), .duplicate, section: "fx")
    }

    @Test func badTransfer() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let out = op("transfer", amount: "-50.00", category: nil, merchant: nil, extra: "\"link\": \"a\"")
        let into = op("transfer", amount: "50.00", account: "Наличные", category: nil, merchant: nil, extra: "\"link\": \"a\"")
        try expectConflict(v, ops(out), .badTransfer)                                                       // одна нога
        try expectConflict(v, ops(out, op("transfer", amount: "50.00", category: nil, merchant: nil, extra: "\"link\": \"a\"")), .badTransfer) // один счёт
        try expectConflict(v, ops(out, into.replacingOccurrences(of: "50.00", with: "49.00")), .badTransfer) // суммы не гасятся
        try expectConflict(v, ops(out, op("transfer", amount: "-50.00", account: "Наличные", category: nil, merchant: nil, extra: "\"link\": \"a\"")), .badTransfer)
        try expectConflict(v, ops(op("transfer", amount: "-50.00", category: nil, merchant: nil)), .badTransfer) // нет link
        try expectConflict(v, ops(op(extra: "\"link\": \"a\"")), .badTransfer)                              // link у траты
    }

    @Test func transferPairGetsLinkId() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let out = op("transfer", amount: "-100.00", category: nil, merchant: nil, extra: "\"link\": \"a\"")
        let into = op("transfer", amount: "1.10", account: "Доллары", currency: "USD", category: nil, merchant: nil, extra: "\"link\": \"a\"")
        _ = try importFile(v, .ops, ops(out, into))  // разные валюты — суммы не сверяются
        let rows = try v.db.read { try Queries.ops($0, from: Day("2026-01-01"), to: Day("2026-12-31")) }
        #expect(rows.count == 2 && rows[0].linkId == rows[0].id && rows[1].linkId == rows[0].id && rows[0].category == nil)
    }

    @Test func badRefund() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let spend = op(amount: "-100.00", extra: "\"id\": \"x\"")
        func refund(_ amount: String, of: String = "\"refund_of\": \"x\"") -> String {
            op("refund", amount: amount, date: "2026-11-05", merchant: "Лавка", extra: of)
        }
        try expectConflict(v, ops(refund("10.00")), .badRefund)                                                  // траты нет в файле
        try expectConflict(v, ops(spend, refund("100.01")), .badRefund)                                          // больше траты
        try expectConflict(v, ops(spend, refund("60.00"), refund("50.00").replacingOccurrences(of: "11-05", with: "11-06")), .badRefund) // сумма возвратов
        try expectConflict(v, ops(spend, refund("10.00", of: "\"refund_of\": \"x\", \"refund_of_op\": 1")), .badRefund)
        try expectConflict(v, ops(refund("10.00", of: "\"refund_of_op\": 424242")), .badRefund)
        try expectConflict(v, ops(op("income", amount: "10.00", category: "Зарплата", extra: "\"id\": \"y\""), refund("10.00", of: "\"refund_of\": \"y\"")), .badRefund)
        try expectConflict(v, ops(spend, op("refund", amount: "1.00", account: "Доллары", currency: "USD", extra: "\"refund_of\": \"x\"")), .badRefund)
    }

    @Test func refundGetsLinkIdAndCountsExistingRefunds() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let spend = op(amount: "-100.00", extra: "\"id\": \"x\"")
        let refund1 = op("refund", amount: "60.00", date: "2026-11-05", extra: "\"refund_of\": \"x\"")
        _ = try importFile(v, .ops, ops(spend, refund1))
        let rows = try v.db.read { try Queries.ops($0, from: Day("2026-01-01"), to: Day("2026-12-31")) }
        let expense = try #require(rows.first { $0.kind == "expense" })
        #expect(rows.first { $0.kind == "refund" }?.linkId == expense.id && expense.linkId == nil)
        // уже возвращено 60 из 100: ещё 50 — перебор, 40 — ровно
        try expectConflict(v, ops(op("refund", amount: "50.00", date: "2026-11-07", extra: "\"refund_of_op\": \(expense.id)")), .badRefund)
        let rest = try importFile(v, .ops, ops(op("refund", amount: "40.00", date: "2026-11-07", extra: "\"refund_of_op\": \(expense.id)")))
        #expect(rest.batchId != nil)
    }

    // MARK: Формат файла

    @Test func badJSONThrows() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        for (kind, text) in [(ImportKind.ops, "не json"), (.ops, #"{"operations": [{"date": "2026-11-01"}]}"#),
                             (.ops, #"{"operations": [{"date": "2026-11-01", "amount": -5, "currency": "RUB", "account": "Карта", "kind": "expense"}]}"#),
                             (.ops, #"{"balances": []}"#), (.ops, "{}"), (.balances, #"{"operations": []}"#), (.migration, "{}")] {
            do {
                _ = try importFile(v, kind, text)
                Issue.record("ожидалась ошибка для \(text)")
            } catch let e as APIError { #expect(e.code == .badInput, "\(e.message)") }
        }
        #expect(try rowCounts(v) == [0, 0, 0, 0, 0, 0, 0, 0])
    }

    // MARK: Остальные виды

    @Test func plannedImport() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let ok = #"{"planned": [{"name": "Зарплата", "kind": "income", "category": "Зарплата", "amount": "1000.00", "currency": "RUB", "schedule": "monthly", "day_of_month": 5, "source": "schedule"}, {"name": "Отпуск", "kind": "expense", "amount": "20", "currency": "USD", "schedule": "once", "date": "2027-01-10", "tag": "отпуск", "source": "plan"}]}"#
        let id = try #require(try importFile(v, .planned, ok).batchId)
        let detail = try v.db.read { try Batches.show($0, id: id) }
        #expect(detail.planned.map(\.name) == ["Зарплата", "Отпуск"] && detail.planned[1].amount == "20.00" && detail.planned[1].tag == "отпуск")
        let bad = #"{"planned": [{"name": "X", "kind": "expense", "amount": "-1", "currency": "RUB", "schedule": "once", "date": "2027-01-10", "source": "plan"}]}"#
        try expectConflict(v, .planned, bad, .badInput, section: "planned")
        try expectConflict(v, .planned, bad.replacingOccurrences(of: "-1", with: "1").replacingOccurrences(of: #""date": "2027-01-10", "#, with: ""), .badInput)
    }

    @Test func migrationRoundTrip() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let before = try rowCounts(v)
        let json = """
        {"fx": [{"date": "2026-10-23", "currency": "USD", "rate": "92.35"}],
         "balances": [{"date": "2026-10-23", "account": "Карта", "amount": "1000.00"}, {"date": "2026-10-23", "account": "Доллары", "amount": "10"}],
         "periods": [{"from": "2026-09-24", "to": "2026-10-23", "kind": "expense", "category": "Еда", "amount": "300.00", "currency": "RUB", "tags": ["отпуск"]}]}
        """
        let result = try importFile(v, .migration, json)
        let id = try #require(result.batchId)
        #expect(result.counts == ["fx": 1, "balances": 2, "periods": 1])
        let detail = try v.db.read { try Batches.show($0, id: id) }
        #expect(detail.info.kind == "migration" && detail.info.counts == ["fx": 1, "balances": 2, "periods": 1])
        #expect(detail.fx == [FXRow(date: "2026-10-23", currency: "USD", rate: 92.35)])
        #expect(detail.periods.first?.tags == ["отпуск"] && detail.periods.first?.kind == "expense")
        try v.db.write { try Batches.undo($0, id: id) }
        let after = try rowCounts(v)
        #expect(after[0...6] == before[0...6])
        #expect(try importFile(v, .migration, json).batchId != nil)
    }

    // MARK: Запросы

    @Test func queryOpsFilters() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        _ = try importFile(v, .ops, ops(
            op(date: "2026-11-01"), op(account: "Наличные", date: "2026-11-10", merchant: "Рынок"),
            op("income", amount: "10.00", date: "2026-12-01", category: "Зарплата", merchant: nil)))
        func query(_ account: String? = nil, _ category: String? = nil, to: String = "2026-12-31") throws -> [OperationRow] {
            try v.db.read { try Queries.ops($0, from: Day("2026-11-01"), to: Day(to), account: account, category: category) }
        }
        #expect(try query(to: "2026-11-30").count == 2)
        #expect(try query("Наличные").map(\.merchant) == ["Рынок"])
        #expect(try query(nil, "Зарплата").count == 1)
        #expect(throws: APIError.self) { try query("нет") }
    }
}
