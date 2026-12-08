import Foundation
import GRDB
import Testing
@testable import StashCore

@Suite struct ReportTests {
    static let nov = (from: D("2026-11-01"), to: D("2026-11-30"))

    func report(_ b: Book, _ from: Day = nov.from, _ to: Day = nov.to, currency: String = "RUB") throws -> Report {
        try b.ledger { try $0.report(from: from, to: to, in: currency) }
    }

    @Test func transfersAreNotIncomeOrExpense() throws {
        let t = try TempStore(), b = try Book(t.store)
        let (a, c) = (try b.account("Карта"), try b.account("Вклад"))
        let food = try b.category("Еда", "expense")
        try b.op("2026-11-05", -10_000, account: a, category: food, kind: "expense")
        try b.op("2026-11-06", -50_000, account: a, kind: "transfer")
        try b.op("2026-11-06", 50_000, account: c, kind: "transfer")
        let r = try report(b)
        #expect(r.expensesTotal == "100.00")
        #expect(r.incomeTotal == "0.00")
        #expect(r.income.isEmpty)
    }

    @Test func refundReducesItsCategory() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let food = try b.category("Еда", "expense", group: "Жизнь")
        let fun = try b.category("Кино", "expense", group: "Отдых")
        try b.op("2026-11-05", -10_000, account: a, category: food, kind: "expense")
        try b.op("2026-11-07", 3_000, account: a, category: food, kind: "refund")
        try b.op("2026-11-08", -2_000, account: a, category: fun, kind: "expense")
        let r = try report(b)
        #expect(r.expenses == [.init(category: "Еда", group: "Жизнь", amount: "70.00"),
                               .init(category: "Кино", group: "Отдых", amount: "20.00")])
        #expect(r.expensesTotal == "90.00")
    }

    @Test func periodRangeIsInclusiveOnBothEnds() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let pay = try b.category("Зарплата", "income")
        for day in ["2026-10-31", "2026-11-01", "2026-11-30", "2026-12-01"] {
            try b.op(day, 100_000, account: a, category: pay, kind: "income")
        }
        #expect(try report(b).incomeTotal == "2000.00")
    }

    @Test func periodEntryCountsByToDate() throws {
        let t = try TempStore(), b = try Book(t.store)
        let rent = try b.category("Квартира", "expense")
        try b.period(from: "2026-10-24", to: "2026-11-23", category: rent, 4_500_000)
        #expect(try report(b).expensesTotal == "45000.00")
        #expect(try report(b).monthPrecision)
        #expect(try report(b, D("2026-10-01"), D("2026-10-31")).expensesTotal == "0.00")   // from внутри, to — нет
        #expect(try report(b, D("2026-11-23"), D("2026-11-23")).expensesTotal == "45000.00")
        #expect(try report(b, D("2026-11-24"), D("2026-11-30")).monthPrecision == false)
    }

    @Test func noPeriodEntryMeansNoMonthPrecision() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.op("2026-11-05", 100, account: a, category: try b.category("Зарплата", "income"), kind: "income")
        #expect(try report(b).monthPrecision == false)
    }

    @Test func operationsConvertAtOwnDate() throws {
        let t = try TempStore(), b = try Book(t.store)
        let usd = try b.account("Валюта", "cash", "USD")
        let food = try b.category("Еда", "expense")
        try b.fx("2026-11-01", 80)
        try b.fx("2026-11-20", 90)
        try b.op("2026-11-10", -1_000, "USD", account: usd, category: food, kind: "expense")   // $10 по 80
        try b.op("2026-11-25", -1_000, "USD", account: usd, category: food, kind: "expense")   // $10 по 90
        #expect(try report(b).expensesTotal == "1700.00")
        #expect(try report(b, currency: "USD").expensesTotal == "20.00")
    }

    @Test func sumsExactlyThenRounds() throws {
        let t = try TempStore(), b = try Book(t.store)
        let usd = try b.account("Валюта", "cash", "USD")
        let food = try b.category("Еда", "expense")
        try b.fx("2026-11-01", 79.5)
        for day in 10...12 { try b.op("2026-11-\(day)", -1, "USD", account: usd, category: food, kind: "expense") }
        // 0,01 $ × 79,5 = 0,795 ₽ каждая; сумма точно 2,385 → 2,39 (как в таблице: округление только при показе)
        #expect(try report(b).expensesTotal == "2.39")
        #expect(try report(b).expenses.map(\.amount) == ["2.39"])
    }

    @Test func savingsRateAndNilWithoutIncome() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let pay = try b.category("Зарплата", "income"), food = try b.category("Еда", "expense")
        try b.op("2026-11-05", -30_000, account: a, category: food, kind: "expense")
        var r = try report(b)
        #expect(r.savingsRate == nil)
        #expect(r.net == "-300.00")
        try b.op("2026-11-06", 100_000, account: a, category: pay, kind: "income")
        r = try report(b)
        #expect(r.net == "700.00")
        #expect(r.savingsRate == "70.0")
    }

    @Test func assetsListHidesZeroArchivedButCapitalKeepsBalance() throws {
        let t = try TempStore(), b = try Book(t.store)
        let live = try b.account("Карта")
        let closed = try b.account("Закрытая", archived: true)
        let leftover = try b.account("Остаток", archived: true)
        try b.snapshot(live, "2026-11-30", 100_000)
        try b.snapshot(closed, "2026-11-30", 0)
        try b.snapshot(leftover, "2026-11-30", 5_000)
        let r = try report(b)
        #expect(r.assets.map(\.account) == ["Карта", "Остаток"])
        #expect(r.assetsTotal == "1050.00")
        #expect(r.usdShare == "0.0")
    }

    @Test func emptyVaultReport() throws {
        let t = try TempStore(), b = try Book(t.store)
        let r = try report(b)
        #expect(r.assets.isEmpty && r.assetsTotal == "0.00" && r.usdShare == nil && r.savingsRate == nil)
    }

    @Test func uncategorizedOperationIsNotLost() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.op("2026-11-05", -10_000, account: a, kind: "expense")
        let r = try report(b)
        #expect(r.expenses == [.init(category: "Без категории", group: "Без категории", amount: "100.00")])
    }

    @Test func jsonUsesSnakeCaseStringsAndExplicitNull() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.snapshot(a, "2026-11-30", 123_450)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(try report(b))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["assets_total"] as? String == "1234.50")
        #expect(json["month_precision"] as? Bool == false)
        #expect(json["from"] as? String == "2026-11-01")
        #expect(json["savings_rate"] is NSNull)
        let asset = try #require((json["assets"] as? [[String: Any]])?.first)
        #expect(asset["class"] as? String == "bank")
        #expect(asset["balance"] as? String == "1234.50")
    }

    /// Пример «лист»: снимки на конец периода, помесячные доходы и расходы в ₽ и $, курс на `to_date`. Считано вручную.
    @Test func sheetExample() throws {
        let t = try TempStore(), b = try Book(t.store)
        let card = try b.account("Карта", "bank", "RUB")
        let deposit = try b.account("Вклад", "deposit", "RUB")
        let cash = try b.account("Валюта", "cash", "USD")
        let stocks = try b.account("Акции", "stocks", "USD")
        for (a, minor) in [(card, 15_000_000), (deposit, 30_000_000), (cash, 200_000), (stocks, 150_050)] as [(Int64, Int64)] {
            try b.snapshot(a, "2026-11-30", minor)
        }
        try b.fx("2026-11-23", 81)   // курс предыдущего листа не должен влиять
        try b.fx("2026-11-30", 79.5)

        let salary = try b.category("Зарплата", "income", group: "Работа")
        let dividends = try b.category("Дивиденды", "income", group: "Инвестиции")
        let rent = try b.category("Квартира", "expense", group: "Жильё")
        let food = try b.category("Еда", "expense", group: "Жизнь")
        try b.period(from: "2026-11-01", to: "2026-11-30", category: salary, 20_000_000)          // 200 000,00 ₽
        try b.period(from: "2026-11-01", to: "2026-11-30", category: dividends, 10_025, "USD")    // 100,25 $
        try b.period(from: "2026-11-01", to: "2026-11-30", category: rent, 4_500_000)             // 45 000,00 ₽
        try b.period(from: "2026-11-01", to: "2026-11-30", category: food, 35_040, "USD")         // 350,40 $

        // ₽: активы 150 000 + 300 000 + 2000 × 79,5 + 1500,50 × 79,5 = 728 289,75
        //    доход 200 000 + 100,25 × 79,5 (7 969,875 → 7 969,88) = 207 969,88
        //    расход 45 000 + 350,40 × 79,5 = 72 856,80; прибыль 135 113,08
        let rub = try report(b)
        #expect(rub.assets.map(\.value) == ["150000.00", "300000.00", "159000.00", "119289.75"])
        #expect(rub.assets.map(\.balance) == ["150000.00", "300000.00", "2000.00", "1500.50"])
        #expect(rub.assetsTotal == "728289.75")
        #expect(rub.usdShare == "38.2")
        #expect(rub.income == [.init(category: "Дивиденды", group: "Инвестиции", amount: "7969.88"),
                               .init(category: "Зарплата", group: "Работа", amount: "200000.00")])
        #expect(rub.incomeTotal == "207969.88")
        #expect(rub.expenses == [.init(category: "Квартира", group: "Жильё", amount: "45000.00"),
                                 .init(category: "Еда", group: "Жизнь", amount: "27856.80")].sorted { ($0.group, $0.category) < ($1.group, $1.category) })
        #expect(rub.expensesTotal == "72856.80")
        #expect(rub.net == "135113.08")
        #expect(rub.savingsRate == "65.0")
        #expect(rub.monthPrecision)

        // $: активы 1886,792… + 3773,584… + 2000 + 1500,50 = 9160,877… → 9160,88 (строки округлены для показа, итог — от точной суммы)
        //    доход 2515,723… + 100,25 = 2615,97; расход 566,037… + 350,40 = 916,44; прибыль 1699,535… → 1699,54
        let usd = try report(b, currency: "USD")
        #expect(usd.assets.map(\.value) == ["1886.79", "3773.58", "2000.00", "1500.50"])
        #expect(usd.assetsTotal == "9160.88")
        #expect(usd.usdShare == "38.2")
        #expect(usd.incomeTotal == "2615.97")
        #expect(usd.expensesTotal == "916.44")
        #expect(usd.net == "1699.54")
        #expect(usd.savingsRate == "65.0")
    }

    // MARK: разбор капитала

    /// Ноябрь: ₽-доход 11-10 (курс 85), $-трата 11-15 (курс 90), курс на 10-31 — 80, на 11-30 — 100.
    func decompositionBook(_ store: VaultStore) throws -> Book {
        let b = try Book(store)
        let (rub, usd) = (try b.account("Карта"), try b.account("Валюта", "cash", "USD"))
        let (pay, food) = (try b.category("Зарплата", "income"), try b.category("Еда", "expense"))
        try b.fx("2026-10-31", 80); try b.fx("2026-11-10", 85); try b.fx("2026-11-15", 90); try b.fx("2026-11-30", 100)
        try b.snapshot(rub, "2026-10-31", 10_000_000)
        try b.snapshot(usd, "2026-10-31", 100_000)
        try b.op("2026-11-10", 5_000_000, account: rub, category: pay, kind: "income")
        try b.op("2026-11-15", -10_000, "USD", account: usd, category: food, kind: "expense")
        try b.snapshot(rub, "2026-11-30", 15_000_000)
        try b.snapshot(usd, "2026-11-30", 90_500)
        return b
    }

    @Test func decompositionInRub() throws {
        let t = try TempStore(), b = try decompositionBook(t.store)
        // старт 100 000 + 1000 × 80 = 180 000; конец 150 000 + 905 × 100 = 240 500
        // сбережения 50 000 − 100 × 90 = 41 000; курс 1000 × (100 − 80) − 100 × (100 − 90) = 19 000; остаток 500
        let d = try b.ledger { try $0.decomposition(from: D("2026-11-12"), to: D("2026-11-30"), in: "RUB") }
        #expect(d.months == [.init(month: "2026-11", capitalStart: "180000.00", capitalEnd: "240500.00",
                                   savings: "41000.00", fxEffect: "19000.00", unexplained: "500.00")])
        #expect(d.total == .init(capitalStart: "180000.00", capitalEnd: "240500.00", savings: "41000.00",
                                 fxEffect: "19000.00", unexplained: "500.00"))
    }

    @Test func decompositionInUsd() throws {
        let t = try TempStore(), b = try decompositionBook(t.store)
        // старт 100 000/80 + 1000 = 2250; конец 150 000/100 + 905 = 2405
        // сбережения 50 000/85 (588,24) − 100 = 488,24; курс 100 000 × (1/100 − 1/80) − 50 000 × (1/100 − 1/85) = −250,00 − 88,24
        let d = try b.ledger { try $0.decomposition(from: D("2026-11-01"), to: D("2026-11-30"), in: "USD") }
        #expect(d.months == [.init(month: "2026-11", capitalStart: "2250.00", capitalEnd: "2405.00",
                                   savings: "488.24", fxEffect: "-338.24", unexplained: "5.00")])
    }

    @Test func decompositionOfOpenMonthEndsAtTo() throws {
        let t = try TempStore(), b = try decompositionBook(t.store)
        // до 11-20 сверки на конец ноября нет: баланс = сверка 10-31 + операции; курс — последний известный (90)
        let d = try b.ledger { try $0.decomposition(from: D("2026-11-01"), to: D("2026-11-20"), in: "RUB") }
        #expect(d.months == [.init(month: "2026-11", capitalStart: "180000.00", capitalEnd: "231000.00",
                                   savings: "41000.00", fxEffect: "10000.00", unexplained: "0.00")])
    }

    @Test func decompositionTotalSumsMonths() throws {
        let t = try TempStore(), b = try decompositionBook(t.store)
        let (rub, usd): (Int64, Int64) = (1, 2)   // id счетов из decompositionBook
        try b.snapshot(rub, "2026-12-31", 15_000_000)
        try b.snapshot(usd, "2026-12-31", 90_500)
        try b.fx("2026-12-31", 100)
        let d = try b.ledger { try $0.decomposition(from: D("2026-11-01"), to: D("2026-12-31"), in: "RUB") }
        #expect(d.months.map(\.month) == ["2026-11", "2026-12"])
        #expect(d.months[1].capitalStart == d.months[0].capitalEnd)
        #expect(d.total.capitalStart == d.months[0].capitalStart && d.total.capitalEnd == d.months[1].capitalEnd)
        #expect(d.total.unexplained == "500.00" && d.total.savings == "41000.00" && d.total.fxEffect == "19000.00")
    }
}
