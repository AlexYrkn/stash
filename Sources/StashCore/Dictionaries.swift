import Foundation
import GRDB

public struct AccountInfo: Codable, Equatable, Sendable {
    public let name: String
    public let accountClass: String
    public let currency: String
    public let archived: Bool

    enum CodingKeys: String, CodingKey { case name, accountClass = "class", currency, archived }
}

public struct CategoryInfo: Codable, Equatable, Sendable {
    public let name: String
    public let kind: String
    public let group: String
}

public struct TagInfo: Codable, Equatable, Sendable {
    public let name: String
    public let from: String?
    public let to: String?
    public let note: String?
}

public struct RuleInfo: Codable, Equatable, Sendable {
    public let id: Int64
    public let matchMerchant: String?
    public let matchBankCategory: String?
    public let matchText: String?
    public let matchAmountMin: String?
    public let matchAmountMax: String?
    public let category: String
    public let kind: String?
    public let tag: String?
    public let origin: String
    public let createdAt: String
}

/// Справочники сейфа (Д5): счета, категории, теги, правила. Импорт ссылается на них по имени.
public enum Dictionaries {
    // MARK: Чтение

    public static func accounts(_ db: Database) throws -> [AccountInfo] {
        try Row.fetchAll(db, sql: "SELECT name, class, currency, archived FROM account ORDER BY sort, id").map {
            AccountInfo(name: $0["name"], accountClass: $0["class"], currency: $0["currency"], archived: $0["archived"] as Int == 1)
        }
    }

    public static func categories(_ db: Database) throws -> [CategoryInfo] {
        try Row.fetchAll(db, sql: "SELECT name, kind, group_name FROM category ORDER BY kind, sort, id").map {
            CategoryInfo(name: $0["name"], kind: $0["kind"], group: $0["group_name"])
        }
    }

    public static func tags(_ db: Database) throws -> [TagInfo] {
        try Row.fetchAll(db, sql: "SELECT name, from_date, to_date, note FROM tag ORDER BY id").map {
            TagInfo(name: $0["name"], from: $0["from_date"], to: $0["to_date"], note: $0["note"])
        }
    }

    /// Пределы суммы в правилах — десятичные строки в масштабе 2 (RUB/USD).
    public static func rules(_ db: Database) throws -> [RuleInfo] {
        try Row.fetchAll(db, sql: """
            SELECT r.*, c.name AS category_name, t.name AS tag_name
            FROM rule r JOIN category c ON c.id = r.category_id LEFT JOIN tag t ON t.id = r.tag_id
            ORDER BY r.id
            """).map { r in
            RuleInfo(
                id: r["id"], matchMerchant: r["match_merchant"], matchBankCategory: r["match_bank_category"],
                matchText: r["match_text"],
                matchAmountMin: (r["match_amount_min"] as Int64?).map { Money.format($0, scale: ruleScale) },
                matchAmountMax: (r["match_amount_max"] as Int64?).map { Money.format($0, scale: ruleScale) },
                category: r["category_name"], kind: r["kind"], tag: r["tag_name"], origin: r["origin"], createdAt: r["created_at"])
        }
    }

    // MARK: Запись

    @discardableResult
    public static func addAccount(_ db: Database, name: String, class accountClass: String, currency: String) throws -> AccountInfo {
        try checkNewAccount(db, name: name, class: accountClass, currency: currency)
        let sort = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort), 0) + 1 FROM account") ?? 0
        try db.execute(
            sql: "INSERT INTO account (name, class, currency, sort) VALUES (?, ?, ?, ?)",
            arguments: [name, accountClass, currency, sort])
        return AccountInfo(name: name, accountClass: accountClass, currency: currency, archived: false)
    }

    /// Архив прячет счёт из списков, баланс и история остаются (Д4).
    public static func archiveAccount(_ db: Database, name: String) throws {
        try db.execute(sql: "UPDATE account SET archived = 1 WHERE name = ?", arguments: [name])
        guard db.changesCount == 1 else { throw APIError(.notFound, "Нет счёта «\(name)»") }
    }

    @discardableResult
    public static func addCategory(_ db: Database, name: String, kind: String, group: String) throws -> CategoryInfo {
        try requireName(name, "категории")
        try requireName(group, "группы")
        guard kind == "expense" || kind == "income" else {
            throw APIError(.badInput, "Вид категории: expense или income; получено «\(kind)»")
        }
        guard !(try exists(db, "SELECT 1 FROM category WHERE kind = ? AND name = ?", [kind, name])) else {
            throw APIError(.conflict, "Категория «\(name)» (\(kind)) уже есть")
        }
        let sort = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort), 0) + 1 FROM category") ?? 0
        try db.execute(
            sql: "INSERT INTO category (name, kind, group_name, sort) VALUES (?, ?, ?, ?)",
            arguments: [name, kind, group, sort])
        return CategoryInfo(name: name, kind: kind, group: group)
    }

    @discardableResult
    public static func addTag(_ db: Database, name: String, from: Day? = nil, to: Day? = nil, note: String? = nil) throws -> TagInfo {
        try requireName(name, "тега")
        if let from, let to, from > to { throw APIError(.badInput, "from \(from) позже to \(to)") }
        guard !(try exists(db, "SELECT 1 FROM tag WHERE name = ?", [name])) else {
            throw APIError(.conflict, "Тег «\(name)» уже есть")
        }
        try db.execute(
            sql: "INSERT INTO tag (name, from_date, to_date, note) VALUES (?, ?, ?, ?)",
            arguments: [name, from?.text, to?.text, note])
        return TagInfo(name: name, from: from?.text, to: to?.text, note: note)
    }

    /// Правило автокатегоризации; `origin` — кто создал: `user` (Настройки) или `agent` (API). Нужно хотя бы одно условие.
    /// Категория — по имени; вид берётся из `kind` правила (expense/refund → расходная, income → доходная),
    /// без `kind` имя должно быть однозначным. Пределы суммы — десятичные строки в масштабе 2 (RUB/USD).
    @discardableResult
    public static func addRule(
        _ db: Database, category: String, kind: String? = nil,
        matchMerchant: String? = nil, matchBankCategory: String? = nil, matchText: String? = nil,
        amountMin: String? = nil, amountMax: String? = nil, tag: String? = nil, origin: String, now: Date = .now
    ) throws -> RuleInfo {
        guard origin == "user" || origin == "agent" else { throw APIError(.badInput, "origin правила: user или agent; получено «\(origin)»") }
        guard [matchMerchant, matchBankCategory, matchText, amountMin, amountMax].contains(where: { $0 != nil }) else {
            throw APIError(.badInput, "Правилу нужно хотя бы одно условие: merchant, bank_category, text, amount_min или amount_max")
        }
        let categoryKinds: [String]
        switch kind {
        case nil: categoryKinds = ["expense", "income"]
        case "expense", "refund": categoryKinds = ["expense"]
        case "income": categoryKinds = ["income"]
        default: throw APIError(.badInput, "kind правила: expense, income или refund (у перевода нет категории); получено «\(kind ?? "")»")
        }
        let matches = try Row.fetchAll(
            db, sql: "SELECT id, kind FROM category WHERE name = ? AND kind IN (\(categoryKinds.map { "'\($0)'" }.joined(separator: ", ")))",
            arguments: [category])
        guard !matches.isEmpty else { throw APIError(.notFound, "Нет категории «\(category)»") }
        guard matches.count == 1 else {
            throw APIError(.badInput, "Категория «\(category)» есть и расходная, и доходная: укажи kind")
        }
        let categoryId: Int64 = matches[0]["id"]
        let tagId = try tag.map { name -> Int64 in
            guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM tag WHERE name = ?", arguments: [name]) else {
                throw APIError(.notFound, "Нет тега «\(name)»")
            }
            return id
        }
        let (min, max) = (try amountMin.map { try Money.parse($0, scale: ruleScale) }, try amountMax.map { try Money.parse($0, scale: ruleScale) })
        let identical = try exists(db, """
            SELECT 1 FROM rule WHERE match_merchant IS ? AND match_bank_category IS ? AND match_text IS ?
              AND match_amount_min IS ? AND match_amount_max IS ? AND category_id = ? AND kind IS ? AND tag_id IS ?
            """, [matchMerchant, matchBankCategory, matchText, min, max, categoryId, kind, tagId])
        guard !identical else { throw APIError(.conflict, "Такое правило уже есть") }
        try db.execute(
            sql: """
            INSERT INTO rule (match_merchant, match_bank_category, match_text, match_amount_min, match_amount_max,
                              category_id, kind, tag_id, origin, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            arguments: [matchMerchant, matchBankCategory, matchText, min, max, categoryId, kind, tagId, origin, Importer.timestamp(now)])
        let id = db.lastInsertedRowID
        return try rules(db).first { $0.id == id }!
    }

    public static func deleteRule(_ db: Database, id: Int64) throws {
        try db.execute(sql: "DELETE FROM rule WHERE id = ?", arguments: [id])
        guard db.changesCount == 1 else { throw APIError(.notFound, "Нет правила \(id)") }
    }

    // MARK: Общее

    private static let ruleScale = 2

    /// Проверки `addAccount` без записи: ими же превью ⌘K проверяет новый счёт.
    static func checkNewAccount(_ db: Database, name: String, class accountClass: String, currency: String) throws {
        try requireName(name, "счёта")
        guard Schema.accountClasses.contains(accountClass) else {
            throw APIError(.badInput, "Класс счёта: \(Schema.accountClasses.joined(separator: ", ")); получено «\(accountClass)»")
        }
        _ = try Currencies.scale(db, currency)
        guard !(try exists(db, "SELECT 1 FROM account WHERE name = ?", [name])) else {
            throw APIError(.conflict, "Счёт «\(name)» уже есть")
        }
    }

    private static func requireName(_ text: String, _ what: String) throws {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { throw APIError(.badInput, "Пустое имя \(what)") }
    }

    private static func exists(_ db: Database, _ sql: String, _ arguments: StatementArguments) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (\(sql))", arguments: arguments) ?? false
    }
}

/// JSON Schema (draft 2020-12) файлов импорта для `stash schema`. Написана вручную, держать в ногу с `ImportPayload.swift`.
public enum ImportSchema {
    private static let date = #"{"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$", "description": "YYYY-MM-DD"}"#
    private static let month = #"{"type": "string", "pattern": "^\\d{4}-\\d{2}$", "description": "YYYY-MM"}"#
    private static let money = #"{"type": "string", "pattern": "^[+-]?\\d+(\\.\\d+)?$", "description": "десятичная строка, знаков после точки не больше, чем у валюты"}"#
    private static let name = #"{"type": "string", "minLength": 1}"#
    private static let names = #"{"type": "array", "items": {"type": "string", "minLength": 1}}"#

    private static var operation: String {
        """
        {"type": "object",
         "required": ["date", "amount", "currency", "account", "kind"],
         "properties": {
           "date": \(date), "amount": \(money), "currency": \(name), "account": \(name),
           "kind": {"enum": ["expense", "income", "transfer", "refund"],
                    "description": "expense: сумма < 0; income, refund: > 0; transfer: ≠ 0"},
           "category": {"type": "string", "description": "обязательна для expense/income/refund (расходная для expense/refund, доходная для income), запрещена для transfer"},
           "merchant": {"type": "string"}, "bank_category": {"type": "string"}, "note": {"type": "string"},
           "tags": \(names),
           "id": {"type": "string", "description": "локальный ключ операции в файле; нужен, если на неё ссылается refund_of"},
           "link": {"type": "string", "description": "только transfer: одинаковый у двух операций пары (разные счета, суммы гасят друг друга)"},
           "refund_of": {"type": "string", "description": "только refund: id траты в этом же файле"},
           "refund_of_op": {"type": "integer", "description": "только refund: id существующей траты в БД; ровно одно из refund_of / refund_of_op"},
           "allow_duplicate": {"type": "boolean", "description": "снимает проверку дубля (дата, счёт, сумма, мерчант)"}}}
        """
    }

    private static var balance: String {
        """
        {"type": "object", "required": ["date", "account", "amount"],
         "properties": {"date": \(date), "account": \(name), "amount": \(money)}}
        """
    }

    private static var period: String {
        """
        {"type": "object", "required": ["from", "to", "kind", "category", "amount", "currency"],
         "properties": {
           "from": \(date), "to": \(date), "kind": {"enum": ["expense", "income"]}, "category": \(name),
           "amount": \(money), "currency": \(name), "note": {"type": "string"}, "tags": \(names)}}
        """
    }

    private static var planned: String {
        """
        {"type": "object", "required": ["name", "kind", "amount", "currency", "schedule", "source"],
         "properties": {
           "name": \(name), "kind": {"enum": ["expense", "income"]}, "category": {"type": "string"},
           "amount": \(money), "currency": \(name), "schedule": {"enum": ["once", "monthly"]},
           "date": \(date), "day_of_month": {"type": "integer", "minimum": 1, "maximum": 31},
           "from_month": \(month), "to_month": \(month), "security": {"type": "string"}, "tag": {"type": "string"},
           "source": {"enum": ["schedule", "broker", "plan"]}},
         "allOf": [{"if": {"properties": {"schedule": {"const": "once"}}}, "then": {"required": ["date"]}},
                   {"if": {"properties": {"schedule": {"const": "monthly"}}}, "then": {"required": ["day_of_month"]}}]}
        """
    }

    private static var fx: String {
        """
        {"type": "object", "required": ["date", "currency", "rate"],
         "properties": {"date": \(date), "currency": \(name), "rate": \(money)}}
        """
    }

    private static func file(_ title: String, _ sections: [(String, String)], required: [String]) -> String {
        let properties = sections.map { "\"\($0.0)\": {\"type\": \"array\", \"items\": \($0.1)}" }.joined(separator: ", ")
        return """
        {"$schema": "https://json-schema.org/draft/2020-12/schema", "title": "\(title)", "type": "object",
         "required": [\(required.map { "\"\($0)\"" }.joined(separator: ", "))],
         "properties": {\(properties)}}
        """
    }

    /// Объект `{ "ops": …, "balances": …, "periods": …, "planned": …, "migration": … }`, по схеме на вид файла.
    public static let json: String = {
        """
        {"ops": \(file("ops", [("operations", operation)], required: ["operations"])),
         "balances": \(file("balances", [("balances", balance)], required: ["balances"])),
         "periods": \(file("periods", [("periods", period)], required: ["periods"])),
         "planned": \(file("planned", [("planned", planned)], required: ["planned"])),
         "migration": \(file("migration", [("fx", fx), ("balances", balance), ("periods", period)], required: []))}
        """
    }()
}
