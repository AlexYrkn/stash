import GRDB

/// Операция глазами агента: сумма — десятичная строка (Д1), счёт и категория — по имени.
public struct OperationRow: Codable, Equatable, Sendable {
    public let id: Int64
    public let date: String
    public let amount: String
    public let currency: String
    public let account: String
    public let kind: String
    public let category: String?
    public let merchant: String?
    public let bankCategory: String?
    public let note: String?
    public let tags: [String]
    public let linkId: Int64?
    public let batchId: Int64?
}

public enum Queries {
    /// `stash query ops`: операции за [from, to] включительно, по дате и id. Неизвестный счёт или категория — `not_found`.
    public static func ops(_ db: Database, from: Day, to: Day, account: String? = nil, category: String? = nil) throws -> [OperationRow] {
        var clauses = ["o.date BETWEEN ? AND ?"]
        var arguments: [(any DatabaseValueConvertible)?] = [from.text, to.text]
        if let account {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM account WHERE name = ?)", arguments: [account]) == true else {
                throw APIError(.notFound, "Нет счёта «\(account)»")
            }
            clauses.append("a.name = ?")
            arguments.append(account)
        }
        if let category {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM category WHERE name = ?)", arguments: [category]) == true else {
                throw APIError(.notFound, "Нет категории «\(category)»")
            }
            clauses.append("c.name = ?")
            arguments.append(category)
        }
        return try operations(db, where: clauses.joined(separator: " AND "), StatementArguments(arguments))
    }

    static func operations(_ db: Database, where condition: String, _ arguments: StatementArguments) throws -> [OperationRow] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.id, o.date, o.amount_minor, o.currency, cur.scale, a.name AS account, o.kind, c.name AS category,
                   o.merchant, o.bank_category, o.note, o.link_id, o.batch_id,
                   (SELECT group_concat(t.name, char(31)) FROM operation_tag ot JOIN tag t ON t.id = ot.tag_id
                     WHERE ot.operation_id = o.id) AS tags
            FROM operation o
            JOIN account a ON a.id = o.account_id
            JOIN currency cur ON cur.code = o.currency
            LEFT JOIN category c ON c.id = o.category_id
            WHERE \(condition)
            ORDER BY o.date, o.id
            """, arguments: arguments)
        return rows.map { row in
            OperationRow(
                id: row["id"], date: row["date"],
                amount: Money.format(row["amount_minor"], scale: row["scale"]), currency: row["currency"],
                account: row["account"], kind: row["kind"], category: row["category"],
                merchant: row["merchant"], bankCategory: row["bank_category"], note: row["note"],
                tags: (row["tags"] as String?)?.split(separator: "\u{1F}").map(String.init).sorted() ?? [],
                linkId: row["link_id"], batchId: row["batch_id"])
        }
    }
}
