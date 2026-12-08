import Foundation
import GRDB
import Testing
@testable import StashCore

/// Стаб источников: метод или путь → (код, JSON). Запросы копятся, чтобы проверить заголовки и тело.
final class FakeSources: @unchecked Sendable {
    var replies: [String: (Int, String)] = [:]
    var requests: [URLRequest] = []

    var fetch: HTTP.Fetch {
        { [self] request in
            requests.append(request)
            let url = request.url!.absoluteString
            guard let (status, body) = replies.first(where: { url.hasSuffix($0.key) || url.contains($0.key + "?") })?.value else {
                Issue.record("Нет ответа для \(url)")
                return (404, Data())
            }
            return (status, Data(body.utf8))
        }
    }

    func body(_ i: Int) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: requests[i].httpBody ?? Data()) as? [String: Any]) ?? [:]
    }
}

@Suite struct InstrumentsTests {
    private func vault(_ t: borrowing TempStore, token: String? = "t.test") throws -> Vault {
        let v = try t.store.create(name: "Тест", password: nil).0
        if let token { try v.db.write { try $0.execute(sql: "INSERT INTO setting (key, value) VALUES ('tinvest_token', ?)", arguments: [token]) } }
        return v
    }

    private func result(_ reply: [String: Any]) -> [String: Any] { reply["result"] as? [String: Any] ?? [:] }
    private func error(_ reply: [String: Any]) -> (String?, String?) {
        let e = reply["error"] as? [String: Any]
        return (e?["code"] as? String, e?["message"] as? String)
    }

    @Test func findInTInvestNeedsTokenAndSendsIt() throws {
        let t = try TempStore()
        let noToken = try vault(t, token: nil)
        #expect(error(try agentCall("instruments find", ["query": "SBER", "source": "tinvest"], vault: noToken)).0 == "source")
        try noToken.close()

        let t2 = try TempStore(), v = try vault(t2)
        let src = FakeSources()
        src.replies["InstrumentsService/FindInstrument"] = (200, """
            {"instruments":[
              {"isin":"RU0009029540","ticker":"SBER","classCode":"TQBR","instrumentKind":"INSTRUMENT_TYPE_SHARE","name":"Сбербанк","uid":"u-sber"},
              {"isin":"","ticker":"SBERF","classCode":"SPBFUT","instrumentKind":"INSTRUMENT_TYPE_FUTURES","name":"Фьючерс","uid":"u-fut"}]}
            """)
        let reply = try agentCall("instruments find", ["query": "SBER", "source": "tinvest"], vault: v, fetch: src.fetch)
        let list = try #require(reply["result"] as? [[String: Any]])
        #expect(list.count == 1) // фьючерсы не берём
        #expect(list[0]["key"] as? String == "u-sber")
        #expect(list[0]["board"] as? String == "TQBR")
        #expect(src.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer t.test")
        #expect(src.body(0)["apiTradeAvailableFlag"] as? Bool == true)
    }

    @Test func addBondTakesNominalFloaterAndMaturityOnce() throws {
        let t = try TempStore(), v = try vault(t)
        let src = FakeSources()
        src.replies["InstrumentsService/GetInstrumentBy"] = (200, """
            {"instrument":{"isin":"RU000A0JV4Q1","ticker":"SU29010RMFS4","currency":"rub","name":"ОФЗ 29010","instrumentKind":"INSTRUMENT_TYPE_BOND"}}
            """)
        src.replies["InstrumentsService/BondBy"] = (200, """
            {"instrument":{"nominal":{"currency":"rub","units":"1000","nano":0},"floatingCouponFlag":true,"maturityDate":"2034-12-06T00:00:00Z"}}
            """)
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[{"close":{"units":"98","nano":500000000},"time":"2026-12-01T00:00:00Z"}]}"#)
        src.replies["InstrumentsService/GetAccruedInterests"] = (200, """
            {"accruedInterests":[{"date":"2026-12-01T00:00:00Z","value":{"units":"10","nano":0},"nominal":{"units":"1000","nano":0}}]}
            """)
        src.replies["InstrumentsService/GetBondEvents"] = (200, #"{"events":[]}"#)
        let first = result(try agentCall("instruments add", ["source": "tinvest", "key": "u-29010"], vault: v, fetch: src.fetch))
        #expect(first["name"] as? String == "ОФЗ 29010")
        #expect(first["class"] as? String == "bonds")
        #expect(first["currency"] as? String == "RUB")
        #expect(first["nominal"] as? String == "1000.00")
        #expect(first["floating"] as? Bool == true)
        #expect(first["maturity"] as? String == "2034-12-06")
        // История — сразу при добавлении: 98,5 % от 1000 + НКД 10.
        #expect(first["price"] as? String == "995")
        #expect(first["price_date"] as? String == "2026-12-01")
        let requests = src.requests.count
        let again = result(try agentCall("instruments add", ["source": "tinvest", "key": "u-29010"], vault: v, fetch: src.fetch))
        #expect(again["id"] as? Int == first["id"] as? Int)
        #expect(src.requests.count == requests + 2) // карточка и BondBy, история уже есть
        #expect(try v.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM instrument") } == 1)
    }

    @Test func fundWithOwnClassAndSourceErrors() throws {
        let t = try TempStore(), v = try vault(t)
        let src = FakeSources()
        src.replies["InstrumentsService/GetInstrumentBy"] = (200, """
            {"instrument":{"isin":"RU000A1014L8","ticker":"LQDT","currency":"rub","name":"Ликвидность","instrumentKind":"INSTRUMENT_TYPE_ETF"}}
            """)
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[]}"#)
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[]}"#)
        let fund = result(try agentCall("instruments add", ["source": "tinvest", "key": "u-lqdt", "class": "money_market"], vault: v, fetch: src.fetch))
        #expect(fund["class"] as? String == "money_market")
        #expect(fund["kind"] as? String == "fund")

        src.replies["InstrumentsService/GetInstrumentBy"] = (401, #"{"code":16,"message":"Authentication token is missing or invalid"}"#)
        let failed = error(try agentCall("instruments add", ["source": "tinvest", "key": "u-x"], vault: v, fetch: src.fetch))
        #expect(failed.0 == "source")
        #expect(failed.1 == "T-Invest GetInstrumentBy: 401 Authentication token is missing or invalid")
    }

    @Test func cryptoFromCoinGeckoIsPricedInDollars() throws {
        let t = try TempStore(), v = try vault(t, token: nil)
        let src = FakeSources()
        src.replies["search"] = (200, #"{"coins":[{"id":"bitcoin","name":"Bitcoin","symbol":"btc"}]}"#)
        src.replies["coins/bitcoin"] = (200, #"{"id":"bitcoin","name":"Bitcoin","symbol":"btc"}"#)
        src.replies["coins/bitcoin/market_chart"] = (500, "")
        let found = try #require(try agentCall("instruments find", ["query": "btc", "source": "coingecko"], vault: v, fetch: src.fetch)["result"] as? [[String: Any]])
        #expect(found.map { $0["key"] as? String } == ["bitcoin"])
        let coin = try agentCall("instruments add", ["source": "coingecko", "key": "bitcoin"], vault: v, fetch: src.fetch)
        #expect(error(coin).0 == "source") // история не загрузилась — инструмент уже записан, ошибка это говорит
        #expect(error(coin).1?.contains("добавлен") == true)
        let listed = try #require(try agentCall("instruments list", vault: v)["result"] as? [[String: Any]])
        #expect(listed.map { [$0["ticker"] as? String, $0["currency"] as? String, $0["class"] as? String] } == [["BTC", "USD", "crypto"]])
    }

    @Test func manualInstrumentTakesPricesByHand() throws {
        let t = try TempStore(), v = try vault(t, token: nil)
        let opif = result(try agentCall("instruments add", ["source": "manual", "name": "ОПИФ Пример", "kind": "fund", "currency": "RUB"], vault: v))
        let id = try #require(opif["id"] as? Int)
        let priced = result(try agentCall("prices set", ["id": id, "date": "2026-11-30", "price": "1234.5678"], vault: v))
        #expect(priced["price"] as? String == "1234.5678")
        #expect(priced["price_date"] as? String == "2026-11-30")
        let moved = result(try agentCall("instruments class", ["id": id, "class": "money_market"], vault: v))
        #expect(moved["class"] as? String == "money_market")
        #expect(error(try agentCall("instruments class", ["id": id, "class": "cash"], vault: v)).0 == "bad_input")

        try v.db.write { try $0.execute(sql: "INSERT INTO instrument (kind, class, name, currency, source, source_key) VALUES ('share', 'stocks', 'Акция', 'RUB', 'tinvest', 'u1')") }
        let sourced = try v.db.read { try Int64.fetchOne($0, sql: "SELECT id FROM instrument WHERE source = 'tinvest'") }!
        #expect(error(try agentCall("prices set", ["id": sourced, "date": "2026-11-30", "price": "1"], vault: v)).0 == "bad_input")
        let list = try #require(try agentCall("instruments list", vault: v)["result"] as? [[String: Any]])
        #expect(list.map { $0["name"] as? String } == ["Акция", "ОПИФ Пример"])
    }
}
