import Foundation
import GRDB

/// Итог обновления рынка: сколько записано и что не получилось.
public struct MarketRefresh: Codable, Sendable, Equatable {
    /// Инструментов, по которым источник ответил.
    public var instruments = 0
    /// Записанных цен (дней).
    public var prices = 0
    /// Новых или изменившихся выплат.
    public var payouts = 0
    /// Выплат, пропавших из ответа источника (И26).
    public var cancelled = 0
    public var errors: [String] = []
}

/// Цены и выплаты инструментов источников (И12–И16, И26). Один путь для ежедневной автоматики,
/// `prices refresh` и истории при `instruments add`: по каждому инструменту — дневные цены от последней записанной
/// (её день перезаписывается: незакрытая свеча становится закрытой) до сегодня, без записей — от начала данных сейфа;
/// выплаты — от начала данных сейфа, будущие целиком. Сеть — вне транзакции, запись — одной транзакцией.
public enum Market {
    static let errorKey = "market_error", refreshedKey = "market_refreshed"

    /// Инструмент к обновлению.
    struct Target: Sendable {
        let id: Int64
        let name: String
        let source: String
        let key: String
        let kind: String
        let currency: String
        let nominalNano: Int64?
        let maturity: Day?
        /// Цены — с этого дня.
        let from: Day
        /// Выплаты — с этого дня.
        let payoutsFrom: Day
    }

    struct Price: Sendable, Equatable { let day: Day; let nano: Int64; let aci: Int64 }
    struct Payout: Sendable, Equatable { let kind: String; let record: Day; let pay: Day; let amount: Int64? }

    /// Ответ источника по инструменту. `payouts == nil` — у инструмента нет выплат (крипта).
    struct Loaded: Sendable {
        var prices: [Price] = []
        var nominalNano: Int64?
        var payouts: [Payout]?
        var payoutsTo: Day?
    }

    /// Обновить все инструменты источников или один (`only` — при добавлении). Итог всех (`only == nil`) пишется
    /// в настройки сейфа: ошибка становится пунктом «Требует внимания».
    @discardableResult
    public static func refresh(_ writer: some DatabaseWriter, today: Day, fetch: HTTP.Fetch, only: Int64? = nil) throws -> MarketRefresh {
        let (targets, token) = try writer.read { (db: Database) throws -> ([Target], String?) in
            (try Self.targets(db, today: today, only: only), try TInvest.storedToken(db))
        }
        var result = MarketRefresh(), loaded: [(Target, Loaded)] = []
        if token == nil, targets.contains(where: { $0.source == "tinvest" }) { result.errors.append(TInvest.noToken.message) }
        for t in targets {
            do {
                switch t.source {
                case "tinvest": if let token { loaded.append((t, try TInvest.load(t, today: today, token: token, fetch: fetch))) }
                default: loaded.append((t, try CoinGecko.load(t, today: today, fetch: fetch)))
                }
            } catch {
                result.errors.append("\(t.name): \((error as? APIError)?.message ?? error.localizedDescription)")
            }
        }
        result.instruments = loaded.count
        return try writer.write { db in
            for (t, l) in loaded { try store(db, t, l, today: today, into: &result) }
            if only == nil {
                try db.execute(sql: "INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)", arguments: [refreshedKey, today.text])
                if result.errors.isEmpty {
                    try db.execute(sql: "DELETE FROM setting WHERE key = ?", arguments: [errorKey])
                } else {
                    try db.execute(sql: "INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)",
                                   arguments: [errorKey, result.errors.joined(separator: "\n")])
                }
            }
            return result
        }
    }

    /// Ошибки последнего обновления, по строке на инструмент; `nil` — всё обновилось.
    public static func lastErrors(_ db: Database) throws -> [String]? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [errorKey])
            .map { $0.split(separator: "\n").map(String.init) }
    }

    /// День последнего обновления всех инструментов.
    public static func lastRefreshed(_ db: Database) throws -> Day? {
        try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [refreshedKey]).map(Day.init)
    }

    static func targets(_ db: Database, today: Day, only: Int64?) throws -> [Target] {
        let start = min(try DataBounds.earliest(db) ?? today, today)
        return try Row.fetchAll(db, sql: """
            SELECT i.*, (SELECT MAX(date) FROM price WHERE instrument_id = i.id) AS last
            FROM instrument i WHERE i.source <> 'manual' AND (? IS NULL OR i.id = ?) ORDER BY i.id
            """, arguments: [only, only]).compactMap { r in
            guard !USDT.matches(r) else { return nil }
            let currency: String = r["currency"]
            let scale = try Currencies.scale(db, currency)
            let last = try (r["last"] as String?).map(Day.init), maturity = try (r["maturity_date"] as String?).map(Day.init)
            // Погашенная облигация с ценой на день погашения больше не нужна: стоимость 0, выплаты уже записаны.
            if let maturity, let last, last >= maturity { return nil }
            return Target(id: r["id"], name: r["name"], source: r["source"], key: r["source_key"], kind: r["kind"], currency: currency,
                          nominalNano: (r["nominal_minor"] as Int64?).map { $0 * pow10(Schema.priceScale - scale) },
                          maturity: maturity, from: min(last ?? start, today), payoutsFrom: start)
        }
    }

    static func store(_ db: Database, _ t: Target, _ l: Loaded, today: Day, into r: inout MarketRefresh) throws {
        for p in l.prices {
            try db.execute(sql: "INSERT OR REPLACE INTO price (instrument_id, date, price_nano, aci_nano) VALUES (?, ?, ?, ?)",
                           arguments: [t.id, p.day.text, p.nano, p.aci])
            r.prices += 1
        }
        if let n = l.nominalNano {
            let scale = try Currencies.scale(db, t.currency)
            try db.execute(sql: "UPDATE instrument SET nominal_minor = ? WHERE id = ?",
                           arguments: [Ledger.round(Decimal(n) / Decimal(pow10(Schema.priceScale - scale))), t.id])
        }
        guard let payouts = l.payouts, let to = l.payoutsTo else { return }
        for p in payouts {
            try db.execute(sql: """
                INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (instrument_id, kind, record_date) DO UPDATE
                SET pay_date = excluded.pay_date, amount_nano = excluded.amount_nano, fetched_at = excluded.fetched_at, cancelled_at = NULL
                WHERE pay_date IS NOT excluded.pay_date OR amount_nano IS NOT excluded.amount_nano OR cancelled_at IS NOT NULL
                """, arguments: [t.id, p.kind, p.record.text, p.pay.text, p.amount, today.text])
            r.payouts += db.changesCount
        }
        // И26: будущая выплата, которой больше нет в ответе за тот же диапазон, — отменена.
        let seen = Set(payouts.map { "\($0.kind)|\($0.record.text)" })
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, kind, record_date FROM payout
            WHERE instrument_id = ? AND cancelled_at IS NULL AND record_date >= ? AND record_date BETWEEN ? AND ?
            """, arguments: [t.id, today.text, t.payoutsFrom.text, to.text])
        for row in rows where !seen.contains("\(row["kind"] as String)|\(row["record_date"] as String)") {
            try db.execute(sql: "UPDATE payout SET cancelled_at = ? WHERE id = ?", arguments: [today.text, row["id"] as Int64])
            r.cancelled += 1
        }
    }

    static func pow10(_ n: Int) -> Int64 { (0..<n).reduce(1) { acc, _ in acc * 10 } }

    /// Отрезки не длиннее года: дневные свечи T-Invest за 7 лет одним запросом не отдаются.
    static func chunks(_ from: Day, _ to: Day) -> [(Day, Day)] {
        var out: [(Day, Day)] = [], a = from
        while a <= to {
            let b = min(a.adding(days: 364), to)
            out.append((a, b))
            a = b.next
        }
        return out
    }
}

extension TInvest {
    /// `"2026-12-07T00:00:00Z"` → день. Даты свечей, НКД и событий T-Invest — полночь UTC нужного дня.
    static func day(_ value: Any?) -> Day? {
        (value as? String).flatMap { try? Day(String($0.prefix(10))) }
    }

    static func range(_ from: Day, _ to: Day) -> [String: Any] {
        ["from": "\(from.text)T00:00:00Z", "to": "\(to.next.text)T00:00:00Z"]
    }

    /// Сумма выплаты в 10⁻⁹ валюты бумаги; 0 и пусто — сумма неизвестна (флоатер). Чужая валюта — ошибка.
    static func amount(_ value: Any?, currency: String) throws -> Int64? {
        guard let money = value as? [String: Any] else { return nil }
        let n = nano(money)
        guard n > 0 else { return nil }
        let code = (money["currency"] as? String ?? "").uppercased()
        guard code.isEmpty || code == currency else { throw APIError(.source, "выплата в \(code), бумага в \(currency)") }
        return n
    }

    /// Цены (свечи; у облигаций — % от номинала на дату и НКД из `GetAccruedInterests`), события облигаций
    /// (`GetBondEvents`: купоны и возврат номинала) или дивиденды (`GetDividends`).
    static func load(_ t: Market.Target, today: Day, token: String, fetch: HTTP.Fetch) throws -> Market.Loaded {
        let id: [String: Any] = ["instrumentId": t.key]
        var closes: [Day: Int64] = [:]
        for (a, b) in Market.chunks(t.from, today) {
            let reply = try call("MarketDataService/GetCandles", id.merging(range(a, b)) { $1 }.merging(["interval": "CANDLE_INTERVAL_DAY"]) { $1 },
                                 token: token, fetch: fetch)
            for c in reply["candles"] as? [[String: Any]] ?? [] {
                if let d = day(c["time"]), let close = c["close"] as? [String: Any] { closes[d] = nano(close) }
            }
        }
        var out = Market.Loaded()
        if t.kind == "bond" {
            var aci: [Day: (value: Int64, nominal: Int64?)] = [:]
            for (a, b) in Market.chunks(t.from, today) {
                let reply = try call("InstrumentsService/GetAccruedInterests", id.merging(range(a, b)) { $1 }, token: token, fetch: fetch)
                for x in reply["accruedInterests"] as? [[String: Any]] ?? [] {
                    if let d = day(x["date"]) {
                        aci[d] = ((x["value"] as? [String: Any]).map(nano) ?? 0, (x["nominal"] as? [String: Any]).map(nano).flatMap { $0 > 0 ? $0 : nil })
                    }
                }
            }
            out.nominalNano = aci.max { $0.key < $1.key }?.value.nominal
            out.prices = try closes.sorted { $0.key < $1.key }.map { d, percent in
                guard let nominal = aci[d]?.nominal ?? out.nominalNano ?? t.nominalNano else {
                    throw APIError(.source, "нет номинала на \(d.text)")
                }
                let price = Ledger.round(Decimal(percent) * Decimal(nominal) / Decimal(100 * 1_000_000_000))
                return Market.Price(day: d, nano: price, aci: aci[d]?.value ?? 0)
            }
            let to = max(t.maturity ?? today, today).adding(days: 366 * 5)
            let reply = try call("InstrumentsService/GetBondEvents", id.merging(range(t.payoutsFrom, to)) { $1 }, token: token, fetch: fetch)
            out.payoutsTo = to
            out.payouts = try (reply["events"] as? [[String: Any]] ?? []).compactMap { e in
                let kind: String
                switch e["eventType"] as? String {
                case "EVENT_TYPE_CPN": kind = "coupon"
                case "EVENT_TYPE_MTY": kind = "principal"
                default: return nil
                }
                guard let pay = day(e["payDate"]) ?? day(e["eventDate"]) else { return nil }
                return Market.Payout(kind: kind, record: min(day(e["fixDate"]) ?? pay, pay), pay: pay,
                                     amount: try amount(e["payOneBond"], currency: t.currency))
            }
        } else {
            out.prices = closes.sorted { $0.key < $1.key }.map { Market.Price(day: $0.key, nano: $0.value, aci: 0) }
            let to = today.adding(days: 366 * 2)
            let reply = try call("InstrumentsService/GetDividends", id.merging(range(t.payoutsFrom, to)) { $1 }, token: token, fetch: fetch)
            out.payoutsTo = to
            out.payouts = try (reply["dividends"] as? [[String: Any]] ?? []).compactMap { x in
                guard let pay = day(x["paymentDate"]), let record = day(x["recordDate"]) ?? day(x["lastBuyDate"]) else { return nil }
                return Market.Payout(kind: "dividend", record: min(record, pay), pay: pay, amount: try amount(x["dividendNet"], currency: t.currency))
            }
        }
        return out
    }
}

extension CoinGecko {
    /// Дневные цены в долларах (`market_chart`, без ключа — не глубже 365 дней). Последняя точка — текущая цена.
    static func load(_ t: Market.Target, today: Day, fetch: HTTP.Fetch) throws -> Market.Loaded {
        let days = min(365, today.days(since: t.from) + 1)
        guard let chart = try call("coins/\(t.key)/market_chart?vs_currency=usd&days=\(days)&interval=daily", fetch: fetch) as? [String: Any],
              let points = chart["prices"] as? [[NSNumber]] else { throw APIError(.source, "CoinGecko: нет цен «\(t.key)»") }
        var byDay: [Day: Int64] = [:]
        for p in points where p.count == 2 {
            let d = Day(ordinal: Int(p[0].int64Value / 86_400_000))
            guard d >= t.from, d <= today, let price = Decimal(string: p[1].stringValue) else { continue }
            byDay[d] = Ledger.round(price * 1_000_000_000)
        }
        return Market.Loaded(prices: byDay.sorted { $0.key < $1.key }.map { Market.Price(day: $0.key, nano: $0.value, aci: 0) })
    }
}
