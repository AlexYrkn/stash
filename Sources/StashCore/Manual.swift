import Foundation
import GRDB

/// Запись, введённая руками в ⌘K (Е6). Суммы — положительные десятичные строки, знак выводится из типа записи
/// (трата пишется отрицательной). Всё, что пишется, идёт без партии (`batch_id NULL`).
public enum ManualEntry: Codable, Sendable, Equatable {
    case expense(date: Day, account: String, amount: String, category: String, merchant: String?, note: String?, tag: String?)
    case income(date: Day, account: String, amount: String, category: String, merchant: String?, note: String?)
    /// Сверка: баланс счёта на дату (любой знак). Сверка на ту же дату и счёт заменяется.
    /// С `newAccount` счёт `account` создаётся этой же записью, сверка — его начальный баланс.
    case balance(date: Day, account: String, amount: String, newAccount: NewAccount? = nil)
    /// Е7: перевод между своим счётом `from` и счётом класса `receivable` с именем `person` (создаётся в валюте `from`).
    /// `returned` — вернули долг: направление обратное.
    case debt(date: Day, from: String, person: String, amount: String, returned: Bool, note: String?)
    /// Две операции с общим `link_id`. `amountTo` обязателен, если валюты счетов разные; в одной валюте — пусто или равно `amount`.
    case transfer(date: Day, from: String, to: String, amount: String, amountTo: String?, note: String?)
    case planned(
        name: String, kind: String, category: String?, amount: String, currency: String,
        schedule: String, date: Day?, dayOfMonth: Int?, tag: String?)
}

/// Класс и валюта счёта, который создаёт запись «Баланс».
public struct NewAccount: Codable, Sendable, Equatable {
    public let accountClass: String
    public let currency: String

    public init(accountClass: String, currency: String) {
        self.accountClass = accountClass
        self.currency = currency
    }
}

/// «Что изменится»: баланс затронутых счетов (в валюте счёта) и капитал в рублях, до и после.
public struct ManualPreview: Codable, Sendable, Equatable {
    public struct AccountChange: Codable, Sendable, Equatable {
        public let account: String
        public let currency: String
        public let before: String
        public let after: String
    }

    public let accounts: [AccountChange]
    public let capitalBefore: String
    public let capitalAfter: String
    public let notes: [String]
}

/// Что создала `Manual.add`: по этому чеку `Manual.undo` откатывает запись.
public struct ManualReceipt: Codable, Sendable, Equatable {
    public struct ReplacedSnapshot: Codable, Sendable, Equatable {
        public let accountId: Int64
        public let date: Day
        public let amountMinor: Int64
        public let batchId: Int64?
    }

    public var operations: [Int64] = []
    public var snapshots: [Int64] = []
    public var replacedSnapshot: ReplacedSnapshot?
    /// Созданные счета (долг новому человеку, баланс нового счёта).
    public var accounts: [Int64] = []
    public var planned: [Int64] = []
}

public enum Manual {
    /// Без записи в БД. Балансы «после» и капитал считаются на `max(дата записи, today)`: так видно и то, что
    /// запись изменит сегодня, и то, что получится после будущей даты. Правила сверок те же, что у `Ledger.balance`:
    /// операция не старше последней сверки на счёте баланс не меняет, сверка раньше более поздней — тоже.
    public static func preview(_ db: Database, _ entry: ManualEntry, today: Day) throws -> ManualPreview {
        let plan = try Plan.make(db, entry)
        let ledger = Ledger(db)
        let day = max(plan.date ?? today, today)

        // Балансы: счёт → (id, валюта, до, после). Новый счёт — id nil, до 0.
        var touched: [(name: String, id: Int64?, currency: String, before: Int64, after: Int64)] = []
        let names = plan.legs.map(\.account).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            + [plan.snapshot?.account].compactMap { $0 }
        for name in names {
            let currency = plan.newAccount?.name == name ? plan.newAccount!.currency : try Lookup(db).account(name, allowArchived: true).currency
            let id = try Lookup(db).find(name)?.id
            let before = try id.map { try ledger.balance(accountID: $0, on: day) } ?? 0
            let lastSnapshot = try id.flatMap {
                try String.fetchOne(db, sql: "SELECT MAX(date) FROM balance_snapshot WHERE account_id = ? AND date <= ?",
                                    arguments: [$0, day.text])
            }
            var after = before
            for leg in plan.legs where leg.account == name {
                if let lastSnapshot, leg.date.text <= lastSnapshot { continue }
                after += leg.minor
            }
            if let s = plan.snapshot, s.account == name, lastSnapshot == nil || s.date.text >= lastSnapshot! {
                let flow = try id.map {
                    try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(amount_minor), 0) FROM operation WHERE account_id = ? AND date > ? AND date <= ?",
                                       arguments: [$0, s.date.text, day.text])!
                } ?? 0
                after = s.minor + flow
            }
            touched.append((name, id, currency, before, after))
        }

        // Капитал в ₽ — как `Ledger.capital`: сумма точных значений, округление один раз.
        var capitalBefore = Decimal(0), capitalAfter = Decimal(0)
        for a in try Row.fetchAll(db, sql: "SELECT id, name, currency FROM account") {
            let id: Int64 = a["id"]
            let change = touched.first { $0.id == id }
            let before = try change?.before ?? ledger.balance(accountID: id, on: day)
            capitalBefore += try rubles(db, before, a["currency"], on: day)
            capitalAfter += try rubles(db, change?.after ?? before, a["currency"], on: day)
        }
        for t in touched where t.id == nil { capitalAfter += try rubles(db, t.after, t.currency, on: day) }

        var notes: [String] = []
        if let a = plan.newAccount {
            notes.append(a.accountClass == "receivable" ? "Новый счёт «\(a.name)» (мне должны)" : "Новый счёт «\(a.name)»")
        }
        if let s = plan.snapshot, let id = try Lookup(db).find(s.account)?.id,
           let old = try Int64.fetchOne(db, sql: "SELECT amount_minor FROM balance_snapshot WHERE account_id = ? AND date = ?",
                                        arguments: [id, s.date.text]) {
            let scale = try Currencies.scale(db, try Lookup(db).account(s.account, allowArchived: true).currency)
            notes.append("Заменит сверку на \(s.date) (было \(Money.format(old, scale: scale)))")
        }

        return ManualPreview(
            accounts: try touched.map {
                let scale = try Currencies.scale(db, $0.currency)
                return .init(account: $0.name, currency: $0.currency, before: Money.format($0.before, scale: scale),
                             after: Money.format($0.after, scale: scale))
            },
            capitalBefore: Money.format(roundMinor(capitalBefore), scale: 2),
            capitalAfter: Money.format(roundMinor(capitalAfter), scale: 2),
            notes: notes)
    }

    /// Вызывается внутри `vault.db.write`. Сначала все проверки, потом запись.
    public static func add(_ db: Database, _ entry: ManualEntry) throws -> ManualReceipt {
        let plan = try Plan.make(db, entry)
        var receipt = ManualReceipt()

        if let new = plan.newAccount {
            try Dictionaries.addAccount(db, name: new.name, class: new.accountClass, currency: new.currency)
            receipt.accounts.append(db.lastInsertedRowID)
        }
        let lookup = Lookup(db)

        for leg in plan.legs {
            let account = try lookup.account(leg.account, allowArchived: true)
            try db.execute(
                sql: """
                INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind, merchant, note)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [leg.date.text, leg.minor, account.currency, account.id, leg.categoryId, leg.kind, leg.merchant, leg.note])
            let id = db.lastInsertedRowID
            receipt.operations.append(id)
            if let tagId = leg.tagId {
                try db.execute(sql: "INSERT INTO operation_tag (operation_id, tag_id) VALUES (?, ?)", arguments: [id, tagId])
            }
        }
        if plan.legs.count == 2, plan.legs.allSatisfy({ $0.kind == "transfer" }) {
            try db.execute(sql: "UPDATE operation SET link_id = ? WHERE id IN (?, ?)",
                           arguments: [receipt.operations[0], receipt.operations[0], receipt.operations[1]])
        }

        if let s = plan.snapshot {
            let id = try lookup.account(s.account, allowArchived: true).id
            if let old = try Row.fetchOne(
                db, sql: "SELECT id, amount_minor, batch_id FROM balance_snapshot WHERE account_id = ? AND date = ?",
                arguments: [id, s.date.text]) {
                receipt.replacedSnapshot = .init(accountId: id, date: s.date, amountMinor: old["amount_minor"], batchId: old["batch_id"])
                try db.execute(sql: "DELETE FROM balance_snapshot WHERE id = ?", arguments: [old["id"] as Int64])
            }
            try db.execute(sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor) VALUES (?, ?, ?)",
                           arguments: [id, s.date.text, s.minor])
            receipt.snapshots.append(db.lastInsertedRowID)
        }

        if let p = plan.planned {
            try db.execute(
                sql: """
                INSERT INTO planned (name, kind, category_id, amount_minor, currency, schedule, date, day_of_month, tag_id, source)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'plan')
                """,
                arguments: [p.name, p.kind, p.categoryId, p.minor, p.currency, p.schedule, p.date?.text, p.dayOfMonth, p.tagId])
            receipt.planned.append(db.lastInsertedRowID)
        }
        return receipt
    }

    /// Удаляет созданное, возвращает заменённую сверку; созданный счёт удаляется, если на нём больше ничего нет.
    public static func undo(_ db: Database, _ receipt: ManualReceipt) throws {
        for id in receipt.operations { try db.execute(sql: "DELETE FROM operation WHERE id = ?", arguments: [id]) }
        for id in receipt.snapshots { try db.execute(sql: "DELETE FROM balance_snapshot WHERE id = ?", arguments: [id]) }
        if let r = receipt.replacedSnapshot {
            try db.execute(sql: "INSERT INTO balance_snapshot (account_id, date, amount_minor, batch_id) VALUES (?, ?, ?, ?)",
                           arguments: [r.accountId, r.date.text, r.amountMinor, r.batchId])
        }
        for id in receipt.planned { try db.execute(sql: "DELETE FROM planned WHERE id = ?", arguments: [id]) }
        for id in receipt.accounts {
            try db.execute(sql: """
                DELETE FROM account WHERE id = ?
                  AND NOT EXISTS (SELECT 1 FROM operation WHERE account_id = account.id)
                  AND NOT EXISTS (SELECT 1 FROM balance_snapshot WHERE account_id = account.id)
                """, arguments: [id])
        }
    }

    // MARK: - Внутреннее

    /// Точное значение суммы в минорных единицах ₽ по курсу на `day` (как `Ledger.value` для RUB).
    private static func rubles(_ db: Database, _ minor: Int64, _ currency: String, on day: Day) throws -> Decimal {
        guard minor != 0 else { return 0 }
        let rate = try Ledger(db).rate(currency, on: day)
        let shift = 2 - (try Currencies.scale(db, currency))
        return Decimal(minor) * Decimal(string: String(rate))! * pow(Decimal(10), shift)
    }

    private static func roundMinor(_ exact: Decimal) -> Int64 {
        var value = exact, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}

// MARK: - Проверки и план записи

private struct Leg {
    var account: String
    var date: Day
    var minor: Int64
    var kind: String
    var categoryId: Int64?
    var merchant: String?
    var note: String?
    var tagId: Int64?
}

private struct PlannedPlan {
    var name: String, kind: String, categoryId: Int64?, minor: Int64, currency: String
    var schedule: String, date: Day?, dayOfMonth: Int?, tagId: Int64?
}

/// Проверенная запись: что создать. Счета — по имени (новый счёт ещё без id).
private struct Plan {
    var date: Day?
    var newAccount: (name: String, accountClass: String, currency: String)?
    var legs: [Leg] = []
    var snapshot: (account: String, date: Day, minor: Int64)?
    var planned: PlannedPlan?

    static func make(_ db: Database, _ entry: ManualEntry) throws -> Plan {
        let l = Lookup(db)
        var plan = Plan()
        switch entry {
        case let .expense(date, account, amount, category, merchant, note, tag):
            let a = try l.account(account)
            let minor = try l.positive(amount, a.currency)
            plan.date = date
            plan.legs = [Leg(account: account, date: date, minor: -minor, kind: "expense",
                             categoryId: try l.category(category, kind: "expense"), merchant: merchant, note: note,
                             tagId: try l.tag(tag))]

        case let .income(date, account, amount, category, merchant, note):
            let a = try l.account(account)
            let minor = try l.positive(amount, a.currency)
            plan.date = date
            plan.legs = [Leg(account: account, date: date, minor: minor, kind: "income",
                             categoryId: try l.category(category, kind: "income"), merchant: merchant, note: note)]

        case let .balance(date, account, amount, newAccount):
            let currency: String
            if let newAccount {
                try Dictionaries.checkNewAccount(db, name: account, class: newAccount.accountClass, currency: newAccount.currency)
                plan.newAccount = (account, newAccount.accountClass, newAccount.currency)
                currency = newAccount.currency
            } else {
                currency = try l.account(account).currency
            }
            plan.date = date
            plan.snapshot = (account, date, try Money.parse(amount, scale: Currencies.scale(db, currency)))

        case let .debt(date, from, person, amount, returned, note):
            let own = try l.account(from)
            guard !person.trimmingCharacters(in: .whitespaces).isEmpty else { throw APIError(.badInput, "Пустое имя человека") }
            guard person != from else { throw APIError(.badInput, "Долг на тот же счёт «\(from)»") }
            let minor = try l.positive(amount, own.currency)
            if let debtor = try l.find(person) {
                guard debtor.accountClass == "receivable" else {
                    throw APIError(.badInput, "Счёт «\(person)» не «мне должны» (класс \(debtor.accountClass))")
                }
                _ = try l.account(person)
                guard debtor.currency == own.currency else {
                    throw APIError(.badInput, "Валюта долга \(own.currency) не совпадает с валютой счёта «\(person)» (\(debtor.currency))")
                }
            } else {
                plan.newAccount = (person, "receivable", own.currency)
            }
            let (out, into) = returned ? (person, from) : (from, person)
            plan.date = date
            plan.legs = [Leg(account: out, date: date, minor: -minor, kind: "transfer", note: note),
                         Leg(account: into, date: date, minor: minor, kind: "transfer", note: note)]

        case let .transfer(date, from, to, amount, amountTo, note):
            guard from != to else { throw APIError(.badInput, "Перевод на тот же счёт «\(from)»") }
            let (a, b) = (try l.account(from), try l.account(to))
            let out = try l.positive(amount, a.currency)
            let into: Int64
            if a.currency == b.currency {
                into = try amountTo.map { try l.positive($0, b.currency) } ?? out
                guard into == out else { throw APIError(.badInput, "Перевод в одной валюте: суммы списания и зачисления должны совпадать") }
            } else {
                guard let amountTo else {
                    throw APIError(.badInput, "Валюты счетов разные (\(a.currency) → \(b.currency)): нужна сумма зачисления")
                }
                into = try l.positive(amountTo, b.currency)
            }
            plan.date = date
            plan.legs = [Leg(account: from, date: date, minor: -out, kind: "transfer", note: note),
                         Leg(account: to, date: date, minor: into, kind: "transfer", note: note)]

        case let .planned(name, kind, category, amount, currency, schedule, date, dayOfMonth, tag):
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw APIError(.badInput, "Пустое имя плана") }
            guard kind == "income" || kind == "expense" else {
                throw APIError(.badInput, "kind плана: expense или income, получено «\(kind)»")
            }
            let minor = try l.positive(amount, currency)
            let categoryId = try category.map { try l.category($0, kind: kind) }
            switch schedule {
            case "once": guard date != nil else { throw APIError(.badInput, "Для schedule once нужна дата") }
            case "monthly":
                guard let dayOfMonth, (1...31).contains(dayOfMonth) else {
                    throw APIError(.badInput, "Для schedule monthly нужен день месяца 1…31")
                }
            default: throw APIError(.badInput, "schedule: once или monthly, получено «\(schedule)»")
            }
            plan.planned = PlannedPlan(
                name: name, kind: kind, categoryId: categoryId, minor: minor, currency: currency, schedule: schedule,
                date: schedule == "once" ? date : nil, dayOfMonth: schedule == "monthly" ? dayOfMonth : nil, tagId: try l.tag(tag))
        }
        return plan
    }
}

private struct Lookup {
    let db: Database

    init(_ db: Database) { self.db = db }

    struct AccountRow {
        let id: Int64, accountClass: String, currency: String, archived: Bool
    }

    func find(_ name: String) throws -> AccountRow? {
        try Row.fetchOne(db, sql: "SELECT id, class, currency, archived FROM account WHERE name = ?", arguments: [name]).map {
            AccountRow(id: $0["id"], accountClass: $0["class"], currency: $0["currency"], archived: $0["archived"])
        }
    }

    /// Счёт по имени; архивный запрещён, пока не сказано иное (чтение уже проверенного плана).
    func account(_ name: String, allowArchived: Bool = false) throws -> AccountRow {
        guard let a = try find(name) else { throw APIError(.notFound, "Нет счёта «\(name)»") }
        guard allowArchived || !a.archived else { throw APIError(.badInput, "Счёт «\(name)» в архиве") }
        return a
    }

    func category(_ name: String, kind: String) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM category WHERE kind = ? AND name = ?", arguments: [kind, name]) {
            return id
        }
        let other = kind == "expense" ? "income" : "expense"
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM category WHERE kind = ? AND name = ?)", arguments: [other, name]) == true {
            throw APIError(.badInput, "Категория «\(name)» не подходит: нужна \(kind == "expense" ? "расходная" : "доходная")")
        }
        throw APIError(.notFound, "Нет категории «\(name)» (\(kind))")
    }

    func tag(_ name: String?) throws -> Int64? {
        guard let name else { return nil }
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM tag WHERE name = ?", arguments: [name]) else {
            throw APIError(.notFound, "Нет тега «\(name)»")
        }
        return id
    }

    /// Положительная сумма в минорных единицах валюты; знак задаёт тип записи.
    func positive(_ text: String, _ currency: String) throws -> Int64 {
        let minor = try Money.parse(text, scale: Currencies.scale(db, currency))
        guard minor > 0 else { throw APIError(.badInput, "Сумма должна быть положительной (знак задаёт тип записи): \(text)") }
        return minor
    }
}
