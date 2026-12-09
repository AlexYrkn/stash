import Foundation
import GRDB
import Testing
@testable import StashCore

@Suite struct HoldingsTests {
    /// Сейф: счёт «Брокер», ручные акция (#1) и облигация (#2) с ценами на 01.11 и 30.11.
    private func vault(_ t: borrowing TempStore) throws -> Vault {
        let v = try t.store.create(name: "Тест", password: nil).0
        try v.db.write { db in
            try db.execute(sql: """
                INSERT INTO account (id, name, class, currency) VALUES (1, 'Брокер', 'stocks', 'RUB');
                INSERT INTO category (name, kind, group_name) VALUES ('P&L брокеров', 'income', 'Инвестиции'), ('Зарплата', 'income', 'Работа');
                INSERT INTO instrument (id, kind, class, name, currency, source) VALUES (1, 'share', 'stocks', 'Акция', 'RUB', 'manual');
                INSERT INTO instrument (id, kind, class, name, currency, source) VALUES (2, 'bond', 'bonds', 'Облигация', 'RUB', 'manual');
                INSERT INTO price (instrument_id, date, price_nano, aci_nano) VALUES (1, '2026-11-30', 120000000000, 0), (2, '2026-11-30', 990000000000, 10000000000),
                       (1, '2026-11-01', 100000000000, 0), (2, '2026-11-01', 980000000000, 0);
                """)
        }
        return v
    }

    private func set(_ v: Vault, _ positions: String, cash: String = "1000", date: String = "2026-11-30", dry: Bool = false) throws -> [String: Any] {
        var args: [String: Any] = ["account": "Брокер", "date": date, "cash": cash]
        if dry { args["dry_run"] = true }
        return try agentCall("holdings set", args, file: #"{"positions": ["# + positions + "]}", vault: v)
    }

    private func result(_ reply: [String: Any]) -> [String: Any] { reply["result"] as? [String: Any] ?? [:] }
    private func code(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    @Test func dryRunShowsDiffAndValueWithoutWriting() throws {
        let t = try TempStore(), v = try vault(t)
        let r = result(try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}, {"instrument": 2, "quantity": "3", "average_price": "985.5"}"#, dry: true))
        #expect(r["dry_run"] as? Bool == true)
        #expect([r["cash_before"], r["cash_after"], r["value_before"], r["value_after"]] as? [String] == ["0.00", "1000.00", "0.00", "5200.00"])
        let changes = try #require(r["changes"] as? [[String: Any]])
        #expect(changes.map { $0["change"] as? String } == ["added", "added"])
        #expect(changes.map { $0["average_price_after"] as? String } == ["100", "985.5"])
        try v.db.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM holdings_snapshot") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM balance_snapshot") == 0)
        }
    }

    @Test func setWritesPositionsWithCashAndRepeatReplaces() throws {
        let t = try TempStore(), v = try vault(t)
        _ = try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}, {"instrument": 2, "quantity": "3", "average_price": "985.5"}"#, date: "2026-11-20")
        let r = result(try set(v, #"{"instrument": 1, "quantity": "15", "average_price": "106"}"#, cash: "500.50"))
        #expect([r["cash_before"], r["cash_after"], r["value_after"]] as? [String] == ["1000.00", "500.50", "2300.50"])
        let changes = try #require(r["changes"] as? [[String: Any]])
        #expect(changes.map { $0["change"] as? String } == ["changed", "removed"])
        #expect(changes.map { $0["quantity_before"] as? String } == ["10", "3"])
        // тот же снимок ещё раз — ничего не меняется
        let again = result(try set(v, #"{"instrument": 1, "quantity": "15", "average_price": "106"}"#, cash: "500.50"))
        #expect((again["changes"] as? [[String: Any]])?.map { $0["change"] as? String } == ["same"])
        try v.db.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM holdings_snapshot") == 2)
            #expect(try Int.fetchOne(db, sql: "SELECT amount_minor FROM balance_snapshot WHERE date = '2026-11-30'") == 50_050)
        }
    }

    @Test func snapshotNeedsPricesOnItsDate() throws {
        let t = try TempStore(), v = try vault(t)
        let reply = try set(v, #"{"instrument": 1, "quantity": "1", "average_price": "1"}"#, date: "2026-10-31")
        #expect(code(reply) == "no_price")
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM holdings_snapshot") } == 0)
    }

    @Test func badPositionsAreRejectedWhole() throws {
        let t = try TempStore(), v = try vault(t)
        #expect(code(try set(v, #"{"instrument": 9, "quantity": "1", "average_price": "1"}"#)) == "not_found")
        #expect(code(try set(v, #"{"instrument": 1, "quantity": "1", "average_price": "1"}, {"instrument": 1, "quantity": "2", "average_price": "1"}"#)) == "bad_input")
        #expect(code(try set(v, #"{"instrument": 1, "quantity": "0", "average_price": "1"}"#)) == "bad_input")
        #expect(code(try set(v, #"{"instrument": 1, "quantity": "0.000000001", "average_price": "1"}"#)) == "bad_input")
        #expect(code(try agentCall("holdings set", ["account": "Нет", "date": "2026-11-30", "cash": "0"], file: #"{"positions": []}"#, vault: v)) == "not_found")
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM holdings_snapshot") } == 0)
    }

    @Test func deleteRemovesSnapshotOnDateAndKeepsCash() throws {
        let t = try TempStore(), v = try vault(t)
        _ = try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}"#, date: "2026-11-01")
        _ = try set(v, #"{"instrument": 1, "quantity": "15", "average_price": "106"}, {"instrument": 2, "quantity": "3", "average_price": "985.5"}"#)

        let r = result(try agentCall("holdings delete", ["account": "Брокер", "date": "2026-11-30"], vault: v))
        let removed = try #require(r["removed"] as? [[String: Any]])
        #expect(removed.map { $0["change"] as? String } == ["removed", "removed"])
        #expect(removed.map { $0["quantity_before"] as? String } == ["15", "3"])
        try v.db.read { (db: Database) throws in
            #expect(try String.fetchAll(db, sql: "SELECT date FROM holdings_snapshot") == ["2026-11-01"])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM position") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM balance_snapshot WHERE date = '2026-11-30'") == 1)
        }

        #expect(code(try agentCall("holdings delete", ["account": "Брокер", "date": "2026-11-30"], vault: v)) == "not_found")
        #expect(code(try agentCall("holdings delete", ["account": "Нет", "date": "2026-11-01"], vault: v)) == "not_found")
    }

    @Test func listAndPayoutsThroughAPI() throws {
        let t = try TempStore(), v = try vault(t)
        _ = try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}"#)
        try v.db.write { try $0.execute(sql: "INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at) VALUES (1, 'dividend', '2026-12-10', '2026-12-24', 5000000000, 'x')") }
        let list = result(try agentCall("holdings list", ["from": "2026-11-01", "to": "2026-11-30"], vault: v))
        #expect(list["value"] as? String == "1200.00")
        #expect((list["holdings"] as? [[String: Any]])?.first?["average_price"] as? String == "100")
        let payouts = try #require(try agentCall("payouts list", ["from": "2026-12-01", "to": "2026-12-31", "today": "2026-12-07"], vault: v)["result"] as? [[String: Any]])
        #expect(payouts.map { $0["amount"] as? String } == ["43.50"])
        #expect(code(try agentCall("holdings list", ["group": "bonds"], vault: v)) == "bad_input")
    }

    @Test func importOfInvestmentIncomeIsRejectedForPositionAccounts() throws {
        let t = try TempStore(), v = try vault(t)
        _ = try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}"#, date: "2026-11-15")
        func importOp(_ date: String, _ category: String) throws -> [String: Any] {
            try agentCall("import ops", ["source": "отчёт.pdf", "dry_run": true], file: """
                {"operations": [{"date": "\(date)", "amount": "100.00", "currency": "RUB", "account": "Брокер", "kind": "income", "category": "\(category)"}]}
                """, vault: v)
        }
        let rejected = try importOp("2026-11-20", "P&L брокеров")
        #expect(code(rejected) == "conflict")
        let conflict = try #require((rejected["result"] as? [String: Any])?["conflicts"] as? [[String: Any]])
        #expect((conflict.first?["message"] as? String)?.contains("ведётся позициями с 2026-11-15") == true)
        #expect(try importOp("2026-11-14", "P&L брокеров")["ok"] as? Bool == true) // до первого снимка — как раньше
        #expect(try importOp("2026-11-20", "Зарплата")["ok"] as? Bool == true)      // другие доходы — можно
    }

    @Test(arguments: [false, true])
    func positionUndoKeepsNewerAccountEdits(changeCashOnly: Bool) throws {
        let t = try TempStore(), v = try vault(t)
        let today = try Day("2026-11-30")
        let edit = PositionEdit(account: "Брокер", instrument: 1, quantity: "10", averagePrice: "100")
        let receipt = try v.db.write { try Holdings.setPosition($0, edit, today: today) }
        let quantity = changeCashOnly ? "10" : "15"
        let cash = changeCashOnly ? "500" : "0"
        let saved = try set(v, #"{"instrument": 1, "quantity": "\#(quantity)", "average_price": "100"}"#, cash: cash)
        #expect(saved["ok"] as? Bool == true)

        #expect(throws: APIError.self) {
            try v.db.write { try Holdings.undo($0, receipt) }
        }
        let persisted = result(try set(v, #"{"instrument": 1, "quantity": "\#(quantity)", "average_price": "100"}"#, cash: cash, dry: true))
        #expect(persisted["cash_before"] as? String == cash + ".00")
        #expect((persisted["changes"] as? [[String: Any]])?.first?["change"] as? String == "same")
    }

    @Test func positionEditPreviewsAverageWritesAndUndoes() throws {
        let t = try TempStore(), v = try vault(t)
        let today = try Day("2026-11-30")
        try v.db.write { db in
            try db.execute(sql: "INSERT INTO account (id, name, class, currency) VALUES (2, 'ИИС', 'stocks', 'RUB'), (3, 'Карта', 'bank', 'RUB')")
        }
        _ = try set(v, #"{"instrument": 1, "quantity": "10", "average_price": "100"}, {"instrument": 2, "quantity": "3", "average_price": "985.5"}"#, date: "2026-11-20")
        let edit = PositionEdit(account: "ИИС", instrument: 1, quantity: "30", averagePrice: "120")
        // превью — на чтении: экраны читают сейф без записи
        #expect(try v.db.read { try Holdings.preview($0, edit, today: today) }.valueAfter == "3600.00")
        try v.db.write { db in
            let choices = try Holdings.choices(db, group: .securities, today: today)
            #expect(choices.accounts == ["Брокер", "ИИС"])
            #expect(choices.instruments.map(\.id) == [1, 2])

            let p = try Holdings.preview(db, edit, today: today)
            #expect(!p.exists && p.accounts == 2 && p.quantityAfter == "40")
            #expect(p.averageBefore == "100" && p.averageAfter == "115")
            #expect(p.valueBefore == "0.00" && p.valueAfter == "3600.00")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM holdings_snapshot WHERE account_id = 2") == 0)

            let receipt = try Holdings.setPosition(db, edit, today: today)
            #expect(try Holdings.averages(db, accountID: 2, on: today)[1]! == (3_000_000_000, 120_000_000_000))
            #expect(try Portfolio.accountGroups(db, on: today.previous) == ["Брокер": .securities])
            #expect(try Portfolio.accountGroups(db, on: today) == ["Брокер": .securities, "ИИС": .securities])
            #expect(try Holdings.preview(db, edit, today: today).exists)
            try Holdings.undo(db, receipt)
            #expect(try Holdings.averages(db, accountID: 2, on: today).isEmpty)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM balance_snapshot WHERE account_id = 2") == 0)

            // правка на счёте со снимком: другие бумаги остаются, деньги — как были; 0 — позиции больше нет
            let sold = try Holdings.setPosition(db, PositionEdit(account: "Брокер", instrument: 1, quantity: "0", averagePrice: ""), today: today)
            #expect(try Holdings.averages(db, accountID: 1, on: today).keys.sorted() == [2])
            #expect(try Int.fetchOne(db, sql: "SELECT amount_minor FROM balance_snapshot WHERE account_id = 1 AND date = '2026-11-30'") == 100_000)
            try Holdings.undo(db, sold)
            #expect(try Holdings.averages(db, accountID: 1, on: today).keys.sorted() == [1, 2])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM holdings_snapshot WHERE account_id = 1") == 1)

            #expect(throws: APIError.self) { try Holdings.preview(db, PositionEdit(account: "ИИС", instrument: 1, quantity: "5", averagePrice: ""), today: today) }
            #expect(throws: APIError.self) { try Holdings.preview(db, edit, today: try Day("2026-10-31")) }  // цены на дату нет
        }
    }
}
