import Foundation
import GRDB

// Сводка портфеля для экранов «Бумаги» и «Крипта» и для агента (И21, И22, И24, И25). Суммы в валюте отчёта —
// десятичные строки, округлены при показе; количество и цены за единицу — в валюте инструмента, без лишних нулей.

/// Бумага или монета, сведённая по всем счетам.
public struct PortfolioHolding: Codable, Sendable, Equatable {
    public struct Part: Codable, Sendable, Equatable {
        public var account: String
        public var quantity: String
        public var averagePrice: String
        public var value: String
    }

    public var instrumentId: Int64
    public var name: String
    public var ticker: String?
    public var kind: String
    public var assetClass: String
    public var currency: String
    public var quantity: String
    /// Средневзвешенная по счетам: Σ(количество × средняя) ÷ Σ количество (И21), в валюте инструмента.
    public var averagePrice: String
    /// Цена единицы с НКД на дату, в валюте инструмента.
    public var price: String
    /// НКД в цене (облигации), в валюте инструмента.
    public var aci: String?
    /// Номинал облигации — для цены в % номинала.
    public var nominal: String?
    public var value: String
    /// Количество × средняя по курсу на дату.
    public var invested: String
    /// Прибыль с покупки: `value − invested`.
    public var profit: String
    /// Доля в стоимости группы, %.
    public var share: String?
    /// Результат за период: переоценка + выплаты (И24); выплаты за период отдельно.
    public var periodResult: String
    public var periodPayouts: String
    public var parts: [Part]

    enum CodingKeys: String, CodingKey {
        case instrumentId, name, ticker, kind, currency, quantity, averagePrice, price, aci, nominal, value, invested, profit, share
        case periodResult, periodPayouts, parts
        case assetClass = "class"
    }
}

public struct PortfolioSummary: Codable, Sendable, Equatable {
    public var group: Portfolio.Group
    public var from: Day
    public var to: Day
    public var currency: String
    /// Счёт, если сводка по одному счёту.
    public var account: String?
    /// Счета, на которых есть бумаги группы на `to`.
    public var accounts: [String]
    public var value: String
    /// Деньги на этих счетах (сверка + операции + зачисленные выплаты), в валюте отчёта.
    public var cash: String
    public var invested: String
    public var profit: String
    /// Прибыль за период по всем бумагам группы, включая проданные к `to`: переоценка открытых позиций, докупленные лоты
    /// от цены покупки, движение цены проданных до продажи; возврат номинала — тоже сюда. `periodResult − periodPayouts`.
    public var periodProfit: String
    /// Итог периода: прибыль + купоны и дивиденды, по всем бумагам группы, включая проданные к `to`.
    public var periodResult: String
    public var periodPayouts: String
    public var holdings: [PortfolioHolding]
}

/// Выплата по бумагам в портфеле: зачисленная или будущая.
public struct PayoutLine: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Дата выплаты прошла, сумма зачислена (И25).
        case credited
        /// Сумма известна: фиксированный купон, текущий купон флоатера, объявленный дивиденд (И26).
        case scheduled
        /// Будущий купон флоатера — по последнему известному, ≈ (И13).
        case estimate
        /// Сумма не определена.
        case unknown
    }

    public var instrumentId: Int64
    public var name: String
    public var kind: String
    public var recordDate: Day
    public var payDate: Day
    /// На единицу в валюте инструмента; у `estimate` — оценка.
    public var perUnit: String?
    public var instrumentCurrency: String
    public var quantity: String
    /// Счета, на которых бумага есть на дату количества.
    public var accounts: [String]
    /// На руки в валюте отчёта: зачисленные — по курсу дня выплаты, будущие — по курсу на сегодня.
    public var amount: String?
    public var status: Status
}

public enum Portfolio {
    public enum Group: String, Codable, Sendable {
        case securities, crypto

        func contains(kind: String) -> Bool { (kind == "crypto") == (self == .crypto) }
        func contains(_ instrument: InstrumentInfo) -> Bool { !instrument.isUSDT && contains(kind: instrument.kind) }
    }

    /// Экран для счёта с позициями на указанную дату. У смешанного счёта открываем «Бумаги».
    public static func accountGroups(_ db: Database, on day: Day) throws -> [String: Group] {
        let ledger = Ledger(db)
        var groups: [String: Group] = [:]
        for account in try ledger.accounts() {
            let instruments = try ledger.quantities(accountID: account.id, on: day).keys.map { try instrument(db, $0) }
            if instruments.contains(where: Group.securities.contains) { groups[account.name] = .securities }
            else if instruments.contains(where: Group.crypto.contains) { groups[account.name] = .crypto }
        }
        return groups
    }

    /// Позиции на `to` и результат за [from, to]; `account` — только этот счёт.
    public static func summary(_ db: Database, group: Group, from: Day, to: Day, in currency: String, account: String? = nil) throws -> PortfolioSummary {
        let l = Ledger(db), r = try Ledger.Reporting(db, currency)
        try l.checkRange(from, to)
        let format = { (exact: Decimal) in Money.format(Ledger.round(exact), scale: r.scale) }

        struct Acc {
            var quantity: Int64 = 0, cost = Decimal(0), value = Decimal(0), unit: Int64 = 0
            var parts: [PortfolioHolding.Part] = []
            var result = Decimal(0), payouts = Decimal(0)
        }
        var acc: [Int64: Acc] = [:], held: [String] = [], cash = Decimal(0)
        let accounts = try l.accounts()
        if let account, !accounts.contains(where: { $0.name == account }) { throw APIError(.notFound, "Нет счёта «\(account)»") }
        let chosen = accounts.filter { account == nil || $0.name == account }
        for a in accounts {
            let ids = try l.quantities(accountID: a.id, on: to).keys
            guard try ids.contains(where: { try group.contains(instrument(db, $0)) }) else { continue }
            held.append(a.name)
            guard chosen.contains(where: { $0.id == a.id }) else { continue }
            cash += try l.value(try l.balance(accountID: a.id, on: to), a.currency, on: to, r)
        }
        for a in chosen {
            for (id, quantity) in try l.quantities(accountID: a.id, on: to).sorted(by: { $0.key < $1.key }) {
                let info = try instrument(db, id)
                guard group.contains(info) else { continue }
                let average: Int64 = try Int64.fetchOne(db, sql: """
                    SELECT p.avg_price_nano FROM position p JOIN holdings_snapshot s ON s.id = p.snapshot_id
                    WHERE s.account_id = ? AND p.instrument_id = ? AND s.date <= ? ORDER BY s.date DESC LIMIT 1
                    """, arguments: [a.id, id, to.text])!
                let unit = try l.unitPrice(instrumentID: id, on: to), scale = try Currencies.scale(db, info.currency)
                let value = try l.exactValue(Ledger.minor(quantity: quantity, unitNano: unit, scale: scale), info.currency, on: to, r)
                acc[id, default: Acc()].quantity += quantity
                acc[id]!.cost += Decimal(quantity) * Decimal(average)
                acc[id]!.value += value
                acc[id]!.unit = unit
                acc[id]!.parts.append(.init(account: a.name, quantity: text(quantity, Schema.quantityScale),
                                            averagePrice: text(average, Schema.priceScale), value: format(value)))
            }
        }
        // результат за период — по месяцам, как доход «Инвестиции» (И24); проданные к `to` в список не попадают, в итоги — да
        var period = (result: Decimal(0), payouts: Decimal(0))
        var month = from.monthStart()
        while month <= to {
            let (start, end) = (Swift.max(from, month).previous, Swift.min(month.monthEnd, to))
            for a in chosen {
                guard let parts = try l.instrumentResults(a, after: start, through: end, r) else { continue }
                for (id, amount) in parts.revaluation.merging(parts.payouts, uniquingKeysWith: +) {
                    guard try group.contains(instrument(db, id)) else { continue }
                    period.result += amount
                    acc[id]?.result += amount
                }
                for (id, amount) in parts.income {
                    guard try group.contains(instrument(db, id)) else { continue }
                    period.payouts += amount
                    acc[id]?.payouts += amount
                }
            }
            month = month.monthStart(1)
        }

        let total = acc.values.reduce(Decimal(0)) { $0 + $1.value }
        var holdings: [PortfolioHolding] = []
        var investedTotal = Decimal(0)
        for (id, x) in acc {
            let info = try instrument(db, id), scale = try Currencies.scale(db, info.currency)
            let averageNano = Ledger.round(x.cost / Decimal(x.quantity))
            let aci = try Int64.fetchOne(db, sql: "SELECT aci_nano FROM price WHERE instrument_id = ? AND date <= ? ORDER BY date DESC LIMIT 1",
                                         arguments: [id, to.text])
            let nominal = try Int64.fetchOne(db, sql: "SELECT nominal_minor FROM instrument WHERE id = ?", arguments: [id])
            let invested = try l.exactValue(Ledger.minor(quantity: x.quantity, unitNano: averageNano, scale: scale), info.currency, on: to, r)
            investedTotal += invested
            holdings.append(PortfolioHolding(
                instrumentId: id, name: info.name, ticker: info.ticker, kind: info.kind, assetClass: info.cls, currency: info.currency,
                quantity: text(x.quantity, Schema.quantityScale), averagePrice: text(averageNano, Schema.priceScale),
                price: text(x.unit, Schema.priceScale),
                aci: info.kind == "bond" ? aci.map { text(x.unit == 0 ? 0 : $0, Schema.priceScale) } : nil,
                nominal: nominal.map { Money.format($0, scale: scale) }, value: format(x.value), invested: format(invested),
                profit: format(x.value - invested), share: total == 0 ? nil : l.percent(x.value, of: total),
                periodResult: format(x.result), periodPayouts: format(x.payouts), parts: x.parts))
        }
        holdings.sort { (Decimal(string: $0.value)!, $1.name) > (Decimal(string: $1.value)!, $0.name) }
        return PortfolioSummary(group: group, from: from, to: to, currency: currency, account: account, accounts: held,
                                value: format(total), cash: format(cash), invested: format(investedTotal),
                                profit: format(total - investedTotal), periodProfit: format(period.result - period.payouts),
                                periodResult: format(period.result), periodPayouts: format(period.payouts), holdings: holdings)
    }

    /// Купоны, дивиденды и возвраты номинала с датой выплаты в [from, to] по бумагам, которые есть или были в снимках.
    /// Количество — на дату реестра, а для будущего реестра — на `today`; суммы на руки — с налогом каждого счёта.
    /// Отменённые не показываются; выплата, по которой ни на одном счёте нет бумаг, — тоже.
    public static func payouts(_ db: Database, from: Day, to: Day, today: Day, in currency: String) throws -> [PayoutLine] {
        let l = Ledger(db), r = try Ledger.Reporting(db, currency)
        try l.checkRange(from, to)
        var lines: [PayoutLine] = []
        for p in try Row.fetchAll(db, sql: """
            SELECT p.id, p.instrument_id, p.kind, p.record_date, p.pay_date, p.amount_nano, i.name, i.currency, i.floating
            FROM payout p JOIN instrument i ON i.id = p.instrument_id
            WHERE p.pay_date >= ? AND p.pay_date <= ? AND p.cancelled_at IS NULL
              AND p.instrument_id IN (SELECT instrument_id FROM position)
            ORDER BY p.pay_date, i.name, p.kind
            """, arguments: [from.text, to.text]) {
            let id: Int64 = p["instrument_id"], kind: String = p["kind"], payDay = try Day(p["pay_date"]), record = try Day(p["record_date"])
            let instrumentCurrency: String = p["currency"]
            var perUnit: Int64? = p["amount_nano"]
            let status: PayoutLine.Status
            if perUnit != nil { status = payDay <= today ? .credited : .scheduled }
            else if (p["floating"] as Bool) && kind == "coupon" {
                perUnit = try Int64.fetchOne(db, sql: """
                    SELECT amount_nano FROM payout WHERE instrument_id = ? AND kind = 'coupon' AND amount_nano IS NOT NULL
                      AND record_date < ? AND cancelled_at IS NULL ORDER BY record_date DESC LIMIT 1
                    """, arguments: [id, record.text])
                status = perUnit == nil ? .unknown : .estimate
            } else { status = .unknown }

            var quantity: Int64 = 0, amount = Decimal(0), accounts: [String] = []
            for a in try l.accounts() {
                let q = try l.quantities(accountID: a.id, on: Swift.min(record, today))[id] ?? 0
                guard q > 0 else { continue }
                quantity += q
                accounts.append(a.name)
                guard let unit = perUnit else { continue }
                let tax: Int64 = kind == "principal" ? 0 : try Int64.fetchOne(db, sql: "SELECT payout_tax_bp FROM account WHERE id = ?", arguments: [a.id])!
                let gross = Ledger.minor(quantity: q, unitNano: unit, scale: try Currencies.scale(db, instrumentCurrency))
                amount += try l.exactValue(gross * Decimal(10_000 - tax) / 10_000, instrumentCurrency, on: Swift.min(payDay, today), r)
            }
            guard quantity > 0 else { continue }
            lines.append(PayoutLine(
                instrumentId: id, name: p["name"], kind: kind, recordDate: record, payDate: payDay,
                perUnit: perUnit.map { text($0, Schema.priceScale) }, instrumentCurrency: instrumentCurrency,
                quantity: text(quantity, Schema.quantityScale), accounts: accounts,
                amount: perUnit == nil ? nil : Money.format(Ledger.round(amount), scale: r.scale), status: status))
        }
        return lines
    }

    // MARK: внутреннее

    struct InstrumentInfo {
        let name: String, ticker: String?, kind: String, cls: String, currency: String
        let maturity: String?
        let isUSDT: Bool
    }

    static func instrument(_ db: Database, _ id: Int64) throws -> InstrumentInfo {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT name, ticker, kind, class, currency, maturity_date, source, source_key FROM instrument WHERE id = ?
            """, arguments: [id]) else { throw APIError(.notFound, "Нет инструмента \(id)") }
        return InstrumentInfo(name: row["name"], ticker: row["ticker"], kind: row["kind"], cls: row["class"], currency: row["currency"],
                              maturity: row["maturity_date"], isUSDT: USDT.matches(row))
    }

    /// Целое в 10⁻ˢᶜᵃˡᵉ → десятичная строка без хвостовых нулей: `150000000` при 8 → `"1.5"`.
    static func text(_ value: Int64, _ scale: Int) -> String {
        var s = Money.format(value, scale: scale)
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}
