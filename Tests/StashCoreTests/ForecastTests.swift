import Foundation
import GRDB
import Testing
@testable import StashCore

/// Прогноз и плановые записи. Сегодня 10.12.2026, числа выдуманные.
/// Планы: зарплата 1 000 ₽·100 (5-го, по 01.2027), аренда 30 000 ₽ (10-го), ноутбук 50 000 ₽ (14.01, разовый),
/// разовый доход 100 $ (15.02, курс 90).
/// Еда за 6 месяцев (11…06): 600, 400, 200, 0, 800, 1000 ₽ → медиана 500, мин 0, макс 1000; плюс событие «Поездка» 6 000 ₽ в ноябре,
/// которое в «Еде» не считается. Такси: только ноябрь 100 ₽. Аренда в базе есть, но исключена (есть регулярный план).
/// Событий за 12 мес. 6 000 ₽ → запас 500 ₽/мес. Курс $ — 90 с начала 2025.
private final class Fixture {
    let t: TempStore
    let b: Book
    let card: Int64, salary: Int64, rent: Int64, food: Int64

    init() throws {
        t = try TempStore()
        b = try Book(t.store)
        card = try b.account("Карта")
        salary = try b.category("Зарплата", "income")
        rent = try b.category("Аренда", "expense")
        food = try b.category("Еда", "expense")
        let taxi = try b.category("Такси", "expense")
        try b.fx("2025-01-01", 90)
        try b.fx("2026-12-01", 90)
        for (month, minor) in [("11", 60_000), ("10", 40_000), ("09", 20_000), ("07", 80_000), ("06", 100_000)] as [(String, Int64)] {
            try b.op("2026-\(month)-15", -minor, account: card, category: food, kind: "expense")
        }
        try b.op("2026-11-20", -10_000, account: card, category: taxi, kind: "expense")
        try b.op("2026-11-10", -100_000, account: card, category: rent, kind: "expense")
        try b.run("INSERT INTO tag (name) VALUES ('Поездка')")
        try b.op("2026-11-25", -600_000, account: card, category: food, kind: "expense")
        try b.run("INSERT INTO operation_tag (operation_id, tag_id) SELECT (SELECT MAX(id) FROM operation), id FROM tag")
        try plan("Зарплата", "income", salary, 10_000_000, schedule: "monthly", day: 5, from: "2026-01", to: "2027-01")
        try plan("Аренда", "expense", rent, 3_000_000, schedule: "monthly", day: 10)
        try plan("Ноутбук", "expense", nil, 5_000_000, schedule: "once", date: "2027-01-14", source: "plan")
        try plan("Премия", "income", nil, 10_000, currency: "USD", schedule: "once", date: "2027-02-15", source: "plan")
    }

    func plan(_ name: String, _ kind: String, _ category: Int64?, _ minor: Int64, currency: String = "RUB", schedule: String,
              day: Int? = nil, date: String? = nil, from: String? = nil, to: String? = nil, source: String = "schedule") throws {
        try b.run("""
            INSERT INTO planned (name, kind, category_id, amount_minor, currency, schedule, date, day_of_month, from_month, to_month, source)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [name, kind, category, minor, currency, schedule, date, day, from, to, source])
    }

    func months(today: String = "2026-12-10", in currency: String = "RUB", count: Int = 4) throws -> [ForecastMonth] {
        try b.vault.db.read { try Forecast.months($0, today: D(today), in: currency, count: count) }
    }
}

@Suite struct ForecastTests {
    @Test func baselineMedianMinMaxWithoutEventsAndRegularCategories() throws {
        let f = try Fixture()
        let m = try f.months()[0]
        #expect(m.baseline.map(\.category) == ["Еда", "Такси"])
        #expect(m.baseline[0].median == "500.00" && m.baseline[0].min == "0.00" && m.baseline[0].max == "1000.00")
        #expect(m.baseline[1].median == "0.00" && m.baseline[1].max == "100.00")
        #expect(m.baselineTotal == "500.00")
        #expect(try f.months().allSatisfy { $0.baseline == m.baseline })
    }

    @Test func monthsLinesRangesAndSavings() throws {
        let f = try Fixture()
        let ms = try f.months()
        #expect(ms.map(\.month) == ["2026-12", "2027-01", "2027-02", "2027-03"])
        #expect(ms.map(\.isCurrent) == [true, false, false, false])
        #expect(ms.map { $0.income.map(\.name) } == [["Зарплата"], ["Зарплата"], ["Премия"], []])   // to_month 2027-01 включительно
        #expect(ms.map { $0.regular.map(\.date) } == [["2026-12-10"], ["2027-01-10"], ["2027-02-10"], ["2027-03-10"]])
        #expect(ms.map { $0.planned.map(\.name) } == [[], ["Ноутбук"], [], []])
        // Декабрь: 100 000 − (30 000 + 500 + 0 + запас 500)
        #expect(ms[0].incomeTotal == "100000.00" && ms[0].expenseTotal == "31000.00" && ms[0].savings == "69000.00")
        // Январь: ноутбук 50 000 съедает запас (500 − 50 000 → 0)
        #expect(ms[1].reserve == "0.00" && ms[1].expenseTotal == "80500.00" && ms[1].savings == "19500.00")
        // Февраль: доход 100 $ по 90 = 9 000 ₽
        #expect(ms[2].income[0].amount == "9000.00" && ms[2].income[0].originalAmount == "100.00" && ms[2].income[0].originalCurrency == "USD")
        #expect(ms[2].savings == "-22000.00")
        #expect(ms[0].reserve == "500.00" && ms[0].planned.isEmpty)
    }

    @Test func reserveIsReducedByPlannedBeforeFloor() throws {
        let f = try Fixture()
        try f.plan("Подарок", "expense", nil, 20_000, schedule: "once", date: "2027-03-20", source: "plan")
        let m = try f.months()[3]
        #expect(m.planned.map(\.amount) == ["200.00"] && m.reserve == "300.00" && m.eventsAverage == "500.00")
        // 30 000 + 500 + 200 + 300
        #expect(m.expenseTotal == "31000.00")
    }

    @Test func clampsDayOfMonthToMonthLength() throws {
        let f = try Fixture()
        try f.plan("Конец месяца", "expense", nil, 100, schedule: "monthly", day: 31)
        #expect(try f.months(count: 3)[2].regular.map(\.date).contains("2027-02-28"))
    }

    @Test func usdConversionAtTodayRate() throws {
        let f = try Fixture()
        let ms = try f.months(in: "USD")
        #expect(ms[2].income[0].amount == "100.00")
        #expect(ms[0].income[0].amount == "1111.11" && ms[0].income[0].originalAmount == "100000.00" && ms[0].income[0].originalCurrency == "RUB")
        #expect(ms[0].regular[0].amount == "333.33")
        #expect(ms[0].baseline[0].median == "5.56")   // 500 ₽ / 90
    }

    @Test func spentToDateCountsCurrentMonthUpToToday() throws {
        let f = try Fixture()
        try f.b.op("2026-12-03", -70_000, account: f.card, category: f.food, kind: "expense")
        try f.b.op("2026-12-08", -30_000, account: f.card, category: f.food, kind: "expense")
        try f.b.op("2026-12-11", -5_000, account: f.card, category: f.food, kind: "expense")
        let ms = try f.months()
        #expect(ms[0].spentToDate == "1000.00")
        #expect(ms[1...].allSatisfy { $0.spentToDate == nil })
    }

    @Test func statusReceivedMissingUpcoming() throws {
        let f = try Fixture()
        try f.b.op("2026-12-05", 10_000_000, account: f.card, category: f.salary, kind: "income")
        var m = try f.months()[0]
        #expect(m.income[0].status == .received && m.income[0].daysLeft == nil)
        #expect(m.regular[0].status == .upcoming && m.regular[0].daysLeft == 0)   // срок сегодня

        m = try f.months(today: "2026-12-13")[0]
        #expect(m.regular[0].status == .upcoming && m.regular[0].daysLeft == -3)   // льгота 3 дня
        m = try f.months(today: "2026-12-14")[0]
        #expect(m.regular[0].status == .missing && m.regular[0].daysLeft == nil)

        try f.b.op("2026-12-12", -3_000_000, account: f.card, category: f.rent, kind: "expense")
        #expect(try f.months(today: "2026-12-14")[0].regular[0].status == .received)

        // Будущие месяцы всегда upcoming, planned-разовые расходы без статуса.
        let jan = try f.months()[1]
        #expect(jan.income[0].status == .upcoming && jan.income[0].daysLeft == 26)
        #expect(jan.planned[0].status == nil && jan.planned[0].daysLeft == nil)
    }

    @Test func statusEarlyPaymentAndPlanWithoutCategory() throws {
        let f = try Fixture()
        try f.b.run("DELETE FROM planned")
        try f.plan("Любой", "expense", nil, 100, schedule: "monthly", day: 1)
        try f.b.op("2026-12-03", -50_000, account: f.card, category: f.food, kind: "expense")
        #expect(try f.months()[0].regular[0].status == .received)   // любая трата с 26.11

        try f.plan("Доход", "income", nil, 100, schedule: "monthly", day: 15)
        try f.b.op("2026-12-10", 500, account: f.card, category: f.salary, kind: "income")   // на 5 дней раньше срока
        #expect(try f.months()[0].income[0].status == .received)
    }

    @Test func plannedListAndDelete() throws {
        let f = try Fixture()
        let list = try f.b.vault.db.read { try Planned.list($0) }
        #expect(list.map(\.name) == ["Зарплата", "Аренда", "Ноутбук", "Премия"])
        #expect(list[0] == PlannedInfo(id: list[0].id, name: "Зарплата", kind: "income", category: "Зарплата", amount: "100000.00", currency: "RUB",
                                       schedule: "monthly", date: nil, dayOfMonth: 5, fromMonth: "2026-01", toMonth: "2027-01",
                                       security: nil, tag: nil, source: "schedule"))
        #expect(list[3].amount == "100.00" && list[3].currency == "USD" && list[3].date == "2027-02-15" && list[3].category == nil)

        try f.b.vault.db.write { try Planned.delete($0, id: list[2].id) }
        #expect(try f.b.vault.db.read { try Planned.list($0) }.map(\.name) == ["Зарплата", "Аренда", "Премия"])
        #expect(throws: APIError.self) { try f.b.vault.db.write { try Planned.delete($0, id: list[2].id) } }
    }

    @Test(arguments: ["RUB", "USD"])
    func demoForecastIsMeaningful(currency: String) throws {
        let t = try TempStore()
        let v = try DemoGenerator.recreate(in: t.store, today: DemoGeneratorTests.today)
        let ms = try v.db.read { try Forecast.months($0, today: D(DemoGeneratorTests.today), in: currency) }
        #expect(ms.count == 4 && ms[0].spentToDate != nil)
        #expect(ms.allSatisfy { !$0.income.isEmpty && $0.regular.count == 3 && !$0.baseline.isEmpty })
        #expect(!ms.flatMap(\.baseline).contains { ["Квартира", "КУ", "Подписки и хостинг"].contains($0.category) })
        #expect(ms[1].planned.map(\.name) == ["Поездка"] && ms[2].planned.map(\.name) == ["Новый ноутбук"])
    }
}
