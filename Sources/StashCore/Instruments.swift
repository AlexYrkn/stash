import Foundation
import GRDB

/// Инструмент в сейфе — для агента и экранов.
public struct InstrumentInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var name: String
    public var ticker: String?
    public var isin: String?
    public var kind: String
    public var assetClass: String
    public var currency: String
    public var source: String
    public var key: String?
    public var nominal: String?
    public var floating: Bool
    public var maturity: Day?
    /// Последняя цена единицы с НКД в валюте инструмента и её дата.
    public var price: String?
    public var priceDate: Day?

    public var isUSDT: Bool { USDT.matches(kind: kind, currency: currency, source: source, key: key, ticker: ticker) }

    enum CodingKeys: String, CodingKey {
        case id, name, ticker, isin, kind, currency, source, key, nominal, floating, maturity, price, priceDate
        case assetClass = "class"
    }
}

/// USDT из справочника CoinGecko и раннего демо с ручным тикером.
enum USDT {
    static let unitNano: Int64 = 1_000_000_000

    static func matches(kind: String, currency: String, source: String, key: String?, ticker: String?) -> Bool {
        kind == "crypto" && currency == "USD"
            && ((source == "coingecko" && key == "tether") || (source == "manual" && ticker == "USDT"))
    }

    static func matches(_ row: Row) -> Bool {
        matches(kind: row["kind"], currency: row["currency"], source: row["source"], key: row["source_key"], ticker: row["ticker"])
    }
}

/// Справочник инструментов: поиск в источниках, добавление, класс, ручные цены (И19, И21, И27).
public enum Instruments {
    /// Поиск в источнике. Агент не угадывает идентификаторы: берёт `key` отсюда для `add`.
    public static func find(query: String, source: String, token: String?, fetch: HTTP.Fetch) throws -> [InstrumentCandidate] {
        switch source {
        case "tinvest":
            guard let token else { throw TInvest.noToken }
            return try TInvest.find(query, token: token, fetch: fetch)
        case "coingecko": return try CoinGecko.find(query, fetch: fetch)
        default: throw APIError(.badInput, "Источник поиска: tinvest или coingecko; получено «\(source)»")
        }
    }

    /// Карточка из источника для `add`. Сеть — до записи, вне транзакции.
    static func details(_ token: String?, source: String, key: String, fetch: HTTP.Fetch) throws -> InstrumentDetails {
        switch source {
        case "tinvest":
            guard let token else { throw TInvest.noToken }
            return try TInvest.details(key, token: token, fetch: fetch)
        case "coingecko": return try CoinGecko.details(key, fetch: fetch)
        default: throw APIError(.badInput, "Источник: tinvest, coingecko или manual; получено «\(source)»")
        }
    }

    /// Класс по умолчанию (И27): по виду и валюте; правится `setClass`.
    static func defaultClass(kind: String, currency: String) -> String {
        switch kind {
        case "share": "stocks"
        case "bond": currency == "RUB" ? "bonds" : "fx_bonds"
        case "fund": "fund"
        case "crypto": "crypto"
        default: "other"
        }
    }

    /// Добавить инструмент источника. Уже есть с тем же ключом — возвращается как есть.
    static func add(_ db: Database, source: String, key: String, details d: InstrumentDetails, assetClass: String?) throws -> InstrumentInfo {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM instrument WHERE source = ? AND source_key = ?", arguments: [source, key]) {
            return try info(db, id)
        }
        return try insert(db, source: source, key: key, details: d, assetClass: assetClass)
    }

    /// Ручной инструмент (ОПИФ и всё, чего нет в источниках): цену вводят `prices set`.
    public static func addManual(_ db: Database, name: String, kind: String, currency: String, assetClass: String?) throws -> InstrumentInfo {
        guard Schema.instrumentKinds.contains(kind) else {
            throw APIError(.badInput, "Вид: \(Schema.instrumentKinds.joined(separator: ", ")); получено «\(kind)»")
        }
        _ = try Currencies.scale(db, currency)
        guard try Int64.fetchOne(db, sql: "SELECT id FROM instrument WHERE source = 'manual' AND name = ?", arguments: [name]) == nil else {
            throw APIError(.conflict, "Ручной инструмент «\(name)» уже есть")
        }
        return try insert(db, source: "manual", key: nil, details: InstrumentDetails(name: name, kind: kind, currency: currency), assetClass: assetClass)
    }

    private static func insert(_ db: Database, source: String, key: String?, details d: InstrumentDetails, assetClass: String?) throws -> InstrumentInfo {
        let cls = assetClass ?? defaultClass(kind: d.kind, currency: d.currency)
        try checkClass(cls)
        let scale = try Currencies.scale(db, d.currency)
        let nominal = d.nominalNano.map { Ledger.round(Decimal($0) / pow(Decimal(10), Schema.priceScale - scale)) }
        try db.execute(sql: """
            INSERT INTO instrument (kind, class, name, ticker, isin, currency, source, source_key, nominal_minor, floating, maturity_date)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [d.kind, cls, d.name, d.ticker, d.isin, d.currency, source, key, nominal, d.floating, d.maturity?.text])
        return try info(db, db.lastInsertedRowID)
    }

    public static func setClass(_ db: Database, id: Int64, assetClass: String) throws -> InstrumentInfo {
        try checkClass(assetClass)
        try db.execute(sql: "UPDATE instrument SET class = ? WHERE id = ?", arguments: [assetClass, id])
        guard db.changesCount > 0 else { throw APIError(.notFound, "Нет инструмента \(id)") }
        return try info(db, id)
    }

    /// Цена ручного инструмента на дату (за единицу, с НКД — отдельно). У источников цены пишет автоматика.
    public static func setPrice(_ db: Database, id: Int64, date: Day, price: String, aci: String?) throws -> InstrumentInfo {
        let current = try info(db, id)
        guard !current.isUSDT else { throw APIError(.badInput, "В учёте 1 USDT = $1") }
        guard current.source == "manual" else {
            throw APIError(.badInput, "Цены «\(current.name)» приходят из \(current.source == "tinvest" ? "T-Invest" : "CoinGecko"); вручную — только у ручных инструментов")
        }
        let (p, a) = (try Money.parse(price, scale: Schema.priceScale), try Money.parse(aci ?? "0", scale: Schema.priceScale))
        guard p >= 0, a >= 0 else { throw APIError(.badInput, "Цена и НКД не бывают отрицательными") }
        try db.execute(sql: "INSERT OR REPLACE INTO price (instrument_id, date, price_nano, aci_nano) VALUES (?, ?, ?, ?)",
                       arguments: [id, date.text, p, a])
        return try info(db, id)
    }

    public static func list(_ db: Database) throws -> [InstrumentInfo] {
        try Int64.fetchAll(db, sql: "SELECT id FROM instrument ORDER BY name, id").map { try info(db, $0) }
    }

    static func info(_ db: Database, _ id: Int64) throws -> InstrumentInfo {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT i.*, p.date AS price_date, p.price_nano + p.aci_nano AS unit
            FROM instrument i LEFT JOIN price p ON p.instrument_id = i.id
                AND p.date = (SELECT MAX(date) FROM price WHERE instrument_id = i.id)
            WHERE i.id = ?
            """, arguments: [id]) else { throw APIError(.notFound, "Нет инструмента \(id)") }
        let currency: String = r["currency"]
        let scale = try Currencies.scale(db, currency)
        return InstrumentInfo(
            id: id, name: r["name"], ticker: r["ticker"], isin: r["isin"], kind: r["kind"], assetClass: r["class"], currency: currency,
            source: r["source"], key: r["source_key"],
            nominal: (r["nominal_minor"] as Int64?).map { Money.format($0, scale: scale) },
            floating: r["floating"], maturity: try (r["maturity_date"] as String?).map(Day.init),
            price: (USDT.matches(r) ? USDT.unitNano : r["unit"] as Int64?).map { Portfolio.text($0, Schema.priceScale) },
            priceDate: try USDT.matches(r) ? nil : (r["price_date"] as String?).map(Day.init))
    }

    private static func checkClass(_ cls: String) throws {
        guard Schema.instrumentClasses.contains(cls) else {
            throw APIError(.badInput, "Класс: \(Schema.instrumentClasses.joined(separator: ", ")); получено «\(cls)»")
        }
    }
}
