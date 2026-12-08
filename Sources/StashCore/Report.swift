import Foundation

/// Результаты `Ledger`. Суммы — десятичные строки в валюте отчёта (`Money.format`), не JSON-числа (Д1).
/// Свойства в camelCase: `AgentAPI` кодирует через `JSONEncoder` с `.convertToSnakeCase`.
///
/// ```json
/// {"from": "2026-11-01", "to": "2026-11-30", "currency": "RUB",
///  "assets": [{"account": "Карта", "class": "bank", "currency": "RUB", "balance": "1000.00", "value": "1000.00"}],
///  "assets_total": "…", "usd_share": "12.5", "income": [{"category": "Зарплата", "group": "Работа", "amount": "…"}],
///  "income_total": "…", "expenses": […], "expenses_total": "…", "events": [{"tag": "Отпуск", "amount": "…", "categories": [{"category": "Жильё", "amount": "…"}]}], "net": "…", "savings_rate": "40.0", "month_precision": false}
/// ```
/// `usd_share` и `savings_rate` — проценты с одним знаком после точки; `null`, если делить не на что (капитал 0 / доходы 0).
public struct Report: Codable, Sendable, Equatable {
    public struct Asset: Codable, Sendable, Equatable {
        public var account: String
        public var accountClass: String
        public var currency: String
        /// В валюте счёта.
        public var balance: String
        /// В валюте отчёта на дату `to`.
        public var value: String
        /// Стоимость позиций в валюте отчёта (входит в `value`); `nil` у счёта без позиций.
        public var holdings: String?

        enum CodingKeys: String, CodingKey {
            case account, currency, balance, value, holdings
            case accountClass = "class"
        }
    }

    public struct Line: Codable, Sendable, Equatable {
        public var category: String
        public var group: String
        public var amount: String
    }

    /// Событие (тег): расходы с тегом отдельно от категорий. Заполняется только при `eventsSeparate`.
    public struct EventLine: Codable, Sendable, Equatable {
        public struct Category: Codable, Sendable, Equatable {
            public var category: String
            public var amount: String
        }

        public var tag: String
        public var amount: String
        public var categories: [Category]
    }

    public var from: Day
    public var to: Day
    public var currency: String
    public var assets: [Asset]
    public var assetsTotal: String
    public var usdShare: String?
    public var income: [Line]
    public var incomeTotal: String
    /// Расходы положительные; возврат уменьшает расход своей категории.
    public var expenses: [Line]
    public var expensesTotal: String
    /// `expenses_total` включает и их; без `eventsSeparate` — пусто.
    public var events: [EventLine]
    public var net: String
    public var savingsRate: String?
    /// В период попала хотя бы одна помесячная запись (`PeriodEntry`): точность — месяц.
    public var monthPrecision: Bool

    enum CodingKeys: String, CodingKey {
        case from, to, currency, assets, assetsTotal, usdShare, income, incomeTotal, expenses, expensesTotal, events, net, savingsRate
        case monthPrecision
    }

    /// `null` пишется явно (синтезированный `encode` опустил бы ключ).
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(from, forKey: .from)
        try c.encode(to, forKey: .to)
        try c.encode(currency, forKey: .currency)
        try c.encode(assets, forKey: .assets)
        try c.encode(assetsTotal, forKey: .assetsTotal)
        try c.encode(usdShare, forKey: .usdShare)
        try c.encode(income, forKey: .income)
        try c.encode(incomeTotal, forKey: .incomeTotal)
        try c.encode(expenses, forKey: .expenses)
        try c.encode(expensesTotal, forKey: .expensesTotal)
        try c.encode(events, forKey: .events)
        try c.encode(net, forKey: .net)
        try c.encode(savingsRate, forKey: .savingsRate)
        try c.encode(monthPrecision, forKey: .monthPrecision)
    }
}

/// Разбор изменения капитала по месяцам: Δ капитала = сбережения + эффект курса + необъяснённое (рынок и прочее).
///
/// ```json
/// {"from": "2026-10-01", "to": "2026-11-30", "currency": "RUB",
///  "months": [{"month": "2026-10", "capital_start": "…", "capital_end": "…", "savings": "…", "fx_effect": "…", "unexplained": "…"}],
///  "total": {"capital_start": "…", "capital_end": "…", "savings": "…", "fx_effect": "…", "unexplained": "…"}}
/// ```
/// `from`/`to` — как в запросе; месяцы расширены до целых, но последний месяц кончается на `to`.
public struct Decomposition: Codable, Sendable, Equatable {
    public struct Month: Codable, Sendable, Equatable {
        public var month: String
        public var capitalStart: String
        public var capitalEnd: String
        public var savings: String
        public var fxEffect: String
        public var unexplained: String
    }

    public struct Total: Codable, Sendable, Equatable {
        public var capitalStart: String
        public var capitalEnd: String
        public var savings: String
        public var fxEffect: String
        public var unexplained: String
    }

    public var from: Day
    public var to: Day
    public var currency: String
    public var months: [Month]
    public var total: Total
}
