import GRDB

/// Сверки остатков (`balance_snapshot`): ручные из ⌘K и из партий импорта. `stash balances list | delete`.
public enum Balances {
    /// Сверки по дате (новые сверху); `account`, `from`, `to` сужают выборку.
    public static func list(_ db: Database, account: String? = nil, from: Day? = nil, to: Day? = nil) throws -> [BalanceRow] {
        var conditions: [String] = []
        var arguments: StatementArguments = []
        if let account {
            conditions.append("b.account_id = ?")
            _ = arguments.append(contentsOf: [try accountID(db, account)])
        }
        if let from { conditions.append("b.date >= ?"); _ = arguments.append(contentsOf: [from.text]) }
        if let to { conditions.append("b.date <= ?"); _ = arguments.append(contentsOf: [to.text]) }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        return try Row.fetchAll(db, sql: """
            SELECT b.id, b.date, a.name AS account, b.amount_minor, a.currency, cur.scale
            FROM balance_snapshot b JOIN account a ON a.id = b.account_id JOIN currency cur ON cur.code = a.currency
            \(filter) ORDER BY b.date DESC, a.name
            """, arguments: arguments).map(row)
    }

    /// Удаляет сверку счёта на дату; баланс снова считается от предыдущей сверки. Возвращает удалённую.
    public static func delete(_ db: Database, account: String, date: Day) throws -> BalanceRow {
        guard let deleted = try list(db, account: account, from: date, to: date).first else {
            throw APIError(.notFound, "У счёта «\(account)» нет сверки на \(date.text)")
        }
        try db.execute(sql: "DELETE FROM balance_snapshot WHERE id = ?", arguments: [deleted.id])
        return deleted
    }

    private static func accountID(_ db: Database, _ name: String) throws -> Int64 {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM account WHERE name = ?", arguments: [name]) else {
            throw APIError(.notFound, "Нет счёта «\(name)»")
        }
        return id
    }

    private static func row(_ r: Row) -> BalanceRow {
        BalanceRow(id: r["id"], date: r["date"], account: r["account"],
                   amount: Money.format(r["amount_minor"], scale: r["scale"]), currency: r["currency"])
    }
}
