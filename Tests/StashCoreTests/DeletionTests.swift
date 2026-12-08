import Foundation
import Testing
@testable import StashCore

@Suite struct DeletionTests {
    func rows(_ reply: [String: Any]) throws -> [[String: Any]] {
        #expect(reply["ok"] as? Bool == true)
        return try #require(reply["result"] as? [[String: Any]])
    }

    @Test func balancesListFiltersAndDeleteByAccountAndDate() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let file = #"""
        {"balances": [{"date": "2026-10-31", "account": "Карта", "amount": "100"},
                      {"date": "2026-11-30", "account": "Карта", "amount": "250.5"},
                      {"date": "2026-11-30", "account": "Доллары", "amount": "12"}]}
        """#
        #expect(try agentCall("import balances", ["source": "t.json"], file: file, vault: v)["ok"] as? Bool == true)

        let all = try rows(try agentCall("balances list", vault: v))
        #expect(all.map { $0["date"] as? String } == ["2026-11-30", "2026-11-30", "2026-10-31"])
        #expect(all.map { $0["account"] as? String } == ["Доллары", "Карта", "Карта"])

        let card = try rows(try agentCall("balances list", ["account": "Карта", "from": "2026-11-01"], vault: v))
        #expect(card.count == 1 && card[0]["amount"] as? String == "250.50" && card[0]["currency"] as? String == "RUB")

        let deleted = try agentCall("balances delete", ["account": "Карта", "date": "2026-11-30"], vault: v)
        #expect((deleted["result"] as? [String: Any])?["amount"] as? String == "250.50")
        #expect(try rows(try agentCall("balances list", ["account": "Карта"], vault: v)).map { $0["date"] as? String } == ["2026-10-31"])

        let again = try agentCall("balances delete", ["account": "Карта", "date": "2026-11-30"], vault: v)
        #expect((again["error"] as? [String: Any])?["code"] as? String == "not_found")
        let noAccount = try agentCall("balances list", ["account": "Нет такого"], vault: v)
        #expect((noAccount["error"] as? [String: Any])?["code"] as? String == "not_found")
    }

    func opIDs(_ v: Vault) throws -> [Int64] {
        try v.db.read { try Int64.fetchAll($0, sql: "SELECT id FROM operation ORDER BY id") }
    }

    @Test func opsDeleteRemovesTransferPairAndGuardsRefunds() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let file = #"""
        {"operations": [
          {"date": "2026-11-01", "amount": "-100", "currency": "RUB", "account": "Карта", "kind": "expense", "category": "Еда"},
          {"date": "2026-11-02", "amount": "-50", "currency": "RUB", "account": "Карта", "kind": "transfer", "link": "a"},
          {"date": "2026-11-02", "amount": "50", "currency": "RUB", "account": "Наличные", "kind": "transfer", "link": "a"},
          {"date": "2026-11-03", "amount": "500", "currency": "RUB", "account": "Карта", "kind": "income", "category": "Зарплата"}]}
        """#
        #expect(try agentCall("import ops", ["source": "t.json"], file: file, vault: v)["ok"] as? Bool == true)
        let refund = #"{"operations": [{"date": "2026-11-04", "amount": "30", "currency": "RUB", "account": "Карта", "kind": "refund", "category": "Еда", "refund_of_op": 1}]}"#
        #expect(try agentCall("import ops", ["source": "r.json"], file: refund, vault: v)["ok"] as? Bool == true)

        // Половина перевода из импорта тянет за собой вторую.
        let pair = try agentCall("ops delete", ["ids": "3"], vault: v)
        #expect((pair["result"] as? [[String: Any]])?.compactMap { $0["id"] as? Int } == [2, 3])
        #expect(try opIDs(v) == [1, 4, 5])

        // Трату с возвратом — только вместе с возвратом.
        let guarded = try agentCall("ops delete", ["ids": "1"], vault: v)
        #expect((guarded["error"] as? [String: Any])?["code"] as? String == "conflict")
        #expect(try agentCall("ops delete", ["ids": "1,5"], vault: v)["ok"] as? Bool == true)
        #expect(try opIDs(v) == [4])

        let missing = try agentCall("ops delete", ["ids": "4,99"], vault: v)
        #expect((missing["error"] as? [String: Any])?["code"] as? String == "not_found")
        #expect(try opIDs(v) == [4])
    }

    @Test func opsDeleteRemovesManualTransferPair() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        _ = try v.db.write { try Manual.add($0, .transfer(date: Day("2026-12-04"), from: "Карта", to: "Наличные", amount: "200", amountTo: nil, note: nil)) }
        let ids = try opIDs(v)
        #expect(ids.count == 2)
        #expect(try agentCall("ops delete", ["ids": "\(ids[0])"], vault: v)["ok"] as? Bool == true)
        #expect(try opIDs(v).isEmpty)
    }

    @Test func periodsListAndDelete() throws {
        let t = try TempStore()
        let v = try makeVault(t)
        let file = #"""
        {"periods": [{"from": "2026-10-01", "to": "2026-10-31", "kind": "expense", "category": "Еда", "amount": "500", "currency": "RUB"},
                     {"from": "2026-11-01", "to": "2026-11-30", "kind": "income", "category": "Зарплата", "amount": "-5.25", "currency": "USD"}]}
        """#
        #expect(try agentCall("import periods", ["source": "t.json"], file: file, vault: v)["ok"] as? Bool == true)

        let all = try rows(try agentCall("periods list", vault: v))
        #expect(all.map { $0["category"] as? String } == ["Еда", "Зарплата"])
        let nov = try rows(try agentCall("periods list", ["from": "2026-11-15", "to": "2026-12-31"], vault: v))
        #expect(nov.count == 1 && nov[0]["amount"] as? String == "-5.25")
        #expect(try rows(try agentCall("periods list", ["category": "Еда"], vault: v)).count == 1)

        let id = try #require(nov[0]["id"] as? Int)
        let deleted = try agentCall("periods delete", ["id": "\(id)"], vault: v)
        #expect((deleted["result"] as? [String: Any])?["category"] as? String == "Зарплата")
        #expect(try rows(try agentCall("periods list", vault: v)).count == 1)
        let again = try agentCall("periods delete", ["id": "\(id)"], vault: v)
        #expect((again["error"] as? [String: Any])?["code"] as? String == "not_found")
    }
}
