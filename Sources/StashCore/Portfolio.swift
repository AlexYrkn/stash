import Foundation
import GRDB

// Портфель (И10–И27): оценка позиций и зачисленные выплаты.
//
// Счёт с позициями = деньги + позиции. Деньги — как у любого счёта (сверка + операции после неё) плюс выплаты,
// зачисленные после последней сверки (И25). Позиции — последний снимок состава на дату или раньше × цена.
// Количество хранится в 10⁻⁸ единицы, цена и выплата на единицу — в 10⁻⁹ валюты инструмента, поэтому стоимость
// считается точно (`Decimal`) в минорных единицах валюты инструмента и округляется, как всё в `Ledger`, только при показе.

extension Ledger {
    /// Позиция счёта на дату со стоимостью в минорных единицах валюты инструмента (точно).
    struct Holding {
        let instrumentID: Int64
        let instrumentClass: String
        let currency: String
        /// В 10⁻⁸ единицы.
        let quantity: Int64
        let value: Decimal
    }

    /// Последний снимок состава счёта на дату или раньше: инструмент → количество. Снимка нет — пусто.
    func quantities(accountID: Int64, on day: Day) throws -> [Int64: Int64] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.instrument_id, p.quantity FROM position p
            WHERE p.snapshot_id = (SELECT id FROM holdings_snapshot WHERE account_id = ? AND date <= ? ORDER BY date DESC LIMIT 1)
            """, arguments: [accountID, day.text])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["instrument_id"], $0["quantity"]) })
    }

    /// Цена единицы с НКД в 10⁻⁹ валюты инструмента: последняя запись на дату или раньше. С даты погашения облигация
    /// стоит 0 — номинал приходит деньгами (выплата `principal`). Цены нет — `no_price`.
    func unitPrice(instrumentID: Int64, on day: Day) throws -> Int64 {
        let instrument = try Portfolio.instrument(db, instrumentID)
        if instrument.isUSDT { return USDT.unitNano }
        let maturity = instrument.maturity
        if let maturity, maturity <= day.text { return 0 }
        let row = try Row.fetchOne(db, sql: """
            SELECT price_nano + aci_nano AS unit FROM price WHERE instrument_id = ? AND date <= ? ORDER BY date DESC LIMIT 1
            """, arguments: [instrumentID, day.text])
        guard let unit: Int64 = row?["unit"] else {
            throw APIError(.noPrice, "Нет цены «\(instrument.name)» на \(day) или раньше")
        }
        return unit
    }

    /// Позиции счёта на дату со стоимостью.
    func holdings(accountID: Int64, on day: Day) throws -> [Holding] {
        try quantities(accountID: accountID, on: day).sorted { $0.key < $1.key }.map { id, quantity in
            let instrument = try Portfolio.instrument(db, id)
            let currency = instrument.currency
            return Holding(instrumentID: id, instrumentClass: instrument.isUSDT ? Schema.stablecoinAssetClass : instrument.cls,
                           currency: currency, quantity: quantity,
                           value: try Self.minor(quantity: quantity, unitNano: unitPrice(instrumentID: id, on: day),
                                                 scale: Currencies.scale(db, currency)))
        }
    }

    /// Стоимость позиций счёта в валюте отчёта на дату, точно.
    func holdingsValue(accountID: Int64, on day: Day, _ r: Reporting) throws -> Decimal {
        try holdings(accountID: accountID, on: day).reduce(Decimal(0)) { try $0 + exactValue($1.value, $1.currency, on: day, r) }
    }

    /// Выплаты, зачисленные на счёт в (`after`, `through`], в минорных единицах валюты счёта: каждая по курсу дня
    /// выплаты, округлена отдельно. Количество — из снимка состава на дату реестра (И25); купоны и дивиденды — на руки,
    /// за вычетом налога счёта (И16), возврат номинала — целиком. Отменённые и с неизвестной суммой не зачисляются.
    func credits(accountID: Int64, after: String, through day: Day) throws -> Int64 {
        try creditList(accountID: accountID, after: after, through: day).reduce(0) { $0 + $1.minor }
    }

    /// Зачисленная выплата: в минорных единицах валюты счёта по курсу дня выплаты.
    struct Credit {
        let instrumentID: Int64
        let kind: String
        let day: Day
        let minor: Int64
    }

    func creditList(accountID: Int64, after: String, through day: Day) throws -> [Credit] {
        let account = try Row.fetchOne(db, sql: "SELECT currency, payout_tax_bp FROM account WHERE id = ?", arguments: [accountID])!
        let (currency, taxBP): (String, Int64) = (account["currency"], account["payout_tax_bp"])
        let scale = try Currencies.scale(db, currency)
        var list: [Credit] = []
        for p in try Row.fetchAll(db, sql: """
            SELECT p.instrument_id, p.kind, p.record_date, p.pay_date, p.amount_nano, i.currency
            FROM payout p JOIN instrument i ON i.id = p.instrument_id
            WHERE p.pay_date > ? AND p.pay_date <= ? AND p.cancelled_at IS NULL AND p.amount_nano IS NOT NULL
              AND p.instrument_id IN (SELECT DISTINCT x.instrument_id FROM position x
                                      JOIN holdings_snapshot s ON s.id = x.snapshot_id WHERE s.account_id = ?)
            """, arguments: [after, day.text, accountID]) {
            let quantity = try quantities(accountID: accountID, on: Day(p["record_date"]))[p["instrument_id"]] ?? 0
            guard quantity > 0 else { continue }
            let payCurrency: String = p["currency"]
            var gross = Self.minor(quantity: quantity, unitNano: p["amount_nano"], scale: try Currencies.scale(db, payCurrency))
            if (p["kind"] as String) != "principal" { gross = gross * Decimal(10_000 - taxBP) / 10_000 }
            let payDay = try Day(p["pay_date"])
            let factor = try Self.exact(rate(payCurrency, on: payDay)) / Self.exact(rate(currency, on: payDay))
            list.append(Credit(instrumentID: p["instrument_id"], kind: p["kind"], day: payDay,
                               minor: Self.round(gross * factor * pow(Decimal(10), scale - (try Currencies.scale(db, payCurrency))))))
        }
        return list
    }

    // MARK: доход «Инвестиции» (И11, И24)

    public static let investmentGroup = "Инвестиции"
    public static let classLines: [String: String] = [
        "stocks": "Акции", "bonds": "Облигации", "fx_bonds": "Валютные облигации", "fund": "Фонды",
        "money_market": "Денежный рынок", "crypto": "Крипта", "other": "Прочие активы",
    ]
    public static let investmentRemainderTitle = "Комиссии и прочее"
    static let otherLine = CategoryKey(name: investmentRemainderTitle, group: investmentGroup)
    /// Порядок строк «Инвестиций» на экране «Доходы»: по классам, а не по сумме.
    public static let investmentLineOrder = ["Акции", "Облигации", "Валютные облигации", "Фонды", "Денежный рынок",
                                             "Крипта", "Прочие активы", investmentRemainderTitle]

    /// Строки дохода «Инвестиции» за [from, to] в R, точно: сумма по месяцам (И24), каждый месяц кончается
    /// на своём последнем дне или на `to`. Счёт учитывается с первого снимка состава; раньше его доход — как был.
    func investmentIncome(from: Day, to: Day, _ r: Reporting) throws -> [CategoryKey: Decimal] {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM holdings_snapshot WHERE date <= ?)", arguments: [to.text])! else {
            return [:]
        }
        var lines: [CategoryKey: Decimal] = [:]
        var month = from.monthStart()
        while month <= to {
            let (start, end) = (Swift.max(from, month).previous, Swift.min(month.monthEnd, to))
            for a in try accounts() { try accountResult(a, after: start, through: end, r, into: &lines) }
            month = month.monthStart(1)
        }
        return lines
    }

    /// Результат бумаг счёта за (`after`, `through`] в R: переоценка (количество из снимка × Δ цены между датами
    /// снимков и концами отрезка, плюс докупленные лоты от цены покупки, по курсу конца) и зачисленные выплаты, включая возврат номинала (по курсу дня выплаты).
    /// Счёт учитывается с первого снимка состава. `nil` — у счёта на этом отрезке нет позиций.
    struct InstrumentResults {
        let start: Day
        var revaluation: [Int64: Decimal] = [:]
        /// Все зачисления, включая возврат номинала.
        var payouts: [Int64: Decimal] = [:]
        /// Только купоны и дивиденды — доход в смысле «выплаты за период».
        var income: [Int64: Decimal] = [:]
        var credits: [Credit] = []
        var heldUSDT = false
    }

    func instrumentResults(_ a: AccountRow, after: Day, through end: Day, _ r: Reporting) throws -> InstrumentResults? {
        guard let first = try String.fetchOne(db, sql: "SELECT MIN(date) FROM holdings_snapshot WHERE account_id = ?", arguments: [a.id]),
              first <= end.text else { return nil }
        let start = Swift.max(after, try Day(first))
        guard start < end else { return nil }
        var out = InstrumentResults(start: start)

        let cuts = try String.fetchAll(db, sql: """
            SELECT date FROM holdings_snapshot WHERE account_id = ? AND date > ? AND date < ? ORDER BY date
            """, arguments: [a.id, start.text, end.text]).map(Day.init)
        let points = [start] + cuts + [end]
        var native: [Int64: Decimal] = [:]
        for (t0, t1) in zip(points, points.dropFirst()) {
            for (id, quantity) in try quantities(accountID: a.id, on: t0) {
                let info = try Portfolio.instrument(db, id)
                if info.isUSDT {
                    out.heldUSDT = true
                    continue
                }
                let scale = try Currencies.scale(db, info.currency)
                native[id, default: 0] += Self.minor(quantity: quantity, unitNano: try unitPrice(instrumentID: id, on: t1), scale: scale)
                    - Self.minor(quantity: quantity, unitNano: try unitPrice(instrumentID: id, on: t0), scale: scale)
            }
        }
        // Докупка в снимке после первого: лот — от своей цены покупки (q₁·avg₁ − q₀·avg₀), а не от рынка на дату снимка.
        // Первый снимок счёта — начало учёта, там рынок. Продажа — по рынку на дату снимка: цен сделок нет.
        let bought = try String.fetchAll(db, sql: """
            SELECT date FROM holdings_snapshot WHERE account_id = ? AND date > ? AND date <= ? ORDER BY date
            """, arguments: [a.id, start.text, end.text]).map(Day.init)
        for day in bought {
            let before = try Holdings.averages(db, accountID: a.id, on: day.previous)
            for (id, now) in try Holdings.averages(db, accountID: a.id, on: day) {
                let was = before[id] ?? (quantity: 0, average: 0)
                let info = try Portfolio.instrument(db, id)
                guard now.quantity > was.quantity, !info.isUSDT else { continue }
                let scale = try Currencies.scale(db, info.currency)
                let cost = Self.minor(quantity: now.quantity, unitNano: now.average, scale: scale)
                    - Self.minor(quantity: was.quantity, unitNano: was.average, scale: scale)
                native[id, default: 0] += Self.minor(quantity: now.quantity - was.quantity,
                                                     unitNano: try unitPrice(instrumentID: id, on: day), scale: scale) - cost
            }
        }
        for (id, amount) in native { out.revaluation[id] = try exactValue(amount, try instrumentCurrency(id), on: end, r) }

        out.credits = try creditList(accountID: a.id, after: start.text, through: end)
        for c in out.credits {
            let amount = try value(c.minor, a.currency, on: c.day, r)
            out.payouts[c.instrumentID, default: 0] += amount
            if c.kind != "principal" { out.income[c.instrumentID, default: 0] += amount }
        }
        return out
    }

    /// Результат счёта с позициями = Δ стоимости − курсовой эффект − операции счёта, так что «необъяснённое» у счёта —
    /// ноль. Строки — по классам бумаг (`instrumentResults`), остаток — «Комиссии и прочее».
    func accountResult(_ a: AccountRow, after: Day, through end: Day, _ r: Reporting,
                       into lines: inout [CategoryKey: Decimal]) throws {
        guard let parts = try instrumentResults(a, after: after, through: end, r) else { return }
        if parts.revaluation.isEmpty && parts.payouts.isEmpty {
            let closing = try quantities(accountID: a.id, on: end).keys.map { try Portfolio.instrument(db, $0) }
            if (parts.heldUSDT || !closing.isEmpty) && closing.allSatisfy(\.isUSDT) { return }
        }
        let start = parts.start
        var explained = Decimal(0)
        for (id, amount) in parts.revaluation.merging(parts.payouts, uniquingKeysWith: +) {
            lines[CategoryKey(name: Self.classLines[try instrumentClass(id)]!, group: Self.investmentGroup), default: 0] += amount
            explained += amount
        }

        func worth(_ day: Day) throws -> Decimal {
            try value(balance(accountID: a.id, on: day), a.currency, on: day, r) + holdingsValue(accountID: a.id, on: day, r)
        }
        var fx = try shift(balance(accountID: a.id, on: start), a.currency, from: start, to: end, r)
        for h in try holdings(accountID: a.id, on: start) { fx += try exactShift(h.value, h.currency, from: start, to: end, r) }
        for c in parts.credits { fx += try shift(c.minor, a.currency, from: c.day, to: end, r) }
        var operations = Decimal(0)
        for op in try Row.fetchAll(db, sql: "SELECT date, amount_minor, currency FROM operation WHERE account_id = ? AND date > ? AND date <= ?",
                                   arguments: [a.id, start.text, end.text]) {
            let day = try Day(op["date"])
            operations += try value(op["amount_minor"], op["currency"], on: day, r)
            fx += try shift(op["amount_minor"], op["currency"], from: day, to: end, r)
        }
        let result = try worth(end) - worth(start) - fx - operations
        lines[Self.otherLine, default: 0] += result - explained
    }

    func instrumentCurrency(_ id: Int64) throws -> String {
        try String.fetchOne(db, sql: "SELECT currency FROM instrument WHERE id = ?", arguments: [id])!
    }

    func instrumentClass(_ id: Int64) throws -> String {
        try String.fetchOne(db, sql: "SELECT class FROM instrument WHERE id = ?", arguments: [id])!
    }

    /// `quantity` (10⁻⁸) × `unitNano` (10⁻⁹) → минорные единицы валюты с `scale` знаками, точно.
    static func minor(quantity: Int64, unitNano: Int64, scale: Int) -> Decimal {
        Decimal(quantity) * Decimal(unitNano) / pow(Decimal(10), Schema.quantityScale + Schema.priceScale - scale)
    }
}
