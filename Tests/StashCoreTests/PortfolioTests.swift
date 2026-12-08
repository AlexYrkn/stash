import Foundation
import GRDB
import Testing
@testable import StashCore

/// Вставки портфеля для тестов. Количество и цены — в обычных единицах, переводятся в 10⁻⁸ и 10⁻⁹.
extension Book {
    @discardableResult
    func instrument(_ name: String, kind: String = "share", cls: String = "stocks", currency: String = "RUB",
                    maturity: String? = nil, floating: Bool = false) throws -> Int64 {
        try vault.db.write { db in
            try db.execute(sql: """
                INSERT INTO instrument (kind, class, name, currency, source, nominal_minor, floating, maturity_date)
                VALUES (?, ?, ?, ?, 'manual', ?, ?, ?)
                """, arguments: [kind, cls, name, currency, kind == "bond" ? 100_000 : nil, floating, maturity])
            return db.lastInsertedRowID
        }
    }

    /// Снимок состава: инструмент → (количество, средняя).
    func holdings(_ account: Int64, _ date: String, _ positions: [(Int64, Decimal, Decimal)]) throws {
        try vault.db.write { db in
            try db.execute(sql: "INSERT INTO holdings_snapshot (account_id, date) VALUES (?, ?)", arguments: [account, date])
            let snapshot = db.lastInsertedRowID
            for (instrument, quantity, average) in positions {
                try db.execute(sql: "INSERT INTO position (snapshot_id, instrument_id, quantity, avg_price_nano) VALUES (?, ?, ?, ?)",
                               arguments: [snapshot, instrument, Self.scaled(quantity, 8), Self.scaled(average, 9)])
            }
        }
    }

    func price(_ instrument: Int64, _ date: String, _ price: Decimal, aci: Decimal = 0) throws {
        try run("INSERT INTO price (instrument_id, date, price_nano, aci_nano) VALUES (?, ?, ?, ?)",
                [instrument, date, Self.scaled(price, 9), Self.scaled(aci, 9)])
    }

    func payout(_ instrument: Int64, _ kind: String, record: String, pay: String, _ amount: Decimal?, cancelled: Bool = false) throws {
        try run("""
            INSERT INTO payout (instrument_id, kind, record_date, pay_date, amount_nano, fetched_at, cancelled_at)
            VALUES (?, ?, ?, ?, ?, '2026-01-01T00:00:00Z', ?)
            """, [instrument, kind, record, pay, amount.map { Self.scaled($0, 9) }, cancelled ? "2026-01-02T00:00:00Z" : nil])
    }

    static func scaled(_ value: Decimal, _ digits: Int) -> Int64 {
        NSDecimalNumber(decimal: value * pow(Decimal(10), digits)).int64Value
    }
}

@Suite struct PortfolioValuationTests {
    @Test(arguments: ["coingecko", "manual"])
    func usdtStaysInCapitalAtOneDollarWithoutPortfolioProfit(source: String) throws {
        let t = try TempStore(), b = try Book(t.store)
        let account = try b.account("Биржа", "crypto", "USD")
        try b.run("""
            INSERT INTO instrument (id, kind, class, name, ticker, currency, source, source_key)
            VALUES (1, 'crypto', 'crypto', 'Tether', 'USDT', 'USD', ?, ?)
            """, [source, source == "coingecko" ? "tether" : nil])
        try b.holdings(account, "2026-10-31", [(1, 100, Decimal(string: "0.95")!)])
        try b.price(1, "2026-10-31", Decimal(string: "0.98")!)
        try b.price(1, "2026-11-30", Decimal(string: "1.02")!)
        try b.fx("2026-10-31", 80)
        try b.fx("2026-11-30", 82)
        let end = D("2026-11-30")
        let saved = try b.vault.db.write {
            try Holdings.set($0, account: "Биржа", date: end, cash: "0",
                             file: Data(#"{"positions":[{"instrument":1,"quantity":"110"}]}"#.utf8), dryRun: false)
        }
        #expect(saved.changes.first?.quantityAfter == "110")
        #expect(saved.changes.first?.averagePriceAfter == nil)

        try b.ledger { ledger throws in
            #expect(try ledger.capital(on: end, in: "USD") == 11_000)
            #expect(try ledger.capital(on: end, in: "RUB") == 902_000)
            let capital = try ledger.capitalByClass(on: end, in: "USD")
            #expect(capital.classes.map(\.accountClass) == [Schema.stablecoinAssetClass])
            #expect(try ledger.accountsStatus(on: end, in: "USD").first?.usdt == "110")
            #expect(try ledger.decomposition(from: D("2026-11-01"), to: end, in: "RUB").months.first?.fxEffect == "200.00")
            #expect(try ledger.investmentIncome(from: D("2026-11-01"), to: end, Ledger.Reporting(ledger.db, "RUB")).isEmpty)
            #expect(try Portfolio.summary(ledger.db, group: .crypto, from: D("2026-11-01"), to: end, in: "USD").holdings.isEmpty)
            #expect(try Market.targets(ledger.db, today: end, only: nil).isEmpty)
        }
    }

    @Test func valueUsesLatestPriceWithAccruedInterest() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let share = try b.instrument("Акция"), bond = try b.instrument("ОФЗ", kind: "bond", cls: "bonds")
        try b.holdings(broker, "2026-11-10", [(share, 10, 100), (bond, 3, 950)])
        try b.price(share, "2026-11-09", Decimal(string: "101.5")!)
        try b.price(share, "2026-11-20", 120)
        try b.price(bond, "2026-11-01", Decimal(string: "980.123")!, aci: Decimal(string: "12.3456")!)
        try b.snapshot(broker, "2026-11-10", 5_000)

        try b.ledger { l throws in
            // 10 × 101.5 + 3 × (980.123 + 12.3456) = 1015 + 2977.4058 → 3992.41; + 50.00 деньгами
            #expect(try l.capital(on: D("2026-11-10"), in: "RUB") == 404_241)
            #expect(try l.capital(on: D("2026-11-25"), in: "RUB") == 422_741) // 1200 + 2977.4058 + 50
            #expect(try l.capital(on: D("2026-11-09"), in: "RUB") == 0)        // до снимка позиций нет, сверки тоже
            let asset = try l.report(from: D("2026-11-01"), to: D("2026-11-25"), in: "RUB").assets.first
            #expect(asset?.value == "4227.41")
            #expect(asset?.holdings == "4177.41")
            #expect(asset?.balance == "50.00")
        }
    }

    @Test func missingPriceIsAnError() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let share = try b.instrument("Акция")
        try b.holdings(broker, "2026-11-10", [(share, 1, 1)])
        try b.price(share, "2026-11-11", 5)
        try b.ledger { l throws in
            #expect(throws: APIError(.noPrice, "Нет цены «Акция» на 2026-11-10 или раньше")) {
                try l.capital(on: D("2026-11-10"), in: "RUB")
            }
        }
    }

    @Test func bondIsWorthNothingFromMaturity() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "bonds")
        let bond = try b.instrument("ОФЗ", kind: "bond", cls: "bonds", maturity: "2026-12-01")
        try b.holdings(broker, "2026-11-01", [(bond, 2, 1000)])
        try b.price(bond, "2026-11-01", 1000)
        try b.payout(bond, "principal", record: "2026-11-30", pay: "2026-12-01", 1000)
        try b.ledger { l throws in
            #expect(try l.capital(on: D("2026-11-30"), in: "RUB") == 200_000)
            #expect(try l.capital(on: D("2026-12-01"), in: "RUB") == 200_000) // номинал пришёл деньгами
            #expect(try l.holdingsValue(accountID: broker, on: D("2026-12-01"), Ledger.Reporting(l.db, "RUB")) == 0)
        }
    }

    @Test func creditedPayoutsGoToCashNetOfTax() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let iis = try b.account("ИИС", "stocks")
        try b.run("UPDATE account SET payout_tax_bp = 0 WHERE id = ?", [iis])
        let share = try b.instrument("Акция"), usdBond = try b.instrument("Евробонд", kind: "bond", cls: "fx_bonds", currency: "USD")
        try b.holdings(broker, "2026-06-01", [(share, 100, 10), (usdBond, 1, 1000)])
        try b.holdings(broker, "2026-07-15", [(share, 40, 10), (usdBond, 1, 1000)]) // продал 60 после реестра
        try b.holdings(iis, "2026-06-01", [(share, 10, 10)])
        for (id, p) in [(share, Decimal(10)), (usdBond, Decimal(1000))] { try b.price(id, "2026-06-01", p) }
        try b.fx("2026-06-01", 80); try b.fx("2026-07-20", 90)

        try b.payout(share, "dividend", record: "2026-07-10", pay: "2026-07-24", Decimal(string: "3.33")!)  // 100 шт. на реестре
        try b.payout(share, "dividend", record: "2026-05-10", pay: "2026-06-05", 5)                         // реестр до первого снимка
        try b.payout(share, "dividend", record: "2026-07-11", pay: "2026-07-25", 1, cancelled: true)
        try b.payout(usdBond, "coupon", record: "2026-07-19", pay: "2026-07-20", 25)                        // $25 − 13 % по 90
        try b.payout(usdBond, "coupon", record: "2027-01-19", pay: "2027-01-20", nil)                       // сумма неизвестна

        try b.ledger { l throws in
            // 100 × 3.33 × 0.87 = 289.71; 25 × 0.87 × 90 = 1957.50
            #expect(try l.balance(accountID: broker, on: D("2026-07-23")) == 195_750)
            #expect(try l.balance(accountID: broker, on: D("2026-07-31")) == 195_750 + 28_971)
            #expect(try l.balance(accountID: iis, on: D("2026-07-31")) == 3_330) // ИИС без налога
            #expect(try l.balance(accountID: broker, on: D("2027-02-01")) == 195_750 + 28_971)
        }
        // сверка денег после выплат поглощает их
        try b.snapshot(broker, "2026-07-31", 230_000)
        try b.ledger { l throws in #expect(try l.balance(accountID: broker, on: D("2026-08-01")) == 230_000) }
    }

    @Test func capitalSplitsCashAndPositionsByClassAndCurrency() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let fund = try b.instrument("Ликвидность", kind: "fund", cls: "money_market")
        let euro = try b.instrument("Евробонд", kind: "bond", cls: "fx_bonds", currency: "USD")
        try b.holdings(broker, "2026-11-01", [(fund, 1000, 1), (euro, 1, 100)])
        try b.price(fund, "2026-11-01", 2); try b.price(euro, "2026-11-01", 100)
        try b.snapshot(broker, "2026-11-01", 50_000)
        try b.fx("2026-11-01", 80)

        try b.ledger { l throws in
            let byClass = try l.capitalByClass(on: D("2026-11-01"), in: "RUB")
            #expect(byClass.total == "10500.00")
            #expect(byClass.classes.map(\.accountClass) == ["fx_bonds", "money_market", "stocks"])
            #expect(byClass.classes.map(\.value) == ["8000.00", "2000.00", "500.00"])
            let split = try l.currencySplit(on: D("2026-11-01"), in: "RUB")
            #expect(split.parts.map(\.currency) == ["USD", "RUB"])
            #expect(split.parts.map(\.value) == ["8000.00", "2500.00"])
        }
    }

    @Test func unchangedPositionsLeaveOnlyFXAndRevaluation() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let euro = try b.instrument("Евробонд", kind: "bond", cls: "fx_bonds", currency: "USD")
        try b.holdings(broker, "2026-10-01", [(euro, 1, 100)])
        try b.price(euro, "2026-10-01", 100)
        try b.fx("2026-10-01", 80); try b.fx("2026-11-30", 90)
        try b.ledger { l throws in
            let m = try l.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB").months[0]
            #expect(m.capitalStart == "8000.00")
            #expect(m.capitalEnd == "9000.00")
            #expect(m.fxEffect == "1000.00")
            #expect(m.unexplained == "0.00")
        }
    }
}

@Suite struct InvestmentIncomeTests {
    private func lines(_ l: Ledger, _ from: String, _ to: String) throws -> [String: String] {
        let report = try l.report(from: D(from), to: D(to), in: "RUB")
        return Dictionary(uniqueKeysWithValues: report.income.filter { $0.group == "Инвестиции" }.map { ($0.category, $0.amount) })
    }

    /// Брокер: 10 акций с 15.10, деньги 1000 ₽; 05.11 пополнение 500 ₽ с карты; дивиденд 5 ₽ (реестр 10.11, выплата 20.11).
    private func book(_ t: borrowing TempStore) throws -> (Book, broker: Int64, share: Int64) {
        let b = try Book(t.store)
        let bank = try b.account("Карта"), broker = try b.account("Брокер", "stocks")
        let share = try b.instrument("Акция")
        try b.snapshot(bank, "2026-10-15", 100_000)
        try b.snapshot(broker, "2026-10-15", 100_000)
        try b.holdings(broker, "2026-10-15", [(share, 10, 100)])
        try b.price(share, "2026-10-15", 100)
        try b.price(share, "2026-11-30", 120)
        try b.run("INSERT INTO operation (date, amount_minor, currency, account_id, kind, link_id) VALUES ('2026-11-05', -50000, 'RUB', ?, 'transfer', 1), ('2026-11-05', 50000, 'RUB', ?, 'transfer', 1)", [bank, broker])
        try b.payout(share, "dividend", record: "2026-11-10", pay: "2026-11-20", 5)
        return (b, broker, share)
    }

    @Test func resultIsRevaluationPlusPayoutsAndExplainsCapital() throws {
        let t = try TempStore()
        let (b, _, _) = try book(t)
        try b.ledger { l throws in
            // 10 × (120 − 100) + 10 × 5 × 0.87
            #expect(try lines(l, "2026-11-01", "2026-11-30") == ["Акции": "243.50", "Комиссии и прочее": "0.00"])
            let m = try l.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB").months[0]
            #expect(m.savings == "243.50")
            #expect(m.unexplained == "0.00")
            // до первого снимка счёт дохода «Инвестиции» не даёт
            #expect(try lines(l, "2026-10-01", "2026-10-14").isEmpty)
        }
    }

    @Test func purchaseMidMonthSplitsRevaluationAndLeavesCommissionInOther() throws {
        let t = try TempStore()
        let (b, broker, share) = try book(t)
        // 15.11 докупил 5 по 110 с комиссией 1 ₽: деньги 1000 + 500 − 550 − 1 = 949
        try b.price(share, "2026-11-15", 110)
        try b.holdings(broker, "2026-11-15", [(share, 15, Decimal(string: "103.333333333")!)])
        try b.snapshot(broker, "2026-11-15", 94_900)
        try b.ledger { l throws in
            // 10 × (110 − 100) + 15 × (120 − 110) + 43.50 = 293.50; результат счёта 292.50
            #expect(try lines(l, "2026-11-01", "2026-11-30") == ["Акции": "293.50", "Комиссии и прочее": "-1.00"])
            #expect(try l.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB").months[0].unexplained == "0.00")
        }
    }

    @Test func purchaseAfterFirstSnapshotCountsFromItsOwnPrice() throws {
        let t = try TempStore()
        let (b, broker, share) = try book(t)
        // 15.11 докупил 5 по 104 при рынке 110, комиссия 1 ₽: деньги 1000 + 500 − 520 − 1 = 979
        try b.price(share, "2026-11-15", 110)
        try b.holdings(broker, "2026-11-15", [(share, 15, Decimal(string: "101.333333333")!)])
        try b.snapshot(broker, "2026-11-15", 97_900)
        try b.ledger { l throws in
            // 293.50 как при покупке по рынку + лот 5 × (110 − 104) = 30
            #expect(try lines(l, "2026-11-01", "2026-11-30") == ["Акции": "323.50", "Комиссии и прочее": "-1.00"])
            #expect(try l.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB").months[0].unexplained == "0.00")
        }
    }

    @Test func periodResultIsSumOfMonths() throws {
        let t = try TempStore()
        let (b, _, share) = try book(t)
        try b.price(share, "2026-12-31", 90)
        try b.ledger { l throws in
            #expect(try lines(l, "2026-12-01", "2026-12-31") == ["Акции": "-300.00", "Комиссии и прочее": "0.00"])
            #expect(try lines(l, "2026-11-01", "2026-12-31") == ["Акции": "-56.50", "Комиссии и прочее": "0.00"])
        }
    }

    @Test func foreignBondRevaluesAtMonthEndRateAndFXIsSeparate() throws {
        let t = try TempStore(), b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks")
        let euro = try b.instrument("Евробонд", kind: "bond", cls: "fx_bonds", currency: "USD")
        try b.holdings(broker, "2026-10-01", [(euro, 1, 100)])
        try b.price(euro, "2026-10-01", 100); try b.price(euro, "2026-11-30", 105)
        try b.fx("2026-10-01", 80); try b.fx("2026-11-30", 90)
        try b.ledger { l throws in
            #expect(try lines(l, "2026-11-01", "2026-11-30") == ["Валютные облигации": "450.00", "Комиссии и прочее": "0.00"])
            let m = try l.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB").months[0]
            #expect([m.capitalStart, m.capitalEnd, m.fxEffect, m.savings, m.unexplained] == ["8000.00", "9450.00", "1000.00", "450.00", "0.00"])
        }
    }
}

@Suite struct PortfolioSummaryTests {
    /// Брокер (налог 13 %): 10 акций по 100 и 2 флоатера по 990; ИИС (без налога): 5 акций по 130; биржа: 0,5 BTC по $40 000.
    private func book(_ t: borrowing TempStore) throws -> Book {
        let b = try Book(t.store)
        let broker = try b.account("Брокер", "stocks"), iis = try b.account("ИИС", "stocks"), exchange = try b.account("Биржа", "crypto", "USD")
        try b.run("UPDATE account SET payout_tax_bp = 0 WHERE id = ?", [iis])
        let share = try b.instrument("Акция"), floater = try b.instrument("ОФЗ ПК", kind: "bond", cls: "bonds", floating: true)
        let btc = try b.instrument("Bitcoin", kind: "crypto", cls: "crypto", currency: "USD")
        try b.holdings(broker, "2026-10-15", [(share, 10, 100), (floater, 2, 990)])
        try b.holdings(iis, "2026-10-15", [(share, 5, 130)])
        try b.holdings(exchange, "2026-10-15", [(btc, Decimal(string: "0.5")!, 40_000)])
        try b.price(share, "2026-10-15", 100); try b.price(share, "2026-11-30", 120)
        try b.price(floater, "2026-10-15", 995, aci: 5); try b.price(floater, "2026-11-30", 1000, aci: 10)
        try b.price(btc, "2026-10-15", 40_000); try b.price(btc, "2026-11-30", 50_000)
        try b.fx("2026-10-15", 80); try b.fx("2026-11-30", 90)
        try b.payout(floater, "coupon", record: "2026-11-19", pay: "2026-11-20", 40)
        try b.payout(floater, "coupon", record: "2027-01-19", pay: "2027-01-20", nil)
        try b.payout(share, "dividend", record: "2026-12-10", pay: "2026-12-24", 5)
        try b.payout(share, "dividend", record: "2026-12-11", pay: "2026-12-25", 7, cancelled: true)
        return b
    }

    @Test func securitiesAreMergedAcrossAccounts() throws {
        let t = try TempStore(), b = try book(t)
        let s = try b.vault.db.read { try Portfolio.summary($0, group: .securities, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB") }
        #expect([s.value, s.invested, s.profit, s.periodProfit, s.periodResult, s.periodPayouts] == ["3820.00", "3630.00", "190.00", "320.00", "389.60", "69.60"])
        #expect(s.holdings.map(\.name) == ["ОФЗ ПК", "Акция"])
        let bond = s.holdings[0], share = s.holdings[1]
        // 2 × (1010 − 1000) + 2 × 40 × 0.87
        #expect([bond.price, bond.value, bond.invested, bond.profit, bond.periodResult, bond.periodPayouts, bond.share]
                == ["1010", "2020.00", "1980.00", "40.00", "89.60", "69.60", "52.9"])
        // средняя (10 × 100 + 5 × 130) ÷ 15 = 110
        #expect([share.quantity, share.averagePrice, share.value, share.invested, share.profit, share.periodResult]
                == ["15", "110", "1800.00", "1650.00", "150.00", "300.00"])
        #expect(share.parts == [.init(account: "Брокер", quantity: "10", averagePrice: "100", value: "1200.00"),
                                .init(account: "ИИС", quantity: "5", averagePrice: "130", value: "600.00")])
    }

    @Test func soldWithinPeriodStaysInTotals() throws {
        let t = try TempStore(), b = try book(t)
        // 25.11 флоатер продан после купона 20.11: в списке его нет, в итогах периода — есть
        let id = { (sql: String) in try b.vault.db.read { try Int64.fetchOne($0, sql: sql)! } }
        let broker = try id("SELECT id FROM account WHERE name = 'Брокер'")
        let share = try id("SELECT id FROM instrument WHERE name = 'Акция'"), floater = try id("SELECT id FROM instrument WHERE name = 'ОФЗ ПК'")
        try b.holdings(broker, "2026-11-25", [(share, 10, 100)])
        try b.price(floater, "2026-11-25", 1003, aci: 9)
        let s = try b.vault.db.read { try Portfolio.summary($0, group: .securities, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB") }
        #expect(s.holdings.map(\.name) == ["Акция"])
        // акции 300 + флоатер 2 × (1012 − 1000) = 24; купон 2 × 40 × 0.87 = 69.60
        #expect([s.periodProfit, s.periodPayouts, s.periodResult] == ["324.00", "69.60", "393.60"])
        #expect(s.holdings[0].periodResult == "300.00")
    }

    @Test func oneAccountCashNominalAndAci() throws {
        let t = try TempStore(), b = try book(t)
        let (all, iis) = try b.vault.db.read {
            (try Portfolio.summary($0, group: .securities, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB"),
             try Portfolio.summary($0, group: .securities, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB", account: "ИИС"))
        }
        #expect(all.accounts == ["Брокер", "ИИС"]) // биржа — только крипта
        #expect(all.cash == "69.60") // зачисленный купон на брокерском, денег при снимках не было
        #expect([all.holdings[0].nominal, all.holdings[0].aci] == ["1000.00", "10"])
        #expect(all.holdings[1].aci == nil)
        #expect([iis.account, iis.value, iis.cash, iis.periodResult] == ["ИИС", "600.00", "0.00", "100.00"])
        #expect(iis.holdings.map { $0.parts.map(\.account) } == [["ИИС"]])
        #expect(throws: APIError.self) { try b.vault.db.read { try Portfolio.summary($0, group: .securities, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB", account: "Нет") } }
    }

    @Test func cryptoIsSeparateAndInUSDPrices() throws {
        let t = try TempStore(), b = try book(t)
        let s = try b.vault.db.read { try Portfolio.summary($0, group: .crypto, from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB") }
        #expect(s.holdings.map(\.name) == ["Bitcoin"])
        #expect([s.value, s.invested, s.profit, s.periodProfit, s.periodResult] == ["2250000.00", "1800000.00", "450000.00", "450000.00", "450000.00"])
        #expect([s.holdings[0].quantity, s.holdings[0].price] == ["0.5", "50000"])
    }

    @Test func payoutsListCreditedScheduledAndFloaterEstimate() throws {
        let t = try TempStore(), b = try book(t)
        let lines = try b.vault.db.read { try Portfolio.payouts($0, from: D("2026-11-01"), to: D("2027-01-31"), today: D("2026-12-07"), in: "RUB") }
        #expect(lines.map(\.status) == [.credited, .scheduled, .estimate])
        #expect(lines.map(\.payDate.text) == ["2026-11-20", "2026-12-24", "2027-01-20"])
        // реестр 10.12 ещё впереди — количество на сегодня по обоим счетам: 10 × 5 × 0.87 + 5 × 5
        #expect(lines.map(\.quantity) == ["2", "15", "2"])
        #expect(lines.map(\.perUnit) == ["40", "5", "40"])
        #expect(lines.map(\.amount) == ["69.60", "68.50", "69.60"])
    }

    @Test func forecastCountsPortfolioPayoutsAsIncome() throws {
        let t = try TempStore(), b = try book(t)
        let months = try b.vault.db.read { try Forecast.months($0, today: D("2026-12-07"), in: "RUB", count: 2) }
        #expect(months.map { $0.payouts.map(\.kind) } == [["dividend"], ["coupon"]])
        #expect(months.map(\.incomeTotal) == ["68.50", "69.60"])
    }
}
