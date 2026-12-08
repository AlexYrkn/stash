import GRDB

/// Справочник валют сейфа (таблица `currency`).
public enum Currencies {
    /// Знаков после точки у валюты: RUB/USD — 2, BTC — 8. Неизвестная валюта — `not_found`.
    public static func scale(_ db: Database, _ code: String) throws -> Int {
        guard let scale = try Int.fetchOne(db, sql: "SELECT scale FROM currency WHERE code = ?", arguments: [code]) else {
            throw APIError(.notFound, "Неизвестная валюта: \(code)")
        }
        return scale
    }

    /// Все валюты сейфа: RUB, USD, остальной фиат, потом крипта.
    public static func codes(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT code FROM currency ORDER BY kind = 'crypto', code != 'RUB', code != 'USD', code")
    }
}
