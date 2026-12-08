import Foundation
import GRDB

/// Расчёты по сейфу: курс, баланс, капитал, отчёт, разбор капитала. Только читает.
///
/// Оценка в валюте отчёта R: `v(cur, d) = rate(cur, d) / rate(R, d)` (Д2). Каждая запись пересчитывается по курсу
/// на свою дату точно (`Decimal`), суммы копятся без округления, до минорной единицы R округляется только то,
/// что уходит в ответ (`.plain`, половина — от нуля). Так итоги совпадают с таблицей, которая тоже округляет
/// только при показе. Суммы в валюте записи — всегда `Int64`.
public struct Ledger {
    let db: Database

    public init(_ db: Database) { self.db = db }

    static let reportingCurrencies = ["RUB", "USD"]

    // MARK: курс, баланс, капитал

    /// Рублей за единицу валюты: последний известный курс на дату или раньше; `RUB` = 1; нет курса — `no_fx`.
    public func rate(_ currency: String, on day: Day) throws -> Double {
        if currency == "RUB" { return 1 }
        let rate = try Double.fetchOne(db, sql: "SELECT rate FROM fx_rate WHERE currency = ? AND date <= ? ORDER BY date DESC LIMIT 1",
                                       arguments: [currency, day.text])
        guard let rate else { throw APIError(.noFX, "Нет курса \(currency) на \(day) или раньше") }
        return rate
    }

    /// Деньги счёта: последняя сверка на дату или раньше + операции и зачисленные выплаты по позициям после неё (≤ даты).
    /// Сверки нет — все операции и выплаты ≤ даты. Позиции сюда не входят — см. `holdingsValue`.
    public func balance(accountID: Int64, on day: Day) throws -> Int64 {
        let snapshot = try Row.fetchOne(db, sql: """
            SELECT date, amount_minor FROM balance_snapshot WHERE account_id = ? AND date <= ? ORDER BY date DESC LIMIT 1
            """, arguments: [accountID, day.text])
        let after: String = snapshot?["date"] ?? ""
        let base: Int64 = snapshot?["amount_minor"] ?? 0
        let flow = try Int64.fetchOne(db, sql: """
            SELECT COALESCE(SUM(amount_minor), 0) FROM operation WHERE account_id = ? AND date > ? AND date <= ?
            """, arguments: [accountID, after, day.text])!
        return base + flow + (try credits(accountID: accountID, after: after, through: day))
    }

    /// Σ стоимости всех счетов (включая архивные, Д4): деньги и позиции, каждое по курсу на `on`.
    public func capital(on day: Day, in reporting: String) throws -> Int64 {
        let r = try Reporting(db, reporting)
        let exact = try accounts().reduce(Decimal(0)) { sum, a in
            try sum + value(balance(accountID: a.id, on: day), a.currency, on: day, r) + holdingsValue(accountID: a.id, on: day, r)
        }
        return Self.round(exact)
    }

    // MARK: отчёт

    /// `eventsSeparate`: расходы с тегом уходят из категорий в `events` (у позиции с несколькими тегами — первый по id тега).
    /// Итоги те же. Доходы с тегом остаются в категориях.
    public func report(from: Day, to: Day, in reporting: String, eventsSeparate: Bool = false) throws -> Report {
        try checkRange(from, to)
        let r = try Reporting(db, reporting)
        let format = { (exact: Decimal) in Money.format(Self.round(exact), scale: r.scale) }

        var assets: [Report.Asset] = []
        var total = Decimal(0), usd = Decimal(0)
        for a in try accounts() {
            let balance = try balance(accountID: a.id, on: to)
            let held = try holdings(accountID: a.id, on: to)
            if a.archived && balance == 0 && held.isEmpty { continue }
            let cash = try value(balance, a.currency, on: to, r)
            var positions = Decimal(0)
            for h in held {
                let v = try exactValue(h.value, h.currency, on: to, r)
                positions += v
                if h.currency == "USD" { usd += v }
            }
            total += cash + positions
            if a.currency == "USD" { usd += cash }
            assets.append(.init(account: a.name, accountClass: a.accountClass, currency: a.currency,
                                balance: Money.format(balance, scale: try Currencies.scale(db, a.currency)), value: format(cash + positions),
                                holdings: held.isEmpty ? nil : format(positions)))
        }

        let flows = try flows(from: from, to: to, r, eventsSeparate: eventsSeparate)
        let net = flows.incomeTotal - flows.expensesTotal
        return Report(
            from: from, to: to, currency: reporting,
            assets: assets, assetsTotal: format(total), usdShare: total == 0 ? nil : percent(usd, of: total),
            income: flows.income.map { .init(category: $0.0.name, group: $0.0.group, amount: format($0.1)) },
            incomeTotal: format(flows.incomeTotal),
            expenses: flows.expenses.map { .init(category: $0.0.name, group: $0.0.group, amount: format($0.1)) },
            expensesTotal: format(flows.expensesTotal),
            events: flows.events.map { event in
                .init(tag: event.tag, amount: format(event.total),
                      categories: event.categories.map { .init(category: $0.0.name, amount: format($0.1)) })
            },
            net: format(net), savingsRate: flows.incomeTotal == 0 ? nil : percent(net, of: flows.incomeTotal),
            monthPrecision: flows.hasPeriodEntries)
    }

    // MARK: разбор капитала

    /// Период расширяется до целых месяцев: начало — конец месяца перед первым, конец каждого месяца — его последний день,
    /// кроме месяца с `to` — он кончается на `to`. Эффект курса — по Д3.
    public func decomposition(from: Day, to: Day, in reporting: String) throws -> Decomposition {
        try checkRange(from, to)
        let r = try Reporting(db, reporting)
        let format = { (exact: Decimal) in Money.format(Self.round(exact), scale: r.scale) }
        let accounts = try accounts()

        var months: [Decomposition.Month] = []
        var sum = (savings: Decimal(0), fx: Decimal(0), unexplained: Decimal(0))
        var first: Decimal?, last = Decimal(0)
        var month = from.monthStart()
        while month <= to {
            let start = month.previous
            let end = min(month.monthEnd, to)

            var capitalStart = Decimal(0), capitalEnd = Decimal(0), fx = Decimal(0)
            for a in accounts {
                let (opening, closing) = (try balance(accountID: a.id, on: start), try balance(accountID: a.id, on: end))
                capitalStart += try value(opening, a.currency, on: start, r) + holdingsValue(accountID: a.id, on: start, r)
                capitalEnd += try value(closing, a.currency, on: end, r) + holdingsValue(accountID: a.id, on: end, r)
                fx += try shift(opening, a.currency, from: start, to: end, r)
                for h in try holdings(accountID: a.id, on: start) {
                    fx += try exactShift(h.value, h.currency, from: start, to: end, r)
                }
                for c in try creditList(accountID: a.id, after: start.text, through: end) {
                    fx += try shift(c.minor, a.currency, from: c.day, to: end, r)
                }
            }
            for op in try Row.fetchAll(db, sql: "SELECT date, amount_minor, currency FROM operation WHERE date > ? AND date <= ?",
                                       arguments: [start.text, end.text]) {
                fx += try shift(op["amount_minor"], op["currency"], from: Day(op["date"]), to: end, r)
            }
            let flows = try flows(from: start.next, to: end, r)
            let savings = flows.incomeTotal - flows.expensesTotal
            let unexplained = capitalEnd - capitalStart - savings - fx

            months.append(.init(month: month.month, capitalStart: format(capitalStart), capitalEnd: format(capitalEnd),
                                savings: format(savings), fxEffect: format(fx), unexplained: format(unexplained)))
            sum.savings += savings; sum.fx += fx; sum.unexplained += unexplained
            first = first ?? capitalStart
            last = capitalEnd
            month = month.monthStart(1)
        }
        return Decomposition(
            from: from, to: to, currency: reporting, months: months,
            total: .init(capitalStart: format(first ?? 0), capitalEnd: format(last), savings: format(sum.savings),
                         fxEffect: format(sum.fx), unexplained: format(sum.unexplained)))
    }

    // MARK: внутреннее

    /// Валюта отчёта: код и масштаб.
    struct Reporting {
        let code: String
        let scale: Int

        init(_ db: Database, _ code: String) throws {
            guard Ledger.reportingCurrencies.contains(code) else {
                throw APIError(.badInput, "Валюта отчёта — RUB или USD: \(code)")
            }
            (self.code, scale) = (code, try Currencies.scale(db, code))
        }
    }

    struct AccountRow {
        let id: Int64, name: String, accountClass: String, currency: String, archived: Bool
    }

    func accounts() throws -> [AccountRow] {
        try Row.fetchAll(db, sql: "SELECT id, name, class, currency, archived FROM account ORDER BY sort, id").map {
            AccountRow(id: $0["id"], name: $0["name"], accountClass: $0["class"], currency: $0["currency"], archived: $0["archived"])
        }
    }

    func checkRange(_ from: Day, _ to: Day) throws {
        guard from <= to else { throw APIError(.badInput, "Начало периода позже конца: \(from) > \(to)") }
    }

    /// `v(cur, d)`, точно.
    func v(_ currency: String, on day: Day, _ r: Reporting) throws -> Decimal {
        try Self.exact(rate(currency, on: day)) / Self.exact(rate(r.code, on: day))
    }

    /// Сумма в минорных единицах валюты записи → минорные единицы R по курсу на `day`, без округления.
    /// Нулевая сумма курса не требует.
    func value(_ minor: Int64, _ currency: String, on day: Day, _ r: Reporting) throws -> Decimal {
        try exactValue(Decimal(minor), currency, on: day, r)
    }

    /// То же для точной суммы (стоимость позиции).
    func exactValue(_ minor: Decimal, _ currency: String, on day: Day, _ r: Reporting) throws -> Decimal {
        guard minor != 0 else { return 0 }
        return try convert(minor, currency, factor: v(currency, on: day, r), r)
    }

    /// `minor × (v(end) − v(from))` в минорных единицах R, без округления.
    func shift(_ minor: Int64, _ currency: String, from: Day, to: Day, _ r: Reporting) throws -> Decimal {
        try exactShift(Decimal(minor), currency, from: from, to: to, r)
    }

    func exactShift(_ minor: Decimal, _ currency: String, from: Day, to: Day, _ r: Reporting) throws -> Decimal {
        guard minor != 0 else { return 0 }
        return try convert(minor, currency, factor: v(currency, on: to, r) - v(currency, on: from, r), r)
    }

    func convert(_ minor: Decimal, _ currency: String, factor: Decimal, _ r: Reporting) throws -> Decimal {
        let shift = r.scale - (try Currencies.scale(db, currency))
        return minor * factor * pow(Decimal(10), shift)
    }

    /// Курс из `REAL` → `Decimal` по кратчайшей записи (`81.2345`, а не `81.23449999…`).
    static func exact(_ rate: Double) -> Decimal { Decimal(string: String(rate))! }

    /// До минорной единицы, половина — от нуля.
    static func round(_ exact: Decimal) -> Int64 {
        var value = exact, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .plain)
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    /// Доли в процентах с одним знаком, строкой: `"12.5"`.
    func percent(_ part: Decimal, of whole: Decimal) -> String {
        Money.format(Self.round(part / whole * 1000), scale: 1)
    }

    struct CategoryKey: Hashable {
        let name: String, group: String
    }

    struct Flows {
        var income: [(CategoryKey, Decimal)]
        var expenses: [(CategoryKey, Decimal)]
        var events: [(tag: String, total: Decimal, categories: [(CategoryKey, Decimal)])]
        var incomeTotal: Decimal
        /// Со строками событий.
        var expensesTotal: Decimal
        var hasPeriodEntries: Bool
    }

    static let uncategorized = CategoryKey(name: "Без категории", group: "Без категории")

    /// Доходы и расходы за [from, to]: операции (кроме переводов) по курсу своей даты + `PeriodEntry` по курсу `to_date`.
    /// Сумма `PeriodEntry` хранится модулем в своей категории (доход — доходная, расход — расходная).
    func flows(from: Day, to: Day, _ r: Reporting, eventsSeparate: Bool = false) throws -> Flows {
        var income: [CategoryKey: Decimal] = [:], expenses: [CategoryKey: Decimal] = [:]
        var events: [String: [CategoryKey: Decimal]] = [:]
        /// Первый тег записи по id тега. Возврат без своего тега относится к событию своей траты (`link_id`).
        let tag = { (link: String, column: String, owner: String) in
            eventsSeparate ? "(SELECT t.name FROM \(link) x JOIN tag t ON t.id = x.tag_id WHERE x.\(column) = \(owner) ORDER BY t.id LIMIT 1)" : "NULL"
        }

        for op in try Row.fetchAll(db, sql: """
            SELECT o.date, o.amount_minor, o.currency, o.kind, c.name AS category, c.group_name AS grp,
                   \(eventsSeparate ? "COALESCE(\(tag("operation_tag", "operation_id", "o.id")), CASE WHEN o.kind = 'refund' THEN \(tag("operation_tag", "operation_id", "o.link_id")) END)" : "NULL") AS tag
            FROM operation o LEFT JOIN category c ON c.id = o.category_id
            WHERE o.kind <> 'transfer' AND o.date >= ? AND o.date <= ?
            """, arguments: [from.text, to.text]) {
            let key = (op["category"] as String?).map { CategoryKey(name: $0, group: op["grp"]) } ?? Self.uncategorized
            let amount = try value(op["amount_minor"], op["currency"], on: Day(op["date"]), r)
            if (op["kind"] as String) == "income" { income[key, default: 0] += amount }
            else if let tag: String = op["tag"] { events[tag, default: [:]][key, default: 0] -= amount }
            else { expenses[key, default: 0] -= amount }
        }

        for (key, amount) in try investmentIncome(from: from, to: to, r) { income[key, default: 0] += amount }

        var hasPeriodEntries = false
        for entry in try Row.fetchAll(db, sql: """
            SELECT p.to_date, p.amount_minor, p.currency, c.kind, c.name AS category, c.group_name AS grp,
                   \(tag("period_entry_tag", "period_entry_id", "p.id")) AS tag
            FROM period_entry p JOIN category c ON c.id = p.category_id
            WHERE p.to_date >= ? AND p.to_date <= ?
            """, arguments: [from.text, to.text]) {
            hasPeriodEntries = true
            let key = CategoryKey(name: entry["category"], group: entry["grp"])
            let amount = try value(entry["amount_minor"], entry["currency"], on: Day(entry["to_date"]), r)
            if (entry["kind"] as String) == "income" { income[key, default: 0] += amount }
            else if let tag: String = entry["tag"] { events[tag, default: [:]][key, default: 0] += amount }
            else { expenses[key, default: 0] += amount }
        }

        let order = { (a: (CategoryKey, Decimal), b: (CategoryKey, Decimal)) in (a.0.group, a.0.name) < (b.0.group, b.0.name) }
        let (incomeLines, expenseLines) = (income.map { ($0.key, $0.value) }.sorted(by: order),
                                           expenses.map { ($0.key, $0.value) }.sorted(by: order))
        let eventLines = events.map { tag, categories in
            let lines = categories.map { ($0.key, $0.value) }.sorted { ($0.1, $1.0.name) > ($1.1, $0.0.name) }
            return (tag: tag, total: lines.reduce(0) { $0 + $1.1 }, categories: lines)
        }.sorted { ($0.total, $1.tag) > ($1.total, $0.tag) }
        return Flows(income: incomeLines, expenses: expenseLines, events: eventLines,
                     incomeTotal: incomeLines.reduce(0) { $0 + $1.1 },
                     expensesTotal: expenseLines.reduce(0) { $0 + $1.1 } + eventLines.reduce(0) { $0 + $1.total },
                     hasPeriodEntries: hasPeriodEntries)
    }
}
