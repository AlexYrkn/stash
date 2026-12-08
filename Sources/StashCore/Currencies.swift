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
}
