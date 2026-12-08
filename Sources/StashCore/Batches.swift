import Foundation
import GRDB

public struct BatchInfo: Codable, Equatable, Sendable {
    public let id: Int64
    public let kind: String
    public let source: String
    public let sha256: String
    public let createdAt: String
    public let undone: Bool
    public let undoneAt: String?
    /// Сколько записей сейчас в БД по разделам (у откаченной партии пусто).
    public let counts: [String: Int]
}

public struct BalanceRow: Codable, Equatable, Sendable {
    public let id: Int64
    public let date: String
    public let account: String
    public let amount: String
    public let currency: String
}

public struct PeriodRow: Codable, Equatable, Sendable {
    public let id: Int64
    public let from: String
    public let to: String
    public let kind: String
    public let category: String
    public let amount: String
    public let currency: String
    public let note: String?
    public let tags: [String]
}

public struct PlannedRow: Codable, Equatable, Sendable {
    public let id: Int64
    public let name: String
    public let kind: String
    public let category: String?
    public let amount: String
    public let currency: String
    public let schedule: String
    public let date: String?
    public let dayOfMonth: Int?
    public let fromMonth: String?
    public let toMonth: String?
    public let security: String?
    public let tag: String?
    public let source: String
}

public struct FXRow: Codable, Equatable, Sendable {
    public let date: String
    public let currency: String
    public let rate: Double
}

public struct BatchDetail: Codable, Equatable, Sendable {
    public let info: BatchInfo
    public let operations: [OperationRow]
    public let balances: [BalanceRow]
    public let periods: [PeriodRow]
    public let planned: [PlannedRow]
    public let fx: [FXRow]
}

/// `stash batch list | <id> | undo <id>`.
public enum Batches {
    private static let tables = [
        ("operations", "operation"), ("balances", "balance_snapshot"), ("periods", "period_entry"),
        ("planned", "planned"), ("fx", "fx_rate"),
    ]

    public static func list(_ db: Database) throws -> [BatchInfo] {
        try Row.fetchAll(db, sql: "SELECT * FROM batch ORDER BY id").map { try info($0, db) }
    }

    public static func show(_ db: Database, id: Int64) throws -> BatchDetail {
        let info = try info(try row(db, id), db)
        let arguments: StatementArguments = [id]
        let balances = try Row.fetchAll(db, sql: """
            SELECT b.id, b.date, a.name AS account, b.amount_minor, a.currency, cur.scale
            FROM balance_snapshot b JOIN account a ON a.id = b.account_id JOIN currency cur ON cur.code = a.currency
            WHERE b.batch_id = ? ORDER BY b.date, b.id
            """, arguments: arguments).map { r in
            BalanceRow(id: r["id"], date: r["date"], account: r["account"],
                       amount: Money.format(r["amount_minor"], scale: r["scale"]), currency: r["currency"])
        }
        let periods = try Row.fetchAll(db, sql: """
            SELECT p.id, p.from_date, p.to_date, c.kind, c.name AS category, p.amount_minor, p.currency, cur.scale, p.note,
                   (SELECT group_concat(t.name, char(31)) FROM period_entry_tag pt JOIN tag t ON t.id = pt.tag_id
                     WHERE pt.period_entry_id = p.id) AS tags
            FROM period_entry p JOIN category c ON c.id = p.category_id JOIN currency cur ON cur.code = p.currency
            WHERE p.batch_id = ? ORDER BY p.to_date, p.id
            """, arguments: arguments).map { r in
            PeriodRow(id: r["id"], from: r["from_date"], to: r["to_date"], kind: r["kind"], category: r["category"],
                      amount: Money.format(r["amount_minor"], scale: r["scale"]), currency: r["currency"], note: r["note"],
                      tags: (r["tags"] as String?)?.split(separator: "\u{1F}").map(String.init).sorted() ?? [])
        }
        let planned = try Row.fetchAll(db, sql: """
            SELECT p.*, cur.scale, c.name AS category_name, t.name AS tag_name
            FROM planned p JOIN currency cur ON cur.code = p.currency
            LEFT JOIN category c ON c.id = p.category_id LEFT JOIN tag t ON t.id = p.tag_id
            WHERE p.batch_id = ? ORDER BY p.id
            """, arguments: arguments).map { r in
            PlannedRow(id: r["id"], name: r["name"], kind: r["kind"], category: r["category_name"],
                       amount: Money.format(r["amount_minor"], scale: r["scale"]), currency: r["currency"],
                       schedule: r["schedule"], date: r["date"], dayOfMonth: r["day_of_month"],
                       fromMonth: r["from_month"], toMonth: r["to_month"], security: r["security"],
                       tag: r["tag_name"], source: r["source"])
        }
        let fx = try Row.fetchAll(db, sql: "SELECT date, currency, rate FROM fx_rate WHERE batch_id = ? ORDER BY date, currency",
                                  arguments: arguments).map { FXRow(date: $0["date"], currency: $0["currency"], rate: $0["rate"]) }
        return BatchDetail(
            info: info, operations: try Queries.operations(db, where: "o.batch_id = ?", arguments),
            balances: balances, periods: periods, planned: planned, fx: fx)
    }

    /// Удаляет записи партии (теги операций и периодов — каскадом) и ставит `undone_at`. Партия остаётся в списке.
    public static func undo(_ db: Database, id: Int64, now: Date = .now) throws {
        let batch = try row(db, id)
        guard (batch["undone_at"] as String?) == nil else { throw APIError(.conflict, "Партия \(id) уже откачена") }
        let dependents = try Int64.fetchAll(db, sql: """
            SELECT DISTINCT o.batch_id FROM operation o
            WHERE o.link_id IN (SELECT id FROM operation WHERE batch_id = ?) AND o.batch_id IS NOT ?
            ORDER BY o.batch_id
            """, arguments: [id, id])
        guard dependents.isEmpty else {
            throw APIError(.conflict, "На операции партии \(id) ссылаются возвраты из партий \(dependents.map(String.init).joined(separator: ", ")) — сначала откати их")
        }
        for (_, table) in tables { try db.execute(sql: "DELETE FROM \(table) WHERE batch_id = ?", arguments: [id]) }
        try db.execute(sql: "UPDATE batch SET undone_at = ? WHERE id = ?", arguments: [Importer.timestamp(now), id])
    }

    private static func row(_ db: Database, _ id: Int64) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM batch WHERE id = ?", arguments: [id]) else {
            throw APIError(.notFound, "Нет партии \(id)")
        }
        return row
    }

    private static func info(_ row: Row, _ db: Database) throws -> BatchInfo {
        let id: Int64 = row["id"]
        var counts: [String: Int] = [:]
        for (section, table) in tables {
            let n = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE batch_id = ?", arguments: [id]) ?? 0
            if n > 0 { counts[section] = n }
        }
        let undoneAt: String? = row["undone_at"]
        return BatchInfo(
            id: id, kind: row["kind"], source: row["source_file"], sha256: row["sha256"], createdAt: row["created_at"],
            undone: undoneAt != nil, undoneAt: undoneAt, counts: counts)
    }
}
