import GRDB

/// Удаление отдельных операций: `stash ops delete --ids 1,2`. Партию целиком откатывает `batch undo`.
public enum Ops {
    /// Удаляет операции по id и возвращает удалённые. Перевод удаляется парой: половина без второй ломает балансы.
    /// Операцию, к которой привязан возврат, удалить нельзя, пока возврат не в том же списке.
    public static func delete(_ db: Database, ids: [Int64]) throws -> [OperationRow] {
        guard !ids.isEmpty else { throw APIError(.badInput, "--ids — номера операций через запятую: 1,2,3") }
        var targets = Set<Int64>()
        for id in ids {
            guard let row = try Row.fetchOne(db, sql: "SELECT kind, link_id FROM operation WHERE id = ?", arguments: [id]) else {
                throw APIError(.notFound, "Нет операции \(id)")
            }
            targets.insert(id)
            if row["kind"] as String == "transfer" {
                let link: Int64? = row["link_id"]
                targets.formUnion(try Int64.fetchAll(db, sql: """
                    SELECT id FROM operation WHERE kind = 'transfer' AND (link_id = ?1 OR id = ?2 OR (?2 IS NOT NULL AND link_id = ?2))
                    """, arguments: [id, link]))
            }
        }
        let list = targets.sorted().map(String.init).joined(separator: ",")
        let refunds = try Int64.fetchAll(db, sql: """
            SELECT id FROM operation WHERE kind = 'refund' AND link_id IN (\(list)) AND id NOT IN (\(list)) ORDER BY id
            """)
        if !refunds.isEmpty {
            throw APIError(.conflict, "К операциям привязаны возвраты \(refunds.map(String.init).joined(separator: ", ")): удалите их вместе")
        }
        let deleted = try Queries.operations(db, where: "o.id IN (\(list))", [])
        try db.execute(sql: "DELETE FROM operation WHERE id IN (\(list))")
        return deleted
    }
}

/// Записи за период (`period_entry`): P&L брокера, доходы и расходы без операций. `stash periods list | delete`.
public enum Periods {
    /// Записи, пересекающие [from, to], по дате конца; `category` сужает выборку.
    public static func list(_ db: Database, from: Day? = nil, to: Day? = nil, category: String? = nil) throws -> [PeriodRow] {
        var conditions: [String] = []
        var arguments: StatementArguments = []
        if let from { conditions.append("p.to_date >= ?"); _ = arguments.append(contentsOf: [from.text]) }
        if let to { conditions.append("p.from_date <= ?"); _ = arguments.append(contentsOf: [to.text]) }
        if let category {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM category WHERE name = ?)", arguments: [category]) == true else {
                throw APIError(.notFound, "Нет категории «\(category)»")
            }
            conditions.append("c.name = ?"); _ = arguments.append(contentsOf: [category])
        }
        return try rows(db, where: conditions.isEmpty ? "1" : conditions.joined(separator: " AND "), arguments)
    }

    /// Удаляет запись по id и возвращает её.
    public static func delete(_ db: Database, id: Int64) throws -> PeriodRow {
        guard let deleted = try rows(db, where: "p.id = ?", [id]).first else { throw APIError(.notFound, "Нет записи за период \(id)") }
        try db.execute(sql: "DELETE FROM period_entry WHERE id = ?", arguments: [id])
        return deleted
    }

    static func rows(_ db: Database, where condition: String, _ arguments: StatementArguments) throws -> [PeriodRow] {
        try Row.fetchAll(db, sql: """
            SELECT p.id, p.from_date, p.to_date, c.kind, c.name AS category, p.amount_minor, p.currency, cur.scale, p.note,
                   (SELECT group_concat(t.name, char(31)) FROM period_entry_tag pt JOIN tag t ON t.id = pt.tag_id
                     WHERE pt.period_entry_id = p.id) AS tags
            FROM period_entry p JOIN category c ON c.id = p.category_id JOIN currency cur ON cur.code = p.currency
            WHERE \(condition) ORDER BY p.to_date, p.id
            """, arguments: arguments).map { r in
            PeriodRow(id: r["id"], from: r["from_date"], to: r["to_date"], kind: r["kind"], category: r["category"],
                      amount: Money.format(r["amount_minor"], scale: r["scale"]), currency: r["currency"], note: r["note"],
                      tags: (r["tags"] as String?)?.split(separator: "\u{1F}").map(String.init).sorted() ?? [])
        }
    }
}
