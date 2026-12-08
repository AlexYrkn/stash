import Foundation
import GRDB
import Testing
@testable import StashCore

/// Аналитика экранов. Числа выдуманные, посчитаны руками.
@Suite struct AnalyticsTests {
    static let nbsp = "\u{00A0}"

    // MARK: капитал по классам и валютам

    /// 30.11: Карта 1000 + Накопления 500 (bank), Вклад 3000, Валюта $50 при курсе 80 = 4000 ₽. Итого 8500 ₽.
    func capitalBook(_ b: Book) throws {
        let (card, savings, deposit, cash) = (try b.account("Карта"), try b.account("Накопления"),
                                              try b.account("Вклад", "deposit"), try b.account("Валюта", "cash", "USD"))
        try b.account("Пустой", "stocks")
        try b.account("Закрытый", "fund", archived: true)
        try b.fx("2026-11-30", 80)
        for (a, minor) in [(card, 100_000), (savings, 50_000), (deposit, 300_000), (cash, 5_000)] as [(Int64, Int64)] {
            try b.snapshot(a, "2026-11-30", minor)
        }
    }

    @Test func capitalByClassRub() throws {
        let t = try TempStore(), b = try Book(t.store)
        try capitalBook(b)
        let c = try b.ledger { try $0.capitalByClass(on: D("2026-11-30"), in: "RUB") }
        #expect(c.total == "8500.00")
        #expect(c.classes == [.init(accountClass: "cash", value: "4000.00", share: "47.1"),
                              .init(accountClass: "deposit", value: "3000.00", share: "35.3"),
                              .init(accountClass: "bank", value: "1500.00", share: "17.6")])
    }

    @Test func capitalByClassUsd() throws {
        let t = try TempStore(), b = try Book(t.store)
        try capitalBook(b)
        let c = try b.ledger { try $0.capitalByClass(on: D("2026-11-30"), in: "USD") }
        #expect(c.total == "106.25")
        #expect(c.classes.map(\.value) == ["50.00", "37.50", "18.75"])
        #expect(c.classes.map(\.share) == ["47.1", "35.3", "17.6"])
    }

    @Test func capitalByClassKeepsArchivedWithBalanceAndEmptyVault() throws {
        let t = try TempStore(), b = try Book(t.store)
        #expect(try b.ledger { try $0.capitalByClass(on: D("2026-11-30"), in: "RUB") }.classes.isEmpty)
        let old = try b.account("Старый", "crypto", archived: true)
        try b.snapshot(old, "2026-11-30", 1_000)
        #expect(try b.ledger { try $0.capitalByClass(on: D("2026-11-30"), in: "RUB") }.classes
            == [.init(accountClass: "crypto", value: "10.00", share: "100.0")])
    }

    @Test(arguments: [("RUB", ["4500.00", "4000.00"]), ("USD", ["56.25", "50.00"])])
    func currencySplitByAccountCurrency(currency: String, values: [String]) throws {
        let t = try TempStore(), b = try Book(t.store)
        try capitalBook(b)
        let s = try b.ledger { try $0.currencySplit(on: D("2026-11-30"), in: currency) }
        #expect(s.parts.map(\.currency) == ["RUB", "USD"])
        #expect(s.parts.map(\.value) == values)
        #expect(s.parts.map(\.share) == ["52.9", "47.1"])
    }

    // MARK: помесячные ряды

    @Test func monthlySeries() throws {
        let t = try TempStore(), b = try Book(t.store)
        let (card, usd) = (try b.account("Карта"), try b.account("Валюта", "cash", "USD"))
        let (pay, food) = (try b.category("Зарплата", "income"), try b.category("Еда", "expense"))
        try b.fx("2026-09-30", 80); try b.fx("2026-10-15", 90); try b.fx("2026-11-20", 100)
        try b.snapshot(card, "2026-09-30", 100_000)
        try b.snapshot(usd, "2026-09-30", 1_000)
        try b.op("2026-10-05", 50_000, account: card, category: pay, kind: "income")
        try b.op("2026-10-10", -20_000, account: card, category: food, kind: "expense")
        try b.op("2026-11-03", -5_000, account: card, category: food, kind: "expense")
        try b.op("2026-11-20", -200, "USD", account: usd, category: food, kind: "expense")

        let rub = try b.ledger { try $0.monthly(from: D("2026-10-15"), to: D("2026-11-20"), in: "RUB") }
        #expect(rub == [
            .init(month: "2026-10", end: D("2026-10-31"), capital: "2200.00", usdShare: "40.9",
                  income: "500.00", expenses: "200.00", savings: "300.00"),
            .init(month: "2026-11", end: D("2026-11-20"), capital: "2050.00", usdShare: "39.0",
                  income: "0.00", expenses: "250.00", savings: "-250.00"),
        ])
        let usdPoints = try b.ledger { try $0.monthly(from: D("2026-10-15"), to: D("2026-11-20"), in: "USD") }
        // октябрь: 1300 ₽ / 90 + 10 $ = 24.44 $; доход 500 ₽ по курсу 80 (последний на 5.10) = 6.25 $
        #expect(usdPoints[0].capital == "24.44")
        #expect(usdPoints[0].income == "6.25")
        #expect(usdPoints[0].usdShare == "40.9")
        #expect(usdPoints[0].expenses == "2.50")   // 200 ₽ при курсе 80 (на 10.10)
        #expect(usdPoints[1].expenses == "2.56")   // 50 ₽ при курсе 90 = 0.5556 $ + 2.00 $
    }

    @Test func monthlyRejectsReversedRange() throws {
        let t = try TempStore(), b = try Book(t.store)
        #expect(throws: APIError.self) { try b.ledger { try $0.monthly(from: D("2026-11-02"), to: D("2026-11-01"), in: "RUB") } }
    }

    // MARK: темп

    /// Февраль (28 дней): 2.02 −100, 10.02 −50, 28.02 −20 → 170. Март: 2.03 −200, 10.03 возврат +40, 15.03 запись за месяц −10,
    /// 31.03 −30. Доход и перевод в расходы не входят.
    func paceBook(_ b: Book) throws {
        let (card, other) = (try b.account("Карта"), try b.account("Вклад", "deposit"))
        let (food, rent, pay) = (try b.category("Еда", "expense"), try b.category("Квартира", "expense"), try b.category("Зарплата", "income"))
        try b.fx("2026-01-01", 100)
        for (day, minor) in [("2026-02-02", -10_000), ("2026-02-10", -5_000), ("2026-02-28", -2_000), ("2026-03-02", -20_000),
                             ("2026-03-31", -3_000)] as [(String, Int64)] {
            try b.op(day, minor, account: card, category: food, kind: "expense")
        }
        try b.op("2026-03-10", 4_000, account: card, category: food, kind: "refund")
        try b.op("2026-03-05", 100_000, account: card, category: pay, kind: "income")
        try b.op("2026-03-06", -50_000, account: card, kind: "transfer")
        try b.op("2026-03-06", 50_000, account: other, kind: "transfer")
        try b.period(from: "2026-03-01", to: "2026-03-15", category: rent, 1_000)
    }

    @Test func paceClampsToShorterPreviousMonth() throws {
        let t = try TempStore(), b = try Book(t.store)
        try paceBook(b)
        let p = try b.ledger { try $0.pace(today: D("2026-03-31"), in: "RUB") }
        #expect(p.currentToDate == "200.00" && p.previousToSameDay == "170.00")   // «тот же день» — 28 февраля
        #expect(p.delta == "30.00" && p.deltaPercent == "17.6")
        #expect(p.days.count == 31)
        #expect(p.days[0] == .init(day: 1, current: "0.00", previous: "0.00"))
        #expect(p.days[1] == .init(day: 2, current: "200.00", previous: "100.00"))
        #expect(p.days[9] == .init(day: 10, current: "160.00", previous: "150.00"))
        #expect(p.days[14].current == "170.00")
        #expect(p.days[27] == .init(day: 28, current: "170.00", previous: "170.00"))
        #expect(p.days[28] == .init(day: 29, current: "170.00", previous: nil))
        #expect(p.days[30] == .init(day: 31, current: "200.00", previous: nil))
    }

    @Test(arguments: [("RUB", "170.00", "150.00", "20.00", "13.3"), ("USD", "1.70", "1.50", "0.20", "13.3")])
    func paceMidMonth(currency: String, current: String, previous: String, delta: String, percent: String) throws {
        let t = try TempStore(), b = try Book(t.store)
        try paceBook(b)
        let p = try b.ledger { try $0.pace(today: D("2026-03-15"), in: currency) }
        #expect((p.currentToDate, p.previousToSameDay, p.delta, p.deltaPercent) == (current, previous, delta, percent))
        #expect(p.days.count == 28)   // прошлый месяц длиннее сегодняшнего дня
        #expect(p.days[14].current == current && p.days[15].current == nil && p.days[15].previous != nil)
    }

    @Test func paceWithoutPreviousMonthHasNoPercent() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        try b.op("2026-03-02", -1_000, account: a, category: try b.category("Еда", "expense"), kind: "expense")
        let p = try b.ledger { try $0.pace(today: D("2026-03-03"), in: "RUB") }
        #expect(p.currentToDate == "10.00" && p.previousToSameDay == "0.00" && p.delta == "10.00" && p.deltaPercent == nil)
    }

    // MARK: события

    /// Отпуск (id 1), Ремонт (id 2). Операция с двумя тегами уходит в Отпуск — первый по id.
    func eventsBook(_ b: Book) throws {
        let a = try b.account("Карта")
        let (food, home) = (try b.category("Еда", "expense"), try b.category("Жильё", "expense"))
        let pay = try b.category("Зарплата", "income")
        try b.fx("2026-10-01", 80)
        try b.run("INSERT INTO tag (name) VALUES ('Отпуск'), ('Ремонт')")
        func tagged(_ date: String, _ minor: Int64, _ category: Int64, _ kind: String, _ tags: [Int64]) throws {
            try b.op(date, minor, account: a, category: category, kind: kind)
            for tag in tags {
                try b.run("INSERT INTO operation_tag (operation_id, tag_id) VALUES ((SELECT MAX(id) FROM operation), ?)", [tag])
            }
        }
        try tagged("2026-11-02", -1_000, food, "expense", [])
        try tagged("2026-11-03", -30_000, home, "expense", [1])
        try tagged("2026-11-04", -5_000, food, "expense", [1])
        try tagged("2026-11-05", -2_000, home, "expense", [2, 1])
        try tagged("2026-11-06", 1_000, food, "refund", [1])
        try tagged("2026-11-07", 90_000, pay, "income", [1])   // доход с тегом остаётся в категории
        try b.period(from: "2026-11-01", to: "2026-11-30", category: home, 4_000)
        try b.run("INSERT INTO period_entry_tag (period_entry_id, tag_id) VALUES ((SELECT MAX(id) FROM period_entry), 2)")
    }

    @Test func eventsSeparateKeepsTotalsAndMovesTaggedAmounts() throws {
        let t = try TempStore(), b = try Book(t.store)
        try eventsBook(b)
        let (from, to) = (D("2026-11-01"), D("2026-11-30"))
        let plain = try b.ledger { try $0.report(from: from, to: to, in: "RUB") }
        let split = try b.ledger { try $0.report(from: from, to: to, in: "RUB", eventsSeparate: true) }

        #expect(plain.events.isEmpty)
        #expect(plain.expenses == [.init(category: "Еда", group: "Группа", amount: "50.00"),
                                   .init(category: "Жильё", group: "Группа", amount: "360.00")])
        #expect(split.expenses == [.init(category: "Еда", group: "Группа", amount: "10.00")])
        #expect(split.events == [
            .init(tag: "Отпуск", amount: "360.00", categories: [.init(category: "Жильё", amount: "320.00"),
                                                                .init(category: "Еда", amount: "40.00")]),
            .init(tag: "Ремонт", amount: "40.00", categories: [.init(category: "Жильё", amount: "40.00")]),
        ])
        #expect(split.expensesTotal == "410.00" && plain.expensesTotal == "410.00")
        #expect(split.incomeTotal == plain.incomeTotal && split.net == plain.net && split.income == plain.income)
        #expect(split.monthPrecision && plain.monthPrecision)
    }

    @Test func refundWithoutTagFollowsItsExpenseEvent() throws {
        let t = try TempStore(), b = try Book(t.store)
        try eventsBook(b)
        // Возврат 5 ₽ к трате «Еда» 04.11 (тег Отпуск), сам без тега.
        try b.run("""
            INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind, link_id)
            SELECT '2026-11-08', 500, 'RUB', account_id, category_id, 'refund', id FROM operation WHERE date = '2026-11-04'
            """)
        let split = try b.ledger { try $0.report(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB", eventsSeparate: true) }
        #expect(split.expenses == [.init(category: "Еда", group: "Группа", amount: "10.00")])
        #expect(split.events.first { $0.tag == "Отпуск" }?.amount == "355.00")
    }

    @Test func eventsSeparateInUsd() throws {
        let t = try TempStore(), b = try Book(t.store)
        try eventsBook(b)
        let r = try b.ledger { try $0.report(from: D("2026-11-01"), to: D("2026-11-30"), in: "USD", eventsSeparate: true) }
        #expect(r.events.map(\.amount) == ["4.50", "0.50"])   // 360 / 80, 40 / 80
        #expect(r.expensesTotal == "5.13")                    // 410 / 80 = 5.125, половина от нуля
    }

    @Test func reportJSONKeepsKeysAndAddsEvents() throws {
        let t = try TempStore(), b = try Book(t.store)
        try eventsBook(b)
        let r = try b.ledger { try $0.report(from: D("2026-11-01"), to: D("2026-11-30"), in: "RUB") }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = String(decoding: try encoder.encode(r), as: UTF8.self)
        for key in ["assets_total", "income_total", "expenses_total", "net", "events", "month_precision"] {
            #expect(json.contains("\"\(key)\":"), "нет ключа \(key)")
        }
        #expect(json.contains("\"events\":[]"))
    }

    // MARK: сравнение

    func comparisonBook(_ b: Book) throws {
        let a = try b.account("Карта")
        let (food, fun, taxi) = (try b.category("Еда", "expense"), try b.category("Кино", "expense"), try b.category("Такси", "expense"))
        let pay = try b.category("Зарплата", "income")
        try b.fx("2026-01-01", 100)
        try b.op("2026-12-02", -10_000, account: a, category: food, kind: "expense")
        try b.op("2026-12-03", -3_000, account: a, category: fun, kind: "expense")
        try b.op("2026-12-01", 100_000, account: a, category: pay, kind: "income")
        try b.op("2026-11-02", -6_000, account: a, category: food, kind: "expense")
        try b.op("2026-11-03", -2_000, account: a, category: taxi, kind: "expense")
        try b.op("2026-11-05", -9_999, account: a, category: food, kind: "expense")   // после 4-го числа
        try b.op("2026-11-01", 90_000, account: a, category: pay, kind: "income")
    }

    @Test func comparisonThisMonthToSameDayOfPrevious() throws {
        let t = try TempStore(), b = try Book(t.store)
        try comparisonBook(b)
        let c = try b.ledger { try $0.comparison(from: D("2026-12-01"), to: D("2026-12-04"), in: "RUB") }
        #expect((c.previousFrom, c.previousTo) == (D("2026-11-01"), D("2026-11-04")))
        #expect(c.expenses == [.init(category: "Еда", group: "Группа", current: "100.00", previous: "60.00", delta: "40.00"),
                               .init(category: "Кино", group: "Группа", current: "30.00", previous: "0.00", delta: "30.00"),
                               .init(category: "Такси", group: "Группа", current: "0.00", previous: "20.00", delta: "-20.00")])
        #expect(c.income == [.init(category: "Зарплата", group: "Группа", current: "1000.00", previous: "900.00", delta: "100.00")])
    }

    @Test func comparisonSegmentRules() throws {
        let t = try TempStore(), b = try Book(t.store)
        func segment(_ from: String, _ to: String) throws -> [Day] {
            let c = try b.ledger { try $0.comparison(from: D(from), to: D(to), in: "RUB") }
            return [c.previousFrom, c.previousTo]
        }
        #expect(try segment("2026-03-01", "2026-03-30") == [D("2026-02-01"), D("2026-02-28")])   // короткий прошлый месяц
        #expect(try segment("2026-11-01", "2026-11-30") == [D("2026-10-01"), D("2026-10-31")])   // целый месяц — целый месяц
        #expect(try segment("2026-11-10", "2026-11-19") == [D("2026-10-31"), D("2026-11-09")])   // та же длина (10 дней)
        #expect(try segment("2026-10-01", "2026-12-31") == [D("2026-07-01"), D("2026-09-30")])   // квартал: 92 дня
        #expect(try segment("2026-01-01", "2026-01-01") == [D("2025-12-01"), D("2025-12-01")])
    }

    @Test(arguments: [("RUB", "30.00", "-10.00"), ("USD", "0.30", "-0.10")])
    func comparisonCustomRange(currency: String, food: String, fun: String) throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let (eat, cinema) = (try b.category("Еда", "expense"), try b.category("Кино", "expense"))
        try b.fx("2026-01-01", 100)
        try b.op("2026-11-12", -8_000, account: a, category: eat, kind: "expense")
        try b.op("2026-11-05", -5_000, account: a, category: eat, kind: "expense")
        try b.op("2026-10-31", -1_000, account: a, category: cinema, kind: "expense")
        let c = try b.ledger { try $0.comparison(from: D("2026-11-10"), to: D("2026-11-19"), in: currency) }
        #expect(c.expenses.map(\.category) == ["Еда", "Кино"])
        #expect(c.expenses.map(\.delta) == [food, fun])
        #expect(c.income.isEmpty)
    }

    // MARK: счета

    @Test(arguments: ["RUB", "USD"]) func accountsStatusShowsSnapshotAgeAndOpsAfter(currency: String) throws {
        let t = try TempStore(), b = try Book(t.store)
        let (card, cash, plain) = (try b.account("Карта"), try b.account("Валюта", "cash", "USD"), try b.account("Без сверки"))
        try b.account("Закрытый пустой", archived: true)
        let closed = try b.account("Закрытый с деньгами", "deposit", archived: true)
        try b.fx("2026-12-01", 90)
        try b.snapshot(card, "2026-11-04", 100_000)
        try b.op("2026-11-10", -5_000, account: card, kind: "expense")
        try b.op("2026-12-01", -1_000, account: card, kind: "expense")
        try b.snapshot(cash, "2026-10-01", 2_000)
        try b.op("2026-12-02", 3_000, account: plain, kind: "income")
        try b.snapshot(closed, "2026-11-30", 50_000)

        let s = try b.ledger { try $0.accountsStatus(on: D("2026-12-04"), in: currency) }
        #expect(s.map(\.account) == ["Карта", "Валюта", "Без сверки", "Закрытый с деньгами"])
        #expect(s[0] == .init(account: "Карта", accountClass: "bank", currency: "RUB", archived: false, balance: "940.00",
                              value: currency == "RUB" ? "940.00" : "10.44", lastSnapshot: D("2026-11-04"),
                              daysSinceSnapshot: 30, opsAfterSnapshot: 2))
        #expect(s[1].balance == "20.00" && s[1].value == (currency == "RUB" ? "1800.00" : "20.00"))
        #expect((s[1].lastSnapshot, s[1].daysSinceSnapshot, s[1].opsAfterSnapshot) == (D("2026-10-01"), 64, 0))
        #expect((s[2].balance, s[2].lastSnapshot, s[2].daysSinceSnapshot, s[2].opsAfterSnapshot) == ("30.00", nil, nil, 1))
        #expect(s[3].archived && s[3].balance == "500.00")
    }

    // MARK: дни

    @Test func dayArithmetic() throws {
        #expect(D("1970-01-01").ordinal == 0)
        for text in ["2024-02-29", "2026-12-31", "2000-03-01", "2026-01-01"] {
            #expect(Day(ordinal: D(text).ordinal) == D(text))
        }
        #expect(D("2026-03-01").adding(days: -1) == D("2026-02-28"))
        #expect(D("2024-03-01").adding(days: -1) == D("2024-02-29"))
        #expect(D("2026-12-04").days(since: D("2026-10-23")) == 42)
    }

    // MARK: «Требует внимания»

    static let today = D("2026-12-04")

    func attention(_ b: Book, today: Day = today) throws -> [AttentionItem] {
        try b.ledger { try $0.attention(today: today) }
    }

    @Test func staleBalanceFiresAndClearsOnNewSnapshot() throws {
        let t = try TempStore(), b = try Book(t.store)
        let cash = try b.account("Наличные", "cash")
        let food = try b.category("Еда", "expense")
        let (debt, empty, archived) = (try b.account("Иванов", "receivable"), try b.account("Пустой"),
                                       try b.account("Закрытый", archived: true))
        try b.snapshot(cash, "2026-10-23", 50_000)
        try b.op("2026-11-20", -1_000, account: cash, category: food, kind: "expense")
        try b.snapshot(debt, "2026-12-01", 100_000)   // долг свежий; в сверках не участвует
        try b.snapshot(empty, "2026-09-01", 0)         // нулевой баланс — не пункт
        try b.snapshot(archived, "2026-09-01", 1_000)  // архивный — не пункт

        let items = try attention(b)
        #expect(items == [.init(rule: .staleBalance, title: "Наличные: сверка 42 дня назад",
                                detail: "последняя сверка 23 октября · после неё 1 запись",
                                action: .init(kind: .balance, account: "Наличные"))])

        try b.snapshot(cash, "2026-12-01", 49_000)
        #expect(try attention(b).isEmpty)
    }

    @Test func accountWithoutAnySnapshotIsStale() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Наличные", "cash")
        try b.op("2026-12-01", 5_000, account: a, kind: "income")
        let items = try attention(b)
        #expect(items.map(\.rule) == [.staleBalance])
        #expect(items[0].title == "Наличные: сверки не было")
    }

    @Test func oldDebtFiresAndClearsOnMovement() throws {
        let t = try TempStore(), b = try Book(t.store)
        let debt = try b.account("Иванов", "receivable")
        try b.snapshot(debt, "2026-10-01", 1_200_000)
        let items = try attention(b)
        #expect(items == [.init(rule: .oldDebt, title: "Иванов должен 12\(Self.nbsp)000\(Self.nbsp)₽",
                                detail: "64 дня без движения · напомнить?", action: .init(kind: .debt, account: "Иванов"))])

        try b.snapshot(debt, "2026-11-25", 1_200_000)
        #expect(try attention(b).isEmpty)
    }

    @Test func lateIncomeFiresAfterGraceAndClearsWhenIncomeArrives() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let (pay, other) = (try b.category("Зарплата", "income"), try b.category("Подарки", "income"))
        try b.run("""
            INSERT INTO planned (name, kind, category_id, amount_minor, currency, schedule, day_of_month, from_month, source)
            VALUES ('Зарплата', 'income', ?, 12000000, 'RUB', 'monthly', 5, '2026-01', 'schedule')
            """, [pay])
        try b.snapshot(a, "2026-12-01", 0)
        let late = D("2026-12-10")

        #expect(try attention(b, today: D("2026-12-08")).isEmpty)   // срок 5-го + 3 дня льготы: 8-го ещё рано
        let items = try attention(b, today: late)
        #expect(items == [.init(rule: .incomeLate, title: "«Зарплата» ещё не пришло",
                                detail: "ждали 5 декабря · 120\(Self.nbsp)000\(Self.nbsp)₽", action: .init(kind: .income, account: nil))])

        try b.op("2026-12-07", 500_000, account: a, category: other, kind: "income")   // другая категория не считается
        #expect(try attention(b, today: late).map(\.rule) == [.incomeLate])

        try b.op("2026-11-30", 12_000_000, account: a, category: pay, kind: "income")   // срок − 5 дней = 30.11: пришло раньше срока
        #expect(try attention(b, today: late).isEmpty)

        try b.run("DELETE FROM operation WHERE category_id = ?", [pay])
        try b.run("UPDATE planned SET to_month = '2026-11'")   // план закончился в ноябре
        #expect(try attention(b, today: late).isEmpty)
    }

    @Test func paceHighNeedsFivePercentAndThousandRubles() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let food = try b.category("Еда", "expense")
        try b.snapshot(a, "2026-12-01", 100_000_000)
        try b.op("2026-11-05", -200_000, account: a, category: food, kind: "expense")
        try b.op("2026-12-03", -350_000, account: a, category: food, kind: "expense")
        let today = D("2026-12-10")

        #expect(try attention(b, today: today) == [
            .init(rule: .paceHigh, title: "Темп трат выше прошлого месяца на 1\(Self.nbsp)500\(Self.nbsp)₽",
                  detail: "к 10-му дню · главный вклад: Еда", action: .init(kind: .expenses, account: nil))])

        try b.run("UPDATE operation SET amount_minor = -250000 WHERE date = '2026-12-03'")   // +500 ₽ — меньше 1 000 ₽
        #expect(try attention(b, today: today).isEmpty)

        try b.run("UPDATE operation SET amount_minor = -40000000 WHERE date = '2026-11-05'")
        try b.run("UPDATE operation SET amount_minor = -40150000 WHERE date = '2026-12-03'")   // +1 500 ₽, но 0,4 % < 5 %
        #expect(try attention(b, today: today).isEmpty)
    }

    @Test func unexplainedHighFiresAndClearsWhenSnapshotMatches() throws {
        let t = try TempStore(), b = try Book(t.store)
        let a = try b.account("Карта")
        let food = try b.category("Еда", "expense")
        try b.snapshot(a, "2026-10-31", 10_000_000)
        try b.op("2026-11-15", -500_000, account: a, category: food, kind: "expense")
        try b.snapshot(a, "2026-11-30", 10_900_000)   // капитал +9 000, сбережения −5 000 → необъяснённое +14 000

        #expect(try attention(b) == [
            .init(rule: .unexplainedHigh, title: "Необъяснённое за прошлый месяц 14\(Self.nbsp)000\(Self.nbsp)₽",
                  detail: "забытая трата или переоценка?", action: .init(kind: .capital, account: nil))])

        try b.run("UPDATE balance_snapshot SET amount_minor = 9500000 WHERE date = '2026-11-30'")
        #expect(try attention(b).isEmpty)
    }

    // MARK: демо

    @Test func demoVaultRunsEverything() throws {
        let t = try TempStore()
        let vault = try DemoGenerator.recreate(in: t.store, today: "2026-12-04")
        let today = D("2026-12-04")
        try vault.db.read { db in
            let l = Ledger(db)
            let opening = try Day(String.fetchOne(db, sql: "SELECT MIN(date) FROM balance_snapshot")!).next
            for currency in ["RUB", "USD"] {
                let clock = ContinuousClock()
                var months: [MonthPoint] = []
                let elapsed = try clock.measure { months = try l.monthly(from: opening, to: today, in: currency) }
                #expect(months.count == 25)
                #expect(months.last?.end == today)
                #expect(elapsed < .seconds(2), "monthly \(currency): \(elapsed)")

                let classes = try l.capitalByClass(on: today, in: currency)
                #expect(!classes.classes.isEmpty)
                #expect(try l.currencySplit(on: today, in: currency).parts.count >= 2)
                #expect(months.last?.capital == classes.total)

                let pace = try l.pace(today: today, in: currency)
                #expect(pace.days.count == 30)   // ноябрь длиннее 4 дней
                let comparison = try l.comparison(from: today.monthStart(), to: today, in: currency)
                #expect(comparison.previousTo == D("2026-11-04"))
                #expect(try l.accountsStatus(on: today, in: currency).count >= classes.classes.count)

                let plain = try l.report(from: opening, to: today, in: currency)
                let split = try l.report(from: opening, to: today, in: currency, eventsSeparate: true)
                #expect(!split.events.isEmpty)
                #expect(split.expensesTotal == plain.expensesTotal && split.net == plain.net)
            }
            _ = try l.attention(today: today)
        }
    }
}
