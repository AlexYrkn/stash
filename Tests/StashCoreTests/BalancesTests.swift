import Foundation
import Testing
@testable import StashCore

@Suite struct BalancesTests {
    func rows(_ reply: [String: Any]) throws -> [[String: Any]] {
        #expect(reply["ok"] as? Bool == true)
        return try #require(reply["result"] as? [[String: Any]])
    }

    @Test func listFiltersAndDeleteByAccountAndDate() throws {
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
}
