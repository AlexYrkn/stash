import Foundation
import GRDB

public struct EventSummary: Codable, Equatable, Sendable {
    public let name: String
    public let note: String?
    /// Даты тега.
    public let from: String?
    public let to: String?
    public let currency: String
    /// Итог за всё время в `currency`: траты и расходные записи периода плюс, возвраты минус.
    public let total: String
    /// Первая и последняя активность: операции и месяцы записей периода, без них — даты тега.
    public let firstDate: String?
    public let lastDate: String?
    public let opCount: Int
    /// Есть записи периода и нет операций: суммы известны только по месяцам.
    public let monthOnly: Bool
}

public struct EventOp: Codable, Equatable, Sendable {
    public let id: Int64
    public let date: String
    public let kind: String
    public let merchant: String?
    public let note: String?
    public let account: String
    public let category: String?
    /// В валюте события: трата положительная, возврат отрицательный.
    public let amount: String
    public let originalAmount: String
    public let originalCurrency: String
}

public struct EventDetail: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        public let name: String
        public let total: String
    }

    public let summary: EventSummary
    public let byCategory: [Line]
    /// `name` — `YYYY-MM`.
    public let byMonth: [Line]
    public let ops: [EventOp]
}

public struct EventCandidate: Codable, Equatable, Sendable {
    public let id: Int64
    public let date: String
    public let merchant: String?
    public let note: String?
    public let account: String
    public let category: String?
    public let amount: String
    public let currency: String
    public let originalAmount: String
    public let originalCurrency: String
    /// Имя события, в котором трата уже есть.
    public let event: String?
}

/// Что изменила отметка: по этому чеку `Events.undo` возвращает как было.
public struct MarkReceipt: Codable, Equatable, Sendable {
    public let tag: String
    public let added: [Int64]
    public let removed: [Int64]
}

/// События (Ж1–Ж4): событие — тег. Итог не зависит от периода и считается по курсу на дату каждой записи.
public enum Events {
    // MARK: Чтение

    /// Все теги, по последней активности (новые сверху).
    public static func list(_ db: Database, in currency: String) throws -> [EventSummary] {
        let ledger = Ledger(db), r = try Ledger.Reporting(db, currency)
        return try Row.fetchAll(db, sql: "SELECT id, name, from_date, to_date, note FROM tag").map {
            try gather(ledger, r, tagID: $0["id"]).summary(tag: $0)
        }.sorted { ($0.lastDate ?? "", $1.name) > ($1.lastDate ?? "", $0.name) }
    }

    public static func detail(_ db: Database, tag: String, in currency: String) throws -> EventDetail {
        let ledger = Ledger(db), r = try Ledger.Reporting(db, currency)
        guard let row = try Row.fetchOne(db, sql: "SELECT id, name, from_date, to_date, note FROM tag WHERE name = ?", arguments: [tag]) else {
            throw APIError(.notFound, "Нет события «\(tag)»")
        }
        let g = try gather(ledger, r, tagID: row["id"])
        var categories: [String: Decimal] = [:], months: [String: Decimal] = [:]
        for (op, exact) in g.ops {
            categories[op.category ?? Ledger.uncategorized.name, default: 0] += exact
            months[String(op.date.prefix(7)), default: 0] += exact
        }
        for p in g.periods {
            categories[p.category, default: 0] += p.exact
            months[String(p.to.prefix(7)), default: 0] += p.exact
        }
        let line = { (e: (key: String, value: Decimal)) in EventDetail.Line(name: e.key, total: Money.format(Ledger.round(e.value), scale: r.scale)) }
        return EventDetail(
            summary: g.summary(tag: row),
            byCategory: categories.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(line),
            byMonth: months.sorted { $0.key < $1.key }.map(line),
            ops: g.ops.map(\.op))
    }

    /// Траты за [from, to] с пометкой события. Если у траты несколько тегов, берётся `tag`, иначе первый по id.
    public static func candidates(_ db: Database, from: Day, to: Day, tag: String? = nil, in currency: String = "RUB") throws -> [EventCandidate] {
        guard from <= to else { throw APIError(.badInput, "Начало периода позже конца: \(from) > \(to)") }
        let ledger = Ledger(db), r = try Ledger.Reporting(db, currency)
        return try Row.fetchAll(db, sql: """
            SELECT o.id, o.date, o.amount_minor, o.currency, cur.scale, o.merchant, o.note, a.name AS account, c.name AS category,
                   (SELECT t.name FROM operation_tag x JOIN tag t ON t.id = x.tag_id WHERE x.operation_id = o.id
                     ORDER BY t.name IS ? DESC, t.id LIMIT 1) AS event
            FROM operation o
            JOIN account a ON a.id = o.account_id JOIN currency cur ON cur.code = o.currency
            LEFT JOIN category c ON c.id = o.category_id
            WHERE o.kind = 'expense' AND o.date BETWEEN ? AND ? ORDER BY o.date, o.id
            """, arguments: [tag, from.text, to.text]).map { row in
            let minor: Int64 = row["amount_minor"]
            let exact = try ledger.value(-minor, row["currency"], on: Day(row["date"]), r)
            return EventCandidate(
                id: row["id"], date: row["date"], merchant: row["merchant"], note: row["note"], account: row["account"],
                category: row["category"], amount: Money.format(Ledger.round(exact), scale: r.scale), currency: currency,
                originalAmount: Money.format(-minor, scale: row["scale"]), originalCurrency: row["currency"], event: row["event"])
        }
    }

    // MARK: Запись

    @discardableResult
    public static func create(_ db: Database, name: String, from: Day? = nil, to: Day? = nil, note: String? = nil) throws -> TagInfo {
        try Dictionaries.addTag(db, name: name, from: from, to: to, note: note)
    }

    /// Удалить событие целиком (связи с операциями и записями периода уходят каскадом): для отмены создания.
    public static func delete(_ db: Database, name: String) throws {
        try db.execute(sql: "DELETE FROM tag WHERE id = ?", arguments: [try tagID(db, name)])
    }

    /// Ж4: у события `tag` траты в [from, to] становятся ровно `selected`. Вне диапазона ничего не меняется.
    public static func mark(_ db: Database, tag: String, from: Day, to: Day, selected: Set<Int64>) throws -> MarkReceipt {
        guard from <= to else { throw APIError(.badInput, "Начало периода позже конца: \(from) > \(to)") }
        let tagID = try tagID(db, tag)
        let inRange = try Set(Int64.fetchAll(db, sql: "SELECT id FROM operation WHERE kind = 'expense' AND date BETWEEN ? AND ?",
                                             arguments: [from.text, to.text]))
        for id in selected.sorted() {
            guard inRange.contains(id) else { throw APIError(.badInput, "Операция \(id) — не трата в диапазоне \(from)…\(to)") }
            try requireFree(db, id, tag, tagID)
        }
        let current = try Set(Int64.fetchAll(db, sql: """
            SELECT o.id FROM operation o JOIN operation_tag x ON x.operation_id = o.id AND x.tag_id = ?
            WHERE o.kind = 'expense' AND o.date BETWEEN ? AND ?
            """, arguments: [tagID, from.text, to.text]))
        return try apply(db, tag, tagID, add: selected.subtracting(current), remove: current.subtracting(selected))
    }

    /// Для агента: добавить и снять тег у отдельных операций. Добавлять можно только траты, свободные от другого события.
    public static func tagOps(_ db: Database, tag: String, add: [Int64], remove: [Int64]) throws -> MarkReceipt {
        let tagID = try tagID(db, tag)
        guard Set(add).isDisjoint(with: remove) else { throw APIError(.badInput, "Операция и в --add, и в --remove") }
        for id in add + remove {
            guard let kind = try String.fetchOne(db, sql: "SELECT kind FROM operation WHERE id = ?", arguments: [id]) else {
                throw APIError(.notFound, "Нет операции \(id)")
            }
            if add.contains(id) {
                guard kind == "expense" else { throw APIError(.badInput, "Операция \(id) — не трата") }
                try requireFree(db, id, tag, tagID)
            }
        }
        let tagged = { (id: Int64) in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM operation_tag WHERE operation_id = ? AND tag_id = ?)",
                                                          arguments: [id, tagID]) ?? false }
        return try apply(db, tag, tagID, add: Set(add.filter { try !tagged($0) }), remove: Set(remove.filter { try tagged($0) }))
    }

    /// Вызывается внутри `vault.db.write`.
    public static func undo(_ db: Database, _ receipt: MarkReceipt) throws {
        let tagID = try tagID(db, receipt.tag)
        for id in receipt.added {
            try db.execute(sql: "DELETE FROM operation_tag WHERE operation_id = ? AND tag_id = ?", arguments: [id, tagID])
        }
        for id in receipt.removed {
            try db.execute(sql: "INSERT OR IGNORE INTO operation_tag (operation_id, tag_id) VALUES (?, ?)", arguments: [id, tagID])
        }
    }

    // MARK: Внутреннее

    private static func tagID(_ db: Database, _ name: String) throws -> Int64 {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM tag WHERE name = ?", arguments: [name]) else {
            throw APIError(.notFound, "Нет события «\(name)»")
        }
        return id
    }

    /// Ж3: у траты не должно быть другого события.
    private static func requireFree(_ db: Database, _ id: Int64, _ tag: String, _ tagID: Int64) throws {
        if let other = try String.fetchOne(db, sql: """
            SELECT t.name FROM operation_tag x JOIN tag t ON t.id = x.tag_id WHERE x.operation_id = ? AND t.id <> ? ORDER BY t.id LIMIT 1
            """, arguments: [id, tagID]) {
            throw APIError(.conflict, "Операция \(id) уже в событии «\(other)»")
        }
    }

    private static func apply(_ db: Database, _ tag: String, _ tagID: Int64, add: Set<Int64>, remove: Set<Int64>) throws -> MarkReceipt {
        for id in add.sorted() {
            try db.execute(sql: "INSERT INTO operation_tag (operation_id, tag_id) VALUES (?, ?)", arguments: [id, tagID])
        }
        for id in remove.sorted() {
            try db.execute(sql: "DELETE FROM operation_tag WHERE operation_id = ? AND tag_id = ?", arguments: [id, tagID])
        }
        return MarkReceipt(tag: tag, added: add.sorted(), removed: remove.sorted())
    }

    /// Записи события: траты и возвраты с тегом (возврат — ещё и если тег у исходной траты) и расходные записи периода.
    /// `exact` — в минорных единицах валюты отчёта, без округления; трата +, возврат −.
    private struct Gathered {
        var ops: [(op: EventOp, exact: Decimal)] = []
        var periods: [(from: String, to: String, category: String, exact: Decimal)] = []
        let r: Ledger.Reporting

        func summary(tag: Row) -> EventSummary {
            let total = ops.reduce(Decimal(0)) { $0 + $1.exact } + periods.reduce(Decimal(0)) { $0 + $1.exact }
            let starts = ops.map(\.op.date) + periods.map(\.from), ends = ops.map(\.op.date) + periods.map(\.to)
            return EventSummary(
                name: tag["name"], note: tag["note"], from: tag["from_date"], to: tag["to_date"], currency: r.code,
                total: Money.format(Ledger.round(total), scale: r.scale),
                firstDate: starts.min() ?? tag["from_date"] ?? tag["to_date"], lastDate: ends.max() ?? tag["to_date"] ?? tag["from_date"],
                opCount: ops.count, monthOnly: ops.isEmpty && !periods.isEmpty)
        }
    }

    private static func gather(_ ledger: Ledger, _ r: Ledger.Reporting, tagID: Int64) throws -> Gathered {
        let db = ledger.db
        var g = Gathered(r: r)
        for row in try Row.fetchAll(db, sql: """
            SELECT o.id, o.date, o.amount_minor, o.currency, cur.scale, o.kind, o.merchant, o.note, a.name AS account, c.name AS category
            FROM operation o
            JOIN account a ON a.id = o.account_id JOIN currency cur ON cur.code = o.currency
            LEFT JOIN category c ON c.id = o.category_id
            WHERE o.kind IN ('expense', 'refund')
              AND (EXISTS (SELECT 1 FROM operation_tag x WHERE x.operation_id = o.id AND x.tag_id = ?1)
                   OR (o.kind = 'refund' AND EXISTS (SELECT 1 FROM operation_tag x WHERE x.operation_id = o.link_id AND x.tag_id = ?1)))
            ORDER BY o.date, o.id
            """, arguments: [tagID]) {
            let minor: Int64 = row["amount_minor"]
            let exact = try ledger.value(-minor, row["currency"], on: Day(row["date"]), r)
            g.ops.append((EventOp(
                id: row["id"], date: row["date"], kind: row["kind"], merchant: row["merchant"], note: row["note"],
                account: row["account"], category: row["category"], amount: Money.format(Ledger.round(exact), scale: r.scale),
                originalAmount: Money.format(-minor, scale: row["scale"]), originalCurrency: row["currency"]), exact))
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT p.from_date, p.to_date, p.amount_minor, p.currency, c.name AS category
            FROM period_entry p JOIN category c ON c.id = p.category_id
            JOIN period_entry_tag x ON x.period_entry_id = p.id AND x.tag_id = ?
            WHERE c.kind = 'expense'
            """, arguments: [tagID]) {
            g.periods.append((row["from_date"], row["to_date"], row["category"],
                              try ledger.value(row["amount_minor"], row["currency"], on: Day(row["to_date"]), r)))
        }
        return g
    }
}
