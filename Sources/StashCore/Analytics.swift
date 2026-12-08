import Foundation
import GRDB

// Аналитика для экранов. Суммы — десятичные строки в валюте отчёта, доли — проценты с одним знаком (`"12.5"`).
// Копится точно (`Decimal`), округляется только то, что уходит в ответ (Д2, как в `Ledger.report`).

// MARK: результаты

/// Капитал по классам счетов на дату. Классы с нулевой суммой пропущены, сортировка по убыванию суммы.
public struct CapitalByClass: Codable, Sendable, Equatable {
    public struct ClassShare: Codable, Sendable, Equatable {
        public var accountClass: String
        public var value: String
        /// `nil`, если весь капитал равен нулю.
        public var share: String?

        enum CodingKeys: String, CodingKey {
            case value, share
            case accountClass = "class"
        }
    }

    public var on: Day
    public var currency: String
    public var total: String
    public var classes: [ClassShare]
}

/// Капитал по валюте счёта (RUB, USD, прочие) на дату. Нулевые пропущены, сортировка по убыванию суммы.
public struct CurrencySplit: Codable, Sendable, Equatable {
    public struct Part: Codable, Sendable, Equatable {
        public var currency: String
        public var value: String
        public var share: String?
    }

    public var on: Day
    public var currency: String
    public var total: String
    public var parts: [Part]
}

/// Точка помесячных рядов. `end` — последний день месяца или `to` запроса.
public struct MonthPoint: Codable, Sendable, Equatable {
    public var month: String
    public var end: Day
    public var capital: String
    public var usdShare: String?
    public var income: String
    public var expenses: String
    public var savings: String
}

/// Накопленные расходы этого месяца (1…сегодня) против прошлого (1…конец). `current` после сегодня и `previous`
/// после конца прошлого месяца — `nil`. «Тот же день» в коротком прошлом месяце — его последний день.
public struct Pace: Codable, Sendable, Equatable {
    public struct Point: Codable, Sendable, Equatable {
        public var day: Int
        public var current: String?
        public var previous: String?
    }

    public var days: [Point]
    public var currentToDate: String
    public var previousToSameDay: String
    public var delta: String
    /// `nil`, если прошлый месяц нулевой.
    public var deltaPercent: String?
}

/// Текущий отрезок против предыдущего по категориям; сортировка по |delta| по убыванию.
public struct Comparison: Codable, Sendable, Equatable {
    public struct CategoryDelta: Codable, Sendable, Equatable {
        public var category: String
        public var group: String
        public var current: String
        public var previous: String
        public var delta: String
    }

    public var previousFrom: Day
    public var previousTo: Day
    public var income: [CategoryDelta]
    public var expenses: [CategoryDelta]
}

/// Счёт для списка «сверка N дней назад · +k записей».
public struct AccountStatus: Codable, Sendable, Equatable {
    public var account: String
    public var accountClass: String
    public var currency: String
    public var archived: Bool
    /// В валюте счёта.
    public var balance: String
    /// В валюте отчёта.
    public var value: String
    /// Количество USDT по снимку состава, если на счёте есть позиция.
    public var usdt: String? = nil
    public var lastSnapshot: Day?
    public var daysSinceSnapshot: Int?
    /// Операции счёта после последней сверки (без сверки — все).
    public var opsAfterSnapshot: Int

    enum CodingKeys: String, CodingKey {
        case account, currency, archived, balance, value, usdt, lastSnapshot, daysSinceSnapshot, opsAfterSnapshot
        case accountClass = "class"
    }
}

/// Пункт «Требует внимания» (Е5): правило + текст + действие.
public struct AttentionItem: Codable, Sendable, Equatable {
    public enum Rule: String, Codable, Sendable {
        case staleBalance = "stale_balance"
        case oldDebt = "old_debt"
        case incomeLate = "income_late"
        case paceHigh = "pace_high"
        case unexplainedHigh = "unexplained_high"
        case sourceError = "source_error"
    }

    public struct Action: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case balance, debt, capital, expenses, income, sources }

        public var kind: Kind
        public var account: String?
    }

    public var rule: Rule
    public var title: String
    public var detail: String
    public var action: Action
}

// MARK: расчёты

extension Ledger {
    /// Порог «давно» в днях: сверка, движение по долгу.
    static let staleDays = 30
    /// Ожидаемый доход считается опоздавшим через столько дней после срока.
    static let incomeGraceDays = 3
    /// Платёж мог прийти раньше срока на столько дней.
    static let incomeEarlyDays = 5

    public func capitalByClass(on day: Day, in reporting: String) throws -> CapitalByClass {
        let r = try Reporting(db, reporting)
        let held = try positions(on: day, r)
        let total = held.reduce(Decimal(0)) { $0 + $1.value }
        var byClass: [String: Decimal] = [:]
        for p in held {
            byClass[p.account.accountClass, default: 0] += p.cash
            for h in p.holdings { byClass[h.holding.instrumentClass, default: 0] += h.value }
        }
        let classes = Schema.assetClasses.compactMap { cls in byClass[cls].map { (cls, $0) } }
            .filter { $0.1 != 0 }
            .sorted { $0.1 > $1.1 }
        return CapitalByClass(on: day, currency: reporting, total: format(total, r), classes: classes.map {
            .init(accountClass: $0.0, value: format($0.1, r), share: total == 0 ? nil : percent($0.1, of: total))
        })
    }

    public func currencySplit(on day: Day, in reporting: String) throws -> CurrencySplit {
        let r = try Reporting(db, reporting)
        let held = try positions(on: day, r)
        let total = held.reduce(Decimal(0)) { $0 + $1.value }
        var byCurrency: [String: Decimal] = [:]
        for p in held {
            byCurrency[p.account.currency, default: 0] += p.cash
            for h in p.holdings { byCurrency[h.holding.currency, default: 0] += h.value }
        }
        let parts = byCurrency.filter { $0.value != 0 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
        return CurrencySplit(on: day, currency: reporting, total: format(total, r), parts: parts.map {
            .init(currency: $0.key, value: format($0.value, r), share: total == 0 ? nil : percent($0.value, of: total))
        })
    }

    /// Месяцы расширены как в `decomposition`: месяц с `to` кончается на `to`. Капитал и доля $ — на конец месяца.
    public func monthly(from: Day, to: Day, in reporting: String) throws -> [MonthPoint] {
        try checkRange(from, to)
        let r = try Reporting(db, reporting)
        var points: [MonthPoint] = []
        var month = from.monthStart()
        while month <= to {
            let end = min(month.monthEnd, to)
            let held = try positions(on: end, r)
            let capital = held.reduce(Decimal(0)) { $0 + $1.value }
            let usd = held.reduce(Decimal(0)) { sum, p in
                sum + (p.account.currency == "USD" ? p.cash : 0) + p.holdings.filter { $0.holding.currency == "USD" }.reduce(0) { $0 + $1.value }
            }
            let flows = try flows(from: month, to: end, r)
            points.append(.init(month: month.month, end: end, capital: format(capital, r),
                                usdShare: capital == 0 ? nil : percent(usd, of: capital),
                                income: format(flows.incomeTotal, r), expenses: format(flows.expensesTotal, r),
                                savings: format(flows.incomeTotal - flows.expensesTotal, r)))
            month = month.monthStart(1)
        }
        return points
    }

    /// Расходы — как в отчёте: операции расход/возврат по дате операции + `PeriodEntry` по `to_date`.
    public func pace(today: Day, in reporting: String) throws -> Pace {
        let r = try Reporting(db, reporting)
        let (current, previous) = try paceTotals(today: today, r)
        let sameDay = min(today.d, previous.count)
        let (currentToDate, previousToSameDay) = (current[today.d - 1], previous[sameDay - 1])
        let delta = currentToDate - previousToSameDay
        return Pace(
            days: (1...max(today.d, previous.count)).map { day in
                .init(day: day, current: day <= current.count ? format(current[day - 1], r) : nil,
                      previous: day <= previous.count ? format(previous[day - 1], r) : nil)
            },
            currentToDate: format(currentToDate, r), previousToSameDay: format(previousToSameDay, r),
            delta: format(delta, r), deltaPercent: previousToSameDay == 0 ? nil : percent(delta, of: previousToSameDay))
    }

    /// Предыдущий отрезок (Е2): часть календарного месяца с 1-го числа → прошлый месяц с 1-го по тот же день
    /// (полный месяц → полный прошлый); иначе отрезок той же длины сразу перед `from`.
    public func comparison(from: Day, to: Day, in reporting: String) throws -> Comparison {
        try checkRange(from, to)
        let r = try Reporting(db, reporting)
        let (previousFrom, previousTo) = Self.previousSegment(from: from, to: to)
        let (now, before) = (try flows(from: from, to: to, r), try flows(from: previousFrom, to: previousTo, r))
        return Comparison(previousFrom: previousFrom, previousTo: previousTo,
                          income: deltas(now.income, before.income, r), expenses: deltas(now.expenses, before.expenses, r))
    }

    /// Не архивные счета и архивные с ненулевым балансом.
    public func accountsStatus(on day: Day, in reporting: String) throws -> [AccountStatus] {
        let r = try Reporting(db, reporting)
        return try positions(on: day, r).map { p in
            let info = try snapshotInfo(accountID: p.account.id, on: day)
            let usdt = p.holdings.first { $0.holding.instrumentClass == Schema.stablecoinAssetClass }?.holding.quantity
            return AccountStatus(
                account: p.account.name, accountClass: p.account.accountClass, currency: p.account.currency,
                archived: p.account.archived, balance: Money.format(p.balance, scale: try Currencies.scale(db, p.account.currency)),
                value: format(p.value, r), usdt: usdt.map { Portfolio.text($0, Schema.quantityScale) },
                lastSnapshot: info.date, daysSinceSnapshot: info.date.map { day.days(since: $0) },
                opsAfterSnapshot: info.opsAfter)
        }
    }

    /// Пункты Е5 в ₽, порядок: сверки, долги, доходы, темп, необъяснённое, ошибка источников цен.
    public func attention(today: Day) throws -> [AttentionItem] {
        let r = try Reporting(db, "RUB")
        var items: [AttentionItem] = []

        for p in try positions(on: today, r) where !p.account.archived && (p.balance != 0 || !p.holdings.isEmpty) {
            let name = p.account.name
            let info = try snapshotInfo(accountID: p.account.id, on: today)
            if p.account.accountClass == "receivable" {
                let last = try lastMovement(accountID: p.account.id, on: today)
                guard let last, today.days(since: last) > Self.staleDays else { continue }
                let days = today.days(since: last)
                items.append(.init(rule: .oldDebt, title: "\(name) должен \(human(p.value, r))",
                                   detail: "\(days) \(Self.plural(days, "день", "дня", "дней")) без движения · напомнить?",
                                   action: .init(kind: .debt, account: name)))
            } else if let date = info.date {
                let days = today.days(since: date)
                guard days > Self.staleDays else { continue }
                items.append(.init(rule: .staleBalance, title: "\(name): сверка \(days) \(Self.plural(days, "день", "дня", "дней")) назад",
                                   detail: "последняя сверка \(Self.human(date))\(Self.after(info.opsAfter))",
                                   action: .init(kind: .balance, account: name)))
            } else {
                items.append(.init(rule: .staleBalance, title: "\(name): сверки не было",
                                   detail: "баланс считается только по записям\(Self.after(info.opsAfter))",
                                   action: .init(kind: .balance, account: name)))
            }
        }

        items += try lateIncome(today: today, r)

        let pace = try paceTotals(today: today, r)
        let (current, previous) = (pace.current[today.d - 1], pace.previous[min(today.d, pace.previous.count) - 1])
        let excess = current - previous
        if previous > 0, excess > previous * Decimal(string: "0.05")!, excess > Decimal(1000) * pow(Decimal(10), r.scale) {
            let month = today.monthStart()
            let top = try comparison(from: month, to: today, in: r.code).expenses.first { Self.isPositive($0.delta) }
            items.append(.init(rule: .paceHigh, title: "Темп трат выше прошлого месяца на \(human(excess, r))",
                               detail: "к \(today.d)-му дню\(top.map { " · главный вклад: \($0.category)" } ?? "")",
                               action: .init(kind: .expenses, account: nil)))
        }

        let last = today.monthStart(-1)
        if let month = try decomposition(from: last, to: last.monthEnd, in: r.code).months.first {
            let unexplained = Decimal(try Money.parse(month.unexplained, scale: r.scale))
            let savings = Decimal(try Money.parse(month.savings, scale: r.scale))
            if abs(unexplained) > abs(savings) * Decimal(string: "0.2")! {
                items.append(.init(rule: .unexplainedHigh, title: "Необъяснённое за прошлый месяц \(human(unexplained, r))",
                                   detail: "забытая трата или переоценка?", action: .init(kind: .capital, account: nil)))
            }
        }
        if let errors = try Market.lastErrors(db), let first = errors.first {
            items.append(.init(rule: .sourceError, title: "Цены и выплаты обновились не все",
                               detail: errors.count > 1 ? "\(first) · и ещё \(errors.count - 1)" : first,
                               action: .init(kind: .sources, account: nil)))
        }
        return items
    }

    // MARK: внутреннее

    struct Position {
        let account: AccountRow
        /// Деньги в валюте счёта.
        let balance: Int64
        /// Деньги в R.
        let cash: Decimal
        /// Позиции и их стоимость в R.
        let holdings: [(holding: Holding, value: Decimal)]
        var value: Decimal { holdings.reduce(cash) { $0 + $1.value } }
    }

    /// Счета на дату: деньги, позиции и оценка в R. Архивные без денег и позиций пропущены.
    func positions(on day: Day, _ r: Reporting) throws -> [Position] {
        try accounts().compactMap { a in
            let balance = try balance(accountID: a.id, on: day)
            let held = try holdings(accountID: a.id, on: day)
            if a.archived && balance == 0 && held.isEmpty { return nil }
            return Position(account: a, balance: balance, cash: try value(balance, a.currency, on: day, r),
                            holdings: try held.map { ($0, try exactValue($0.value, $0.currency, on: day, r)) })
        }
    }

    func format(_ exact: Decimal, _ r: Reporting) -> String { Money.format(Self.round(exact), scale: r.scale) }

    /// Последняя сверка на дату или раньше и число операций счёта после неё (≤ даты).
    func snapshotInfo(accountID: Int64, on day: Day) throws -> (date: Day?, opsAfter: Int) {
        let text = try String.fetchOne(db, sql: "SELECT MAX(date) FROM balance_snapshot WHERE account_id = ? AND date <= ?",
                                       arguments: [accountID, day.text])
        let ops = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM operation WHERE account_id = ? AND date > ? AND date <= ?",
                                   arguments: [accountID, text ?? "", day.text])!
        return (try text.map(Day.init), ops)
    }

    /// Последняя сверка или операция счёта на дату или раньше.
    func lastMovement(accountID: Int64, on day: Day) throws -> Day? {
        try String.fetchOne(db, sql: """
            SELECT MAX(d) FROM (SELECT MAX(date) AS d FROM balance_snapshot WHERE account_id = ? AND date <= ?
                                UNION ALL SELECT MAX(date) FROM operation WHERE account_id = ? AND date <= ?)
            """, arguments: [accountID, day.text, accountID, day.text]).map(Day.init)
    }

    /// Накопленные расходы по дням месяца: этот (1…сегодня) и прошлый (1…конец).
    func paceTotals(today: Day, _ r: Reporting) throws -> (current: [Decimal], previous: [Decimal]) {
        let previous = today.monthStart(-1)
        return (try cumulativeExpenses(month: today.monthStart(), days: today.d, r),
                try cumulativeExpenses(month: previous, days: previous.daysInMonth, r))
    }

    func cumulativeExpenses(month: Day, days: Int, _ r: Reporting) throws -> [Decimal] {
        var perDay = [Decimal](repeating: 0, count: days)
        let (from, to) = (month.text, Day(y: month.y, m: month.m, d: days).text)
        for op in try Row.fetchAll(db, sql: """
            SELECT date, amount_minor, currency FROM operation
            WHERE kind IN ('expense', 'refund') AND date >= ? AND date <= ?
            """, arguments: [from, to]) {
            let day = try Day(op["date"])
            perDay[day.d - 1] -= try value(op["amount_minor"], op["currency"], on: day, r)
        }
        for entry in try Row.fetchAll(db, sql: """
            SELECT p.to_date, p.amount_minor, p.currency FROM period_entry p JOIN category c ON c.id = p.category_id
            WHERE c.kind = 'expense' AND p.to_date >= ? AND p.to_date <= ?
            """, arguments: [from, to]) {
            let day = try Day(entry["to_date"])
            perDay[day.d - 1] += try value(entry["amount_minor"], entry["currency"], on: day, r)
        }
        var sum = Decimal(0)
        return perDay.map { sum += $0; return sum }
    }

    static func previousSegment(from: Day, to: Day) -> (Day, Day) {
        if from.d == 1, from.month == to.month {
            let month = from.monthStart(-1)
            let end = to == to.monthEnd ? month.monthEnd : Day(y: month.y, m: month.m, d: min(to.d, month.daysInMonth))
            return (month, end)
        }
        let end = from.previous
        return (end.adding(days: -to.days(since: from)), end)
    }

    func deltas(_ now: [(CategoryKey, Decimal)], _ before: [(CategoryKey, Decimal)], _ r: Reporting) -> [Comparison.CategoryDelta] {
        let (current, previous) = (Dictionary(uniqueKeysWithValues: now), Dictionary(uniqueKeysWithValues: before))
        return Set(current.keys).union(previous.keys).map { key in
            let (c, p) = (current[key] ?? 0, previous[key] ?? 0)
            return (key, c, p, c - p)
        }
        .sorted { (abs($0.3), $1.0.name) > (abs($1.3), $0.0.name) }
        .map { .init(category: $0.0.name, group: $0.0.group, current: format($0.1, r), previous: format($0.2, r), delta: format($0.3, r)) }
    }

    /// З3: статус строки плана вида `kind` со сроком `due`. Операция того же вида в категории плана (без категории — любая)
    /// с `срок − 5 дней` по сегодня — `received`; срок + 3 дня прошёл, а операции нет — `missing`; иначе `upcoming`
    /// с `daysLeft` до срока (в пределах льготы после срока — 0 или меньше).
    func planStatus(kind: String, categoryID: Int64?, due: Day, today: Day) throws -> (status: PlanStatus, daysLeft: Int?) {
        let arrived = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM operation WHERE kind = ? AND date >= ? AND date <= ? AND (? IS NULL OR category_id = ?))
            """, arguments: [kind, due.adding(days: -Self.incomeEarlyDays).text, today.text, categoryID, categoryID])!
        if arrived { return (.received, nil) }
        if today > due.adding(days: Self.incomeGraceDays) { return (.missing, nil) }
        return (.upcoming, due.days(since: today))
    }

    /// Ежемесячный плановый доход месяца `today`, который по `planStatus` не пришёл.
    func lateIncome(today: Day, _ r: Reporting) throws -> [AttentionItem] {
        var items: [AttentionItem] = []
        for plan in try Row.fetchAll(db, sql: """
            SELECT name, category_id, amount_minor, currency, day_of_month FROM planned
            WHERE kind = 'income' AND schedule = 'monthly'
              AND (from_month IS NULL OR from_month <= ?) AND (to_month IS NULL OR to_month >= ?)
            ORDER BY id
            """, arguments: [today.month, today.month]) {
            let due = Day(y: today.y, m: today.m, d: min(plan["day_of_month"], today.daysInMonth))
            guard try planStatus(kind: "income", categoryID: plan["category_id"], due: due, today: today).status == .missing else { continue }
            let amount = try value(plan["amount_minor"], plan["currency"], on: today, r)
            items.append(.init(rule: .incomeLate, title: "«\(plan["name"] as String)» ещё не пришло",
                               detail: "ждали \(Self.human(due)) · \(human(amount, r))", action: .init(kind: .income, account: nil)))
        }
        return items
    }

    /// `"12 400 ₽"` (неразрывные пробелы), целые рубли.
    func human(_ exact: Decimal, _ r: Reporting) -> String {
        let whole = Self.round(exact / pow(Decimal(10), r.scale))
        var grouped = ""
        for (i, digit) in String(whole.magnitude).reversed().enumerated() {
            if i > 0 && i % 3 == 0 { grouped.append("\u{00A0}") }
            grouped.append(digit)
        }
        return (whole < 0 ? "−" : "") + String(grouped.reversed()) + "\u{00A0}₽"
    }

    static let monthNames = ["января", "февраля", "марта", "апреля", "мая", "июня",
                             "июля", "августа", "сентября", "октября", "ноября", "декабря"]

    static func human(_ day: Day) -> String { "\(day.d) \(monthNames[day.m - 1])" }

    static func after(_ ops: Int) -> String {
        ops == 0 ? "" : " · после неё \(ops) \(plural(ops, "запись", "записи", "записей"))"
    }

    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        if (11...14).contains(n % 100) { return many }
        return switch n % 10 { case 1: one; case 2...4: few; default: many }
    }

    static func isPositive(_ amount: String) -> Bool { !amount.hasPrefix("-") && amount.contains { $0 != "0" && $0 != "." } }
}

// MARK: дни

extension Day {
    /// Дней от 1970-01-01 (григорианский календарь).
    var ordinal: Int {
        let year = m <= 2 ? y - 1 : y
        let era = (year >= 0 ? year : year - 399) / 400
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    init(ordinal: Int) {
        let z = ordinal + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        self.init(y: yearOfEra + era * 400 + (month <= 2 ? 1 : 0), m: month, d: dayOfYear - (153 * shifted + 2) / 5 + 1)
    }

    func adding(days: Int) -> Day { Day(ordinal: ordinal + days) }
    func days(since other: Day) -> Int { ordinal - other.ordinal }
}
