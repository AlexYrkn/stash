import CryptoKit
import Foundation
import GRDB

public struct ImportConflict: Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case sameFile = "same_file"
        case notFound = "not_found"
        case badInput = "bad_input"
        case duplicate
        case badTransfer = "bad_transfer"
        case badRefund = "bad_refund"
    }

    /// Позиция записи в своём массиве файла.
    public let index: Int
    /// `operations`, `balances`, `periods`, `planned`, `fx` или `file` (конфликт целого файла).
    public let section: String
    public let code: Code
    public let message: String
}

public struct ImportResult: Codable, Equatable, Sendable {
    /// `nil` — dry-run или конфликты (ничего не записано).
    public let batchId: Int64?
    /// Сколько записей в каждом разделе файла.
    public let counts: [String: Int]
    public let conflicts: [ImportConflict]
}

/// Импорт файла одной партией. Формат файлов — в `ImportPayload.swift`.
public enum Importer {
    /// Вызывается внутри `vault.db.write`. Сначала все проверки; хоть один конфликт — в БД ничего.
    public static func run(
        _ db: Database, kind: ImportKind, file: Data, source: String, dryRun: Bool, now: Date = .now
    ) throws -> ImportResult {
        let payload = try ImportPayload.decode(file, kind: kind)
        let digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()

        var validator = try Validator(db)
        try validator.validate(payload)
        var conflicts = validator.conflicts
        let sameFile = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM batch WHERE sha256 = ? AND undone_at IS NULL)", arguments: [digest]) ?? false
        if sameFile {
            conflicts.insert(ImportConflict(
                index: 0, section: "file", code: .sameFile,
                message: "Этот файл уже импортирован и не откачен (sha256 \(digest.prefix(12))…)"), at: 0)
        }
        let counts = payload.counts
        guard conflicts.isEmpty else { return ImportResult(batchId: nil, counts: counts, conflicts: conflicts) }
        guard !dryRun else { return ImportResult(batchId: nil, counts: counts, conflicts: []) }

        try db.execute(
            sql: "INSERT INTO batch (kind, source_file, sha256, created_at) VALUES (?, ?, ?, ?)",
            arguments: [kind.rawValue, source, digest, timestamp(now)])
        let batchId = db.lastInsertedRowID
        try validator.plan.write(db, batchId: batchId)
        return ImportResult(batchId: batchId, counts: counts, conflicts: [])
    }

    static func timestamp(_ date: Date) -> String { date.formatted(.iso8601) }
}

// MARK: - Проверки

private struct Rejection: Error {
    let code: ImportConflict.Code
    let message: String
    init(_ code: ImportConflict.Code, _ message: String) { (self.code, self.message) = (code, message) }
}

private enum OpKind: String { case expense, income, transfer, refund }

private enum LinkTarget {
    case op(Int)          // позиция в `Plan.ops`
    case existing(Int64)  // id операции в БД
}

private struct OpPlan {
    var index: Int
    var date: String
    var minor: Int64
    var currency: String
    var accountId: Int64
    var categoryId: Int64?
    var kind: OpKind
    var merchant: String?
    var bankCategory: String?
    var note: String?
    var tagIds: [Int64]
    var localId: String?
    var link: String?
    var refundOf: String?
    var refundOfOp: Int64?
}

private struct Plan {
    var ops: [OpPlan] = []
    var linkTargets: [Int: LinkTarget] = [:]
    var balances: [(accountId: Int64, date: String, minor: Int64)] = []
    var periods: [(from: String, to: String, categoryId: Int64, minor: Int64, currency: String, note: String?, tagIds: [Int64])] = []
    var planned: [[(any DatabaseValueConvertible)?]] = []
    var fx: [(date: String, currency: String, rate: Double)] = []

    func write(_ db: Database, batchId: Int64) throws {
        var ids: [Int64] = []
        for o in ops {
            try db.execute(
                sql: """
                INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind, merchant, bank_category, note, batch_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [o.date, o.minor, o.currency, o.accountId, o.categoryId, o.kind.rawValue, o.merchant, o.bankCategory, o.note, batchId])
            let id = db.lastInsertedRowID
            ids.append(id)
            for tagId in o.tagIds {
                try db.execute(sql: "INSERT INTO operation_tag (operation_id, tag_id) VALUES (?, ?)", arguments: [id, tagId])
            }
        }
        for (position, target) in linkTargets {
            let linkId: Int64
            switch target {
            case .op(let p): linkId = ids[p]
            case .existing(let id): linkId = id
            }
            try db.execute(sql: "UPDATE operation SET link_id = ? WHERE id = ?", arguments: [linkId, ids[position]])
        }
        for b in balances {
            try db.execute(
                sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor, batch_id) VALUES (?, ?, ?, ?)",
                arguments: [b.accountId, b.date, b.minor, batchId])
        }
        for p in periods {
            try db.execute(
                sql: """
                INSERT INTO period_entry (from_date, to_date, category_id, amount_minor, currency, note, batch_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [p.from, p.to, p.categoryId, p.minor, p.currency, p.note, batchId])
            let id = db.lastInsertedRowID
            for tagId in p.tagIds {
                try db.execute(sql: "INSERT INTO period_entry_tag (period_entry_id, tag_id) VALUES (?, ?)", arguments: [id, tagId])
            }
        }
        for row in planned {
            try db.execute(
                sql: """
                INSERT INTO planned (name, kind, category_id, amount_minor, currency, schedule, date, day_of_month,
                                     from_month, to_month, security, tag_id, source, batch_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: StatementArguments(row + [batchId]))
        }
        for r in fx {
            try db.execute(
                sql: "INSERT INTO fx_rate (date, currency, rate, batch_id) VALUES (?, ?, ?, ?)",
                arguments: [r.date, r.currency, r.rate, batchId])
        }
    }
}

private struct CategoryKey: Hashable {
    var kind: String
    var name: String
}

private struct Validator {
    let db: Database
    let accounts: [String: (id: Int64, currency: String)]
    let categories: [CategoryKey: Int64]
    let tags: [String: Int64]
    let scales: [String: Int]
    var plan = Plan()
    var conflicts: [ImportConflict] = []

    private var seen = Set<String>()       // ключи дублей внутри файла
    private var localIds = Set<String>()

    init(_ db: Database) throws {
        self.db = db
        var accounts: [String: (id: Int64, currency: String)] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, name, currency FROM account") {
            accounts[row["name"]] = (row["id"], row["currency"])
        }
        var categories: [CategoryKey: Int64] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, kind, name FROM category") {
            categories[CategoryKey(kind: row["kind"], name: row["name"])] = row["id"]
        }
        var tags: [String: Int64] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, name FROM tag") { tags[row["name"]] = row["id"] }
        var scales: [String: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT code, scale FROM currency") { scales[row["code"]] = row["scale"] }
        (self.accounts, self.categories, self.tags, self.scales) = (accounts, categories, tags, scales)
    }

    mutating func validate(_ payload: ImportPayload) throws {
        if let fx = payload.fx { try each("fx", fx, fxRate) }
        if let balances = payload.balances { try each("balances", balances, balance) }
        if let periods = payload.periods { try each("periods", periods, period) }
        if let planned = payload.planned { try each("planned", planned, plannedItem) }
        if let operations = payload.operations {
            try each("operations", operations, operation)
            try checkTransfers()
            try checkRefunds()
        }
    }

    /// Одна запись — максимум один конфликт (первый найденный).
    private mutating func each<T>(_ section: String, _ items: [T], _ check: (inout Validator, T, Int) throws -> Void) throws {
        for (i, item) in items.enumerated() {
            do { try check(&self, item, i) } catch let r as Rejection { reject(section, i, r) }
        }
    }

    private mutating func reject(_ section: String, _ index: Int, _ r: Rejection) {
        conflicts.append(ImportConflict(index: index, section: section, code: r.code, message: r.message))
    }

    // MARK: Справочные проверки

    private func wrap<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as APIError {
            throw Rejection(e.code == .notFound ? .notFound : .badInput, e.message)
        }
    }

    private func day(_ text: String) throws -> String { try wrap { try Day(text).text } }

    private func money(_ text: String, _ currency: String) throws -> Int64 {
        guard let scale = scales[currency] else { throw Rejection(.notFound, "Неизвестная валюта: \(currency)") }
        return try wrap { try Money.parse(text, scale: scale) }
    }

    private func account(_ name: String) throws -> (id: Int64, currency: String) {
        guard let a = accounts[name] else { throw Rejection(.notFound, "Нет счёта «\(name)»") }
        return a
    }

    private func category(_ name: String, kind: String) throws -> Int64 {
        if let id = categories[CategoryKey(kind: kind, name: name)] { return id }
        let other = kind == "expense" ? "income" : "expense"
        if categories[CategoryKey(kind: other, name: name)] != nil {
            throw Rejection(.badInput, "Категория «\(name)» не подходит: нужна \(kind == "expense" ? "расходная" : "доходная")")
        }
        throw Rejection(.notFound, "Нет категории «\(name)» (\(kind))")
    }

    private func tagIds(_ names: [String]?) throws -> [Int64] {
        try Set(names ?? []).sorted().map { name in
            guard let id = tags[name] else { throw Rejection(.notFound, "Нет тега «\(name)»") }
            return id
        }
    }

    private func exists(_ sql: String, _ arguments: StatementArguments) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (\(sql))", arguments: arguments) ?? false
    }

    // MARK: Разделы

    private func operation(_ v: inout Validator, _ o: OperationInput, _ i: Int) throws {
        guard let kind = OpKind(rawValue: o.kind) else {
            throw Rejection(.badInput, "kind: expense, income, transfer или refund, получено «\(o.kind)»")
        }
        let date = try day(o.date)
        let acc = try account(o.account)
        guard scales[o.currency] != nil else { throw Rejection(.notFound, "Неизвестная валюта: \(o.currency)") }
        guard o.currency == acc.currency else {
            throw Rejection(.badInput, "Валюта \(o.currency) не совпадает с валютой счёта «\(o.account)» (\(acc.currency))")
        }
        let minor = try money(o.amount, o.currency)
        switch kind {
        case .expense: guard minor < 0 else { throw Rejection(.badInput, "Трата должна быть отрицательной: \(o.amount)") }
        case .income, .refund: guard minor > 0 else { throw Rejection(.badInput, "Доход и возврат должны быть положительными: \(o.amount)") }
        case .transfer: guard minor != 0 else { throw Rejection(.badInput, "Сумма перевода не может быть нулевой") }
        }
        var categoryId: Int64?
        if kind == .transfer {
            guard o.category == nil else { throw Rejection(.badInput, "У перевода не бывает категории") }
        } else {
            guard let name = o.category else { throw Rejection(.badInput, "Не указана категория") }
            categoryId = try category(name, kind: kind == .income ? "income" : "expense")
        }
        // И11: доход «Инвестиции» счёта с позициями считается сам — P&L из отчёта посчитался бы дважды
        if kind == .income, let since = try String.fetchOne(db, sql: """
            SELECT MIN(s.date) FROM holdings_snapshot s WHERE s.account_id = ?
              AND (SELECT group_name FROM category WHERE id = ?) = ?
            """, arguments: [acc.id, categoryId, Ledger.investmentGroup]), since <= date {
            throw Rejection(.badInput, "Счёт «\(o.account)» ведётся позициями с \(since): доход «\(Ledger.investmentGroup)» считается сам, P&L не импортируется")
        }
        let tagIds = try tagIds(o.tags)
        if kind == .transfer {
            guard o.link != nil else { throw Rejection(.badTransfer, "У перевода нет link (общий ключ пары)") }
        } else if o.link != nil {
            throw Rejection(.badTransfer, "link бывает только у переводов")
        }
        if kind == .refund {
            guard (o.refundOf != nil) != (o.refundOfOp != nil) else {
                throw Rejection(.badRefund, "У возврата нужно ровно одно из refund_of (id траты в файле) и refund_of_op (id траты в БД)")
            }
        } else if o.refundOf != nil || o.refundOfOp != nil {
            throw Rejection(.badRefund, "refund_of и refund_of_op бывают только у возвратов")
        }
        if let id = o.id {
            guard v.localIds.insert(id).inserted else { throw Rejection(.badInput, "Повтор id «\(id)» в файле") }
        }
        let key = "op|\(date)|\(acc.id)|\(minor)|\(o.merchant ?? "\u{0}")"
        let repeated = !v.seen.insert(key).inserted
        if !(o.allowDuplicate ?? false) {
            if repeated { throw Rejection(.duplicate, "Повтор внутри файла: \(o.date), \(o.account), \(o.amount), \(o.merchant ?? "без мерчанта")") }
            if try exists(
                "SELECT 1 FROM operation WHERE date = ? AND account_id = ? AND amount_minor = ? AND merchant IS ?",
                [date, acc.id, minor, o.merchant]) {
                throw Rejection(.duplicate, "Такая операция уже есть: \(o.date), \(o.account), \(o.amount), \(o.merchant ?? "без мерчанта") (allow_duplicate снимает проверку)")
            }
        }
        v.plan.ops.append(OpPlan(
            index: i, date: date, minor: minor, currency: o.currency, accountId: acc.id, categoryId: categoryId, kind: kind,
            merchant: o.merchant, bankCategory: o.bankCategory, note: o.note, tagIds: tagIds,
            localId: o.id, link: o.link, refundOf: o.refundOf, refundOfOp: o.refundOfOp))
    }

    private mutating func checkTransfers() throws {
        var groups: [String: [Int]] = [:]
        for (p, o) in plan.ops.enumerated() where o.kind == .transfer {
            if let link = o.link { groups[link, default: []].append(p) }
        }
        for (link, positions) in groups.sorted(by: { $0.value[0] < $1.value[0] }) {
            let legs = positions.map { plan.ops[$0] }
            do {
                guard legs.count == 2 else {
                    throw Rejection(.badTransfer, "Перевод «\(link)»: нужно ровно 2 операции, в файле \(legs.count)")
                }
                guard legs[0].accountId != legs[1].accountId else {
                    throw Rejection(.badTransfer, "Перевод «\(link)»: обе операции на одном счёте")
                }
                guard (legs[0].minor < 0) != (legs[1].minor < 0) else {
                    throw Rejection(.badTransfer, "Перевод «\(link)»: одна операция должна быть списанием, другая зачислением")
                }
                if legs[0].currency == legs[1].currency, legs[0].minor + legs[1].minor != 0 {
                    throw Rejection(.badTransfer, "Перевод «\(link)»: суммы в одной валюте должны гасить друг друга")
                }
                for p in positions { plan.linkTargets[p] = .op(positions[0]) }
            } catch let r as Rejection {
                reject("operations", legs[0].index, r)
            }
        }
    }

    private mutating func checkRefunds() throws {
        var refunded: [String: Int64] = [:]  // накопленная сумма возвратов по трате
        for (p, o) in plan.ops.enumerated() where o.kind == .refund {
            do {
                let key: String, target: LinkTarget, expenseMinor: Int64, expenseCurrency: String, already: Int64
                if let local = o.refundOf {
                    guard let t = plan.ops.firstIndex(where: { $0.localId == local }), plan.ops[t].kind == .expense else {
                        throw Rejection(.badRefund, "refund_of «\(local)»: в файле нет траты с таким id")
                    }
                    (key, target, expenseMinor, expenseCurrency, already) = ("L\(local)", .op(t), plan.ops[t].minor, plan.ops[t].currency, 0)
                } else if let dbId = o.refundOfOp {
                    guard let row = try Row.fetchOne(db, sql: "SELECT kind, amount_minor, currency FROM operation WHERE id = ?", arguments: [dbId]),
                          row["kind"] as String == "expense" else {
                        throw Rejection(.badRefund, "refund_of_op \(dbId): нет такой траты в БД")
                    }
                    let sum = try Int64.fetchOne(
                        db, sql: "SELECT COALESCE(SUM(amount_minor), 0) FROM operation WHERE kind = 'refund' AND link_id = ?",
                        arguments: [dbId]) ?? 0
                    (key, target, expenseMinor, expenseCurrency, already) = ("D\(dbId)", .existing(dbId), row["amount_minor"], row["currency"], sum)
                } else { continue }
                guard o.currency == expenseCurrency else {
                    throw Rejection(.badRefund, "Валюта возврата \(o.currency) не совпадает с валютой траты \(expenseCurrency)")
                }
                let total = refunded[key, default: already] + o.minor
                guard total <= -expenseMinor else {
                    throw Rejection(.badRefund, "Возвраты (\(total)) больше суммы траты (\(-expenseMinor)) в минорных единицах")
                }
                refunded[key] = total
                plan.linkTargets[p] = target
            } catch let r as Rejection {
                reject("operations", o.index, r)
            }
        }
    }

    private func balance(_ v: inout Validator, _ b: BalanceInput, _ i: Int) throws {
        let date = try day(b.date)
        let acc = try account(b.account)
        let minor = try money(b.amount, acc.currency)
        guard v.seen.insert("bal|\(acc.id)|\(date)").inserted else {
            throw Rejection(.duplicate, "Повтор внутри файла: сверка «\(b.account)» на \(b.date)")
        }
        if try exists("SELECT 1 FROM balance_snapshot WHERE account_id = ? AND date = ?", [acc.id, date]) {
            throw Rejection(.duplicate, "Сверка «\(b.account)» на \(b.date) уже есть")
        }
        v.plan.balances.append((acc.id, date, minor))
    }

    private func period(_ v: inout Validator, _ p: PeriodInput, _ i: Int) throws {
        guard p.kind == "expense" || p.kind == "income" else {
            throw Rejection(.badInput, "kind периода: expense или income, получено «\(p.kind)»")
        }
        let (from, to) = (try day(p.from), try day(p.to))
        guard from <= to else { throw Rejection(.badInput, "from \(p.from) позже to \(p.to)") }
        let categoryId = try category(p.category, kind: p.kind)
        let minor = try money(p.amount, p.currency)
        let tagIds = try tagIds(p.tags)
        // Дубль — та же категория, тот же `to` и тот же набор тегов: разовые строки одной категории различаются событием.
        let tagKey = Set(tagIds)
        guard v.seen.insert("per|\(categoryId)|\(to)|\(tagKey.sorted())").inserted else {
            throw Rejection(.duplicate, "Повтор внутри файла: «\(p.category)» с to \(p.to) и теми же тегами")
        }
        for existing in try Int64.fetchAll(db, sql: "SELECT id FROM period_entry WHERE category_id = ? AND to_date = ?",
                                            arguments: [categoryId, to]) {
            let tags = try Int64.fetchAll(db, sql: "SELECT tag_id FROM period_entry_tag WHERE period_entry_id = ?", arguments: [existing])
            if Set(tags) == tagKey {
                throw Rejection(.duplicate, "Запись периода «\(p.category)» с to \(p.to) и теми же тегами уже есть")
            }
        }
        v.plan.periods.append((from, to, categoryId, minor, p.currency, p.note, tagIds))
    }

    private func plannedItem(_ v: inout Validator, _ p: PlannedInput, _ i: Int) throws {
        guard p.kind == "expense" || p.kind == "income" else {
            throw Rejection(.badInput, "kind плана: expense или income, получено «\(p.kind)»")
        }
        guard ["schedule", "broker", "plan"].contains(p.source) else {
            throw Rejection(.badInput, "source: schedule, broker или plan, получено «\(p.source)»")
        }
        let categoryId = try p.category.map { try category($0, kind: p.kind) }
        let minor = try money(p.amount, p.currency)
        guard minor >= 0 else { throw Rejection(.badInput, "Сумма плана не может быть отрицательной: \(p.amount)") }
        var date: String?
        switch p.schedule {
        case "once":
            guard let d = p.date else { throw Rejection(.badInput, "Для schedule once нужна date") }
            date = try day(d)
        case "monthly":
            guard let d = p.dayOfMonth, (1...31).contains(d) else { throw Rejection(.badInput, "Для schedule monthly нужен day_of_month 1…31") }
        default:
            throw Rejection(.badInput, "schedule: once или monthly, получено «\(p.schedule)»")
        }
        for month in [p.fromMonth, p.toMonth].compactMap({ $0 }) {
            guard month.count == 7, (try? Day(month + "-01")) != nil else { throw Rejection(.badInput, "Месяц — YYYY-MM: \(month)") }
        }
        let tagId = try p.tag.map { name -> Int64 in
            guard let id = tags[name] else { throw Rejection(.notFound, "Нет тега «\(name)»") }
            return id
        }
        v.plan.planned.append([p.name, p.kind, categoryId, minor, p.currency, p.schedule, date, p.dayOfMonth,
                               p.fromMonth, p.toMonth, p.security, tagId, p.source])
    }

    private func fxRate(_ v: inout Validator, _ r: FXInput, _ i: Int) throws {
        let date = try day(r.date)
        guard scales[r.currency] != nil else { throw Rejection(.notFound, "Неизвестная валюта: \(r.currency)") }
        guard r.currency != "RUB" else { throw Rejection(.badInput, "Курс рубля — всегда 1, его не задают") }
        _ = try wrap { try Money.parse(r.rate, scale: 8) }  // формат и число знаков; значение — Double (это множитель, не деньги)
        guard let rate = Double(r.rate), rate > 0 else { throw Rejection(.badInput, "Курс должен быть положительным: \(r.rate)") }
        guard v.seen.insert("fx|\(date)|\(r.currency)").inserted else {
            throw Rejection(.duplicate, "Повтор внутри файла: курс \(r.currency) на \(r.date)")
        }
        if try exists("SELECT 1 FROM fx_rate WHERE date = ? AND currency = ?", [date, r.currency]) {
            throw Rejection(.duplicate, "Курс \(r.currency) на \(r.date) уже есть")
        }
        v.plan.fx.append((date, r.currency, rate))
    }
}
