import Foundation
import GRDB

// Прогноз (З1–З7) и плановые записи (З10). Суммы — десятичные строки в валюте отчёта.
// Строки округляются до минорной единицы сразу, итоги — сумма округлённых, чтобы экран сходился с карточкой.

/// Статус строки плана (З3). Для `upcoming` рядом — `daysLeft`.
public enum PlanStatus: String, Codable, Sendable {
    case received, missing, upcoming
}

/// Строка прогноза: доход, регулярный или запланированный расход.
public struct ForecastLine: Codable, Sendable, Equatable {
    public var plannedId: Int64
    public var name: String
    public var category: String?
    public var date: String
    /// В валюте отчёта по курсу на сегодня.
    public var amount: String
    public var originalAmount: String
    public var originalCurrency: String
    /// `schedule` | `broker` | `plan`
    public var source: String
    public var security: String?
    /// `nil` у запланированных разовых расходов: у них нет «списано / не списано».
    public var status: PlanStatus?
    /// Дней от сегодня до срока; только у `upcoming`, после срока (в пределах льготы) — 0 или меньше.
    public var daysLeft: Int?
}

/// Обычные траты категории по истории 6 месяцев: медиана и диапазон.
public struct ForecastBaseline: Codable, Sendable, Equatable {
    public var category: String
    public var group: String
    public var median: String
    public var min: String
    public var max: String
}

public struct ForecastMonth: Codable, Sendable, Equatable {
    /// `YYYY-MM`
    public var month: String
    public var isCurrent: Bool
    public var income: [ForecastLine]
    /// Купоны и дивиденды по бумагам в портфеле с выплатой в этом месяце (И17, И26): известные и ≈ входят
    /// в `incomeTotal`, «неизвестно» — нет. Возврат номинала — не доход, его здесь нет.
    public var payouts: [PayoutLine]
    public var regular: [ForecastLine]
    public var planned: [ForecastLine]
    public var baseline: [ForecastBaseline]
    public var baselineTotal: String
    /// Запас на непредвиденное: `eventsAverage` − запланированное, не ниже нуля.
    public var reserve: String
    /// Средние траты событий в месяц за 12 полных месяцев (одно на все месяцы прогноза).
    public var eventsAverage: String
    public var incomeTotal: String
    /// Регулярные + обычные + запланированное + запас.
    public var expenseTotal: String
    public var savings: String
    /// Только у идущего месяца: траты с 1-го числа по сегодня.
    public var spentToDate: String?
}

public enum Forecast {
    static let baselineMonths = 6
    static let reserveMonths = 12

    /// Текущий месяц и `count − 1` следующих. Прошлое по курсу даты, плановые суммы — по курсу на `today`.
    public static func months(_ db: Database, today: Day, in currency: String, count: Int = 4) throws -> [ForecastMonth] {
        let ledger = Ledger(db), r = try Ledger.Reporting(db, currency)
        let format = { (minor: Int64) in Money.format(minor, scale: r.scale) }
        let plans = try Row.fetchAll(db, sql: """
            SELECT p.id, p.name, p.kind, p.category_id, c.name AS category, p.amount_minor, p.currency, p.schedule, p.date,
                   p.day_of_month, p.from_month, p.to_month, p.security, p.source
            FROM planned p LEFT JOIN category c ON c.id = p.category_id ORDER BY p.id
            """)
        let isRegular = { (p: Row) in (p["kind"] as String) == "expense" && (p["schedule"] as String) == "monthly" }
        let regularCategories = Set(plans.filter(isRegular).compactMap { $0["category"] as String? })
        let baseline = try baseline(ledger, r, today: today, excluding: regularCategories)
        let baselineTotal = baseline.reduce(Int64(0)) { $0 + $1.median }
        let events = try ledger.flows(from: today.monthStart(-reserveMonths), to: today.monthStart(-1).monthEnd, r, eventsSeparate: true)
            .events.reduce(Decimal(0)) { $0 + $1.total }
        let average = Ledger.round(events / Decimal(reserveMonths))

        return try (0..<count).map { offset in
            let start = today.monthStart(offset), month = start.month
            func line(_ p: Row, _ due: Day, status: Bool) throws -> (ForecastLine, Int64) {
                let currency: String = p["currency"]
                let minor = Ledger.round(try ledger.value(p["amount_minor"], currency, on: today, r))
                var state: (status: PlanStatus, daysLeft: Int?)?
                if status {
                    state = offset > 0 ? (.upcoming, due.days(since: today))
                        : try ledger.planStatus(kind: p["kind"], categoryID: p["category_id"], due: due, today: today)
                }
                return (ForecastLine(
                    plannedId: p["id"], name: p["name"], category: p["category"], date: due.text, amount: format(minor),
                    originalAmount: Money.format(p["amount_minor"], scale: try Currencies.scale(db, currency)),
                    originalCurrency: currency, source: p["source"], security: p["security"],
                    status: state?.status, daysLeft: state?.daysLeft), minor)
            }
            var income: [(ForecastLine, Int64)] = [], regular = income, planned = income
            for p in plans {
                if (p["schedule"] as String) == "monthly" {
                    let (from, to): (String?, String?) = (p["from_month"], p["to_month"])
                    guard from.map({ $0 <= month }) ?? true, to.map({ $0 >= month }) ?? true else { continue }
                    let due = Day(y: start.y, m: start.m, d: min(p["day_of_month"], start.daysInMonth))
                    if (p["kind"] as String) == "income" { income.append(try line(p, due, status: true)) }
                    else { regular.append(try line(p, due, status: true)) }
                } else if (p["date"] as String).hasPrefix(month) {
                    let due = try Day(p["date"])
                    if (p["kind"] as String) == "income" { income.append(try line(p, due, status: true)) }
                    else { planned.append(try line(p, due, status: false)) }
                }
            }
            let byDate = { (a: (ForecastLine, Int64), b: (ForecastLine, Int64)) in (a.0.date, a.0.plannedId) < (b.0.date, b.0.plannedId) }
            let sum = { (lines: [(ForecastLine, Int64)]) in lines.reduce(Int64(0)) { $0 + $1.1 } }
            let reserve = Swift.max(0, average - sum(planned))
            let payouts = try Portfolio.payouts(db, from: start, to: start.monthEnd, today: today, in: currency).filter { $0.kind != "principal" }
            let payoutTotal = try payouts.compactMap(\.amount).reduce(Int64(0)) { $0 + (try Money.parse($1, scale: r.scale)) }
            let incomeTotal = sum(income) + payoutTotal
            let expenseTotal = sum(regular) + baselineTotal + sum(planned) + reserve
            return ForecastMonth(
                month: month, isCurrent: offset == 0,
                income: income.sorted(by: byDate).map(\.0), payouts: payouts, regular: regular.sorted(by: byDate).map(\.0),
                planned: planned.sorted(by: byDate).map(\.0),
                baseline: baseline.map { .init(category: $0.category, group: $0.group, median: format($0.median), min: format($0.min), max: format($0.max)) },
                baselineTotal: format(baselineTotal), reserve: format(reserve), eventsAverage: format(average), incomeTotal: format(incomeTotal),
                expenseTotal: format(expenseTotal), savings: format(incomeTotal - expenseTotal),
                spentToDate: offset == 0 ? format(Ledger.round(try ledger.flows(from: start, to: today, r).expensesTotal)) : nil)
        }
    }

    /// З4: 6 полных месяцев до месяца `today`, расходы без событий; месяц без трат категории — 0.
    private static func baseline(_ ledger: Ledger, _ r: Ledger.Reporting, today: Day, excluding: Set<String>)
        throws -> [(category: String, group: String, median: Int64, min: Int64, max: Int64)] {
        var history: [Ledger.CategoryKey: [Decimal]] = [:]
        for back in 1...baselineMonths {
            let month = today.monthStart(-back)
            for (key, amount) in try ledger.flows(from: month, to: month.monthEnd, r, eventsSeparate: true).expenses
            where !excluding.contains(key.name) {
                history[key, default: Array(repeating: 0, count: baselineMonths)][back - 1] = amount
            }
        }
        return history.map { key, values in
            let s = values.sorted(), mid = s.count / 2
            let median = s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2
            return (key.name, key.group, Ledger.round(median), Ledger.round(s[0]), Ledger.round(s[s.count - 1]))
        }.sorted { ($1.2, $0.0) < ($0.2, $1.0) }
    }
}

/// Строка таблицы `planned` для списка и агента. Сумма — в валюте плана.
public struct PlannedInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var name: String
    public var kind: String
    public var category: String?
    public var amount: String
    public var currency: String
    public var schedule: String
    public var date: String?
    public var dayOfMonth: Int?
    public var fromMonth: String?
    public var toMonth: String?
    public var security: String?
    public var tag: String?
    public var source: String
}

public enum Planned {
    public static func list(_ db: Database) throws -> [PlannedInfo] {
        try Row.fetchAll(db, sql: """
            SELECT p.id, p.name, p.kind, c.name AS category, p.amount_minor, p.currency, p.schedule, p.date, p.day_of_month,
                   p.from_month, p.to_month, p.security, t.name AS tag, p.source
            FROM planned p LEFT JOIN category c ON c.id = p.category_id LEFT JOIN tag t ON t.id = p.tag_id ORDER BY p.id
            """).map { row in
            PlannedInfo(
                id: row["id"], name: row["name"], kind: row["kind"], category: row["category"],
                amount: Money.format(row["amount_minor"], scale: try Currencies.scale(db, row["currency"])), currency: row["currency"],
                schedule: row["schedule"], date: row["date"], dayOfMonth: row["day_of_month"], fromMonth: row["from_month"],
                toMonth: row["to_month"], security: row["security"], tag: row["tag"], source: row["source"])
        }
    }

    public static func delete(_ db: Database, id: Int64) throws {
        try db.execute(sql: "DELETE FROM planned WHERE id = ?", arguments: [id])
        guard db.changesCount > 0 else { throw APIError(.notFound, "Нет плана \(id)") }
    }
}
