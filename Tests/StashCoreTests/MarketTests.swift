import Foundation
import GRDB
import Synchronization
import Testing
@testable import StashCore

/// Обновление цен и выплат : `Market.refresh` на заглушке источников.
@Suite struct MarketTests {
    private func D(_ s: String) -> Day { try! Day(s) }

    /// Сейф с токеном, данными с `start` (сверка счёта) и инструментом.
    private func vault(_ t: borrowing TempStore, start: String = "2026-11-01", token: Bool = true,
                       instrument sql: String) throws -> (Vault, Int64) {
        let v = try t.store.create(name: "Тест", password: nil).0
        let id = try v.db.write { db -> Int64 in
            if token { try TInvest.setToken(db, "  t.test \n") }
            _ = try Dictionaries.addAccount(db, name: "Брокер", class: "stocks", currency: "RUB")
            try db.execute(sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor) VALUES (1, ?, 0)", arguments: [start])
            try db.execute(sql: sql)
            return db.lastInsertedRowID
        }
        return (v, id)
    }

    private static let bond = """
        INSERT INTO instrument (kind, class, name, currency, source, source_key, nominal_minor, floating, maturity_date)
        VALUES ('bond', 'bonds', 'ОФЗ Пример', 'RUB', 'tinvest', 'u-bond', 100000, 1, '2027-06-01')
        """
    private static let share = "INSERT INTO instrument (kind, class, name, currency, source, source_key) VALUES ('share', 'stocks', 'Акция Пример', 'RUB', 'tinvest', 'u-share')"

    private func prices(_ v: Vault, _ id: Int64) throws -> [String: [Int64]] {
        try v.db.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT date, price_nano, aci_nano FROM price WHERE instrument_id = ?", arguments: [id])
                .map { ($0["date"] as String, [$0["price_nano"] as Int64, $0["aci_nano"] as Int64]) })
        }
    }

    private func payouts(_ v: Vault) throws -> [[String?]] {
        try v.db.read { db in
            try Row.fetchAll(db, sql: "SELECT kind, record_date, pay_date, amount_nano, cancelled_at FROM payout ORDER BY pay_date, kind").map { row in
                let amount: Int64? = row["amount_nano"]
                let fields: [String?] = [row["kind"], row["record_date"], row["pay_date"], amount.map { String($0) }, row["cancelled_at"]]
                return fields
            }
        }
    }

    @Test func bondPricesFromPercentOfDailyNominalWithAciAndEvents() throws {
        let t = try TempStore()
        let (v, id) = try vault(t, instrument: Self.bond)
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (200, """
            {"candles":[{"close":{"units":"98","nano":500000000},"time":"2026-11-02T00:00:00Z"},
                        {"close":{"units":"99","nano":0},"time":"2026-12-07T00:00:00Z","isComplete":false}]}
            """)
        // Амортизация между датами: номинал 1000 → 800.
        src.replies["InstrumentsService/GetAccruedInterests"] = (200, """
            {"accruedInterests":[{"date":"2026-11-02T00:00:00Z","value":{"units":"12","nano":340000000},"nominal":{"units":"1000","nano":0}},
                                 {"date":"2026-12-07T00:00:00Z","value":{"units":"1","nano":0},"nominal":{"units":"800","nano":0}}]}
            """)
        src.replies["InstrumentsService/GetBondEvents"] = (200, """
            {"events":[
              {"eventType":"EVENT_TYPE_CPN","eventDate":"2026-11-20T00:00:00Z","fixDate":"2026-11-19T00:00:00Z","payDate":"2026-11-20T00:00:00Z","payOneBond":{"currency":"rub","units":"40","nano":0}},
              {"eventType":"EVENT_TYPE_MTY","eventDate":"2026-11-20T00:00:00Z","fixDate":"2026-11-19T00:00:00Z","payDate":"2026-11-20T00:00:00Z","payOneBond":{"currency":"rub","units":"200","nano":0}},
              {"eventType":"EVENT_TYPE_CPN","eventDate":"2027-05-20T00:00:00Z","fixDate":"2027-05-19T00:00:00Z","payDate":"2027-05-21T00:00:00Z"},
              {"eventType":"EVENT_TYPE_CALL","eventDate":"2027-01-10T00:00:00Z","payDate":"2027-01-10T00:00:00Z"}]}
            """)
        let r = try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch)
        #expect(r == MarketRefresh(instruments: 1, prices: 2, payouts: 3, cancelled: 0, errors: []))
        #expect(try prices(v, id) == ["2026-11-02": [985_000_000_000, 12_340_000_000], "2026-12-07": [792_000_000_000, 1_000_000_000]])
        #expect(try v.db.read { try Int64.fetchOne($0, sql: "SELECT nominal_minor FROM instrument") } == 80_000)
        #expect(try payouts(v) == [
            ["coupon", "2026-11-19", "2026-11-20", "40000000000", nil],
            ["principal", "2026-11-19", "2026-11-20", "200000000000", nil],
            ["coupon", "2027-05-19", "2027-05-21", nil, nil], // флоатер: сумма неизвестна
        ])
        // Свечи и НКД — с начала данных сейфа, события — до погашения с запасом.
        #expect(src.body(0)["from"] as? String == "2026-11-01T00:00:00Z")
        #expect(src.body(0)["to"] as? String == "2026-12-08T00:00:00Z")
        #expect(src.body(0)["interval"] as? String == "CANDLE_INTERVAL_DAY")
        #expect(src.body(0)["instrumentId"] as? String == "u-bond")
        #expect(src.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer t.test")

        // Повтор: с дня последней цены (незакрытая свеча перезапишется), выплаты не изменились.
        src.requests = []
        let again = try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch)
        #expect(again.payouts == 0)
        #expect(src.body(0)["from"] as? String == "2026-12-07T00:00:00Z")
        #expect(try v.db.read { try Market.lastRefreshed($0) } == D("2026-12-07"))
    }

    @Test func historyIsLoadedInYearChunks() throws {
        let t = try TempStore()
        let (v, _) = try vault(t, start: "2024-03-01", instrument: Self.share)
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[]}"#)
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[]}"#)
        try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch)
        let candles = src.requests.indices.filter { src.requests[$0].url!.absoluteString.hasSuffix("GetCandles") }
        #expect(candles.map { src.body($0)["from"] as? String } == ["2024-03-01T00:00:00Z", "2025-03-01T00:00:00Z", "2026-03-01T00:00:00Z"])
        #expect(src.body(candles.last!)["to"] as? String == "2026-12-08T00:00:00Z")
    }

    @Test func vanishedFutureDividendIsCancelledAndComesBack() throws {
        let t = try TempStore()
        let (v, id) = try vault(t, instrument: Self.share)
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[{"close":{"units":"250","nano":0},"time":"2026-12-07T00:00:00Z"}]}"#)
        let past = #"{"dividendNet":{"currency":"rub","units":"35","nano":0},"recordDate":"2026-11-10T00:00:00Z","paymentDate":"2026-11-25T00:00:00Z"}"#
        let future = #"{"dividendNet":{"currency":"rub","units":"20","nano":500000000},"recordDate":"2027-01-12T00:00:00Z","paymentDate":"2027-02-01T00:00:00Z"}"#
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[\#(future),\#(past)]}"#)
        #expect(try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch).payouts == 2)
        #expect(try prices(v, id) == ["2026-12-07": [250_000_000_000, 0]])

        // Пропали оба: будущий отменён (И26), прошлый — история, не трогаем.
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[]}"#)
        #expect(try Market.refresh(v.db, today: D("2026-12-08"), fetch: src.fetch).cancelled == 1)
        #expect(try payouts(v) == [
            ["dividend", "2026-11-10", "2026-11-25", "35000000000", nil],
            ["dividend", "2027-01-12", "2027-02-01", "20500000000", "2026-12-08"],
        ])
        // Вернулся — снова в силе.
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[\#(future)]}"#)
        let back = try Market.refresh(v.db, today: D("2026-12-09"), fetch: src.fetch)
        #expect(back.payouts == 1)
        #expect(back.cancelled == 0)
        #expect(try payouts(v).last == ["dividend", "2027-01-12", "2027-02-01", "20500000000", nil])
    }

    @Test func payoutInForeignCurrencyIsAnErrorOfThatInstrument() throws {
        let t = try TempStore()
        let (v, _) = try vault(t, instrument: Self.share)
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[]}"#)
        src.replies["InstrumentsService/GetDividends"] = (200, """
            {"dividends":[{"dividendNet":{"currency":"usd","units":"1","nano":0},"recordDate":"2027-01-12T00:00:00Z","paymentDate":"2027-02-01T00:00:00Z"}]}
            """)
        let r = try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch)
        #expect(r.errors == ["Акция Пример: выплата в USD, бумага в RUB"])
        #expect(try payouts(v).isEmpty)
    }

    @Test func cryptoDailyPricesCappedAtYear() throws {
        let t = try TempStore()
        let (v, id) = try vault(t, start: "2020-01-01", token: false, instrument: """
            INSERT INTO instrument (kind, class, name, currency, source, source_key) VALUES ('crypto', 'crypto', 'Bitcoin', 'USD', 'coingecko', 'bitcoin')
            """)
        let src = FakeSources()
        // 2026-12-06 00:00 UTC, 2026-12-07 00:00 UTC и текущая цена того же дня — последняя за день побеждает.
        src.replies["coins/bitcoin/market_chart"] = (200, """
            {"prices":[[1796515200000, 90000.5],[1796601600000, 91000.25],[1796640000000, 91500.123456789]]}
            """)
        let r = try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch)
        #expect(r.errors.isEmpty) // без токена T-Invest крипте он не нужен
        #expect(try prices(v, id) == ["2026-12-06": [90_000_500_000_000, 0], "2026-12-07": [91_500_123_456_789, 0]])
        #expect(src.requests[0].url!.query()?.contains("days=365") == true)
    }

    @Test func coinGeckoRetriesOnceAndDefersFurtherCallsAfterAnother429() throws {
        let time = Mutex<TimeInterval>(0)
        let limit = CoinGeckoRateLimit(now: { time.withLock { $0 } }, sleep: { delay in time.withLock { $0 += delay } })
        let ok = HTTP.Response(status: 200, body: Data())
        var timestamps: [TimeInterval] = []
        func send(_ response: HTTP.Response) -> HTTP.Response {
            timestamps.append(time.withLock { $0 })
            return response
        }

        let recovering = try limit.send {
            send(timestamps.isEmpty ? HTTP.Response(status: 429, body: Data(), retryAfter: 6) : ok)
        }
        #expect(recovering.status == 200)
        #expect(timestamps == [0, 6])

        let blocked = try limit.send { send(HTTP.Response(status: 429, body: Data())) }
        #expect(blocked.status == 429)
        #expect(timestamps == [0, 6, 6, 66])
        #expect(try limit.send { send(ok) }.status == 429)
        #expect(timestamps == [0, 6, 6, 66])

        time.withLock { $0 = 126 }
        #expect(try limit.send { send(ok) }.status == 200)
        #expect(timestamps.last == 126)
    }

    @Test func coinGeckoPacesSuccessfulRequestsToFivePerMinute() throws {
        let time = Mutex<TimeInterval>(0)
        let limit = CoinGeckoRateLimit(now: { time.withLock { $0 } }, sleep: { delay in time.withLock { $0 += delay } })
        var timestamps: [TimeInterval] = []
        for _ in 0..<6 {
            _ = try limit.send {
                timestamps.append(time.withLock { $0 })
                return HTTP.Response(status: 200, body: Data())
            }
        }
        #expect(timestamps == [0, 0, 0, 0, 0, 60])
    }

    @Test func sourceErrorsBecomeAttentionUntilNextGoodRefresh() throws {
        let t = try TempStore()
        let (v, _) = try vault(t, token: false, instrument: Self.share)
        let r = try Market.refresh(v.db, today: D("2026-12-07"), fetch: offline)
        #expect(r.errors == ["Токен T-Invest не задан: Настройки → Источники"])
        let item = try #require(try v.db.read { try Ledger($0).attention(today: D("2026-12-07")) }.first { $0.rule == .sourceError })
        #expect(item.action.kind == .sources)
        #expect(item.detail == "Токен T-Invest не задан: Настройки → Источники")

        try v.db.write { try TInvest.setToken($0, "t.test") }
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (401, #"{"code":16,"message":"Authentication token is missing or invalid"}"#)
        #expect(try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch).errors
                == ["Акция Пример: T-Invest GetCandles: 401 Authentication token is missing or invalid"])

        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[]}"#)
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[]}"#)
        #expect(try Market.refresh(v.db, today: D("2026-12-07"), fetch: src.fetch).errors.isEmpty)
        #expect(try v.db.read { try Ledger($0).attention(today: D("2026-12-07")) }.allSatisfy { $0.rule != .sourceError })

        try v.db.write { try TInvest.setToken($0, " ") }
        #expect(try v.db.read { try TInvest.storedToken($0) } == nil)
    }

    @Test func agentRefreshCommand() throws {
        let t = try TempStore()
        let (v, _) = try vault(t, instrument: Self.share)
        let src = FakeSources()
        src.replies["MarketDataService/GetCandles"] = (200, #"{"candles":[{"close":{"units":"250","nano":0},"time":"2026-12-01T00:00:00Z"}]}"#)
        src.replies["InstrumentsService/GetDividends"] = (200, #"{"dividends":[]}"#)
        let reply = try agentCall("prices refresh", vault: v, fetch: src.fetch)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["prices"] as? Int == 1)
        #expect((result["errors"] as? [String])?.isEmpty == true)
    }

    @Test func cnyRateUrl() {
        #expect(CBR.url("CNY", from: D("2026-12-01"), to: D("2026-12-07")).absoluteString.hasSuffix("VAL_NM_RQ=R01375"))
        #expect(CBR.url(from: D("2026-12-01"), to: D("2026-12-07")).absoluteString.hasSuffix("VAL_NM_RQ=R01235"))
    }
}
