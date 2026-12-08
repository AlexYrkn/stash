import Foundation
import GRDB
import Testing
@testable import StashCore

/// Выдуманные события. USD: 90 ₽ с 01.01, 100 ₽ с 01.02.
/// «Поездка»: трата 1000 ₽ (10.01), трата 10 $ (15.01), возврат 200 ₽ (05.02, без тега, связан с первой), запись периода 500 ₽ (февраль).
/// «Ремонт»: трата 300 ₽ (20.01). Без события: трата 50 ₽ (12.01). «Отпуск 2025»: только запись периода.
private final class Fixture {
    let t: TempStore
    let b: Book
    let card: Int64, usd: Int64
    var trip: Int64 = 0, taxi: Int64 = 0, refund: Int64 = 0, repair: Int64 = 0, free: Int64 = 0

    init() throws {
        t = try TempStore()
        b = try Book(t.store)
        card = try b.account("Карта")
        usd = try b.account("Доллары", "cash", "USD")
        let food = try b.category("Еда", "expense"), cab = try b.category("Такси", "expense")
        try b.fx("2025-01-01", 90)
        try b.fx("2026-01-01", 90)
        try b.fx("2026-02-01", 100)
        func op(_ date: String, _ minor: Int64, _ currency: String, _ account: Int64, _ category: Int64, _ kind: String, tag: String?, link: Int64? = nil) throws -> Int64 {
            try b.vault.db.write { db in
                try db.execute(sql: "INSERT INTO operation (date, amount_minor, currency, account_id, category_id, kind, link_id, merchant) VALUES (?, ?, ?, ?, ?, ?, ?, 'М')",
                               arguments: [date, minor, currency, account, category, kind, link])
                let id = db.lastInsertedRowID
                if let tag { try db.execute(sql: "INSERT INTO operation_tag (operation_id, tag_id) SELECT ?, id FROM tag WHERE name = ?", arguments: [id, tag]) }
                return id
            }
        }
        for name in ["Поездка", "Ремонт", "Отпуск 2025"] {
            try b.run("INSERT INTO tag (name, from_date, to_date) VALUES (?, '2026-01-01', '2026-03-01')", [name])
        }
        trip = try op("2026-01-10", -100_000, "RUB", card, food, "expense", tag: "Поездка")
        taxi = try op("2026-01-15", -1_000, "USD", usd, cab, "expense", tag: "Поездка")
        refund = try op("2026-02-05", 20_000, "RUB", card, food, "refund", tag: nil, link: trip)
        repair = try op("2026-01-20", -30_000, "RUB", card, food, "expense", tag: "Ремонт")
        free = try op("2026-01-12", -5_000, "RUB", card, food, "expense", tag: nil)
        try b.period(from: "2026-02-01", to: "2026-02-28", category: food, 50_000)
        try b.period(from: "2025-06-01", to: "2025-06-30", category: food, 700_000)
        try b.run("INSERT INTO period_entry_tag (period_entry_id, tag_id) SELECT 1, id FROM tag WHERE name = 'Поездка'")
        try b.run("INSERT INTO period_entry_tag (period_entry_id, tag_id) SELECT 2, id FROM tag WHERE name = 'Отпуск 2025'")
    }

    func read<T>(_ body: (Database) throws -> T) throws -> T { try b.vault.db.read(body) }
    func write<T>(_ body: (Database) throws -> T) throws -> T { try b.vault.db.write(body) }

    func tagged(_ tag: String) throws -> [Int64] {
        try read { try Int64.fetchAll($0, sql: "SELECT operation_id FROM operation_tag x JOIN tag t ON t.id = x.tag_id WHERE t.name = ? ORDER BY 1", arguments: [tag]) }
    }
}

@Suite struct EventsTests {
    @Test func listTotalsRefundPeriodAndConversion() throws {
        let f = try Fixture()
        let rub = try f.read { try Events.list($0, in: "RUB") }
        // 1000 + 900 (10 $ по 90) − 200 (возврат по связи) + 500 (запись периода)
        let trip = try #require(rub.first { $0.name == "Поездка" })
        #expect(trip.total == "2200.00" && trip.currency == "RUB")
        #expect(trip.opCount == 3 && !trip.monthOnly)
        #expect(trip.firstDate == "2026-01-10" && trip.lastDate == "2026-02-28")
        // в $: 100000/90 + 1000 − 20000/100 + 50000/100 минорных = 2411.11 → 24.11
        let usd = try f.read { try Events.list($0, in: "USD") }
        #expect(usd.first { $0.name == "Поездка" }?.total == "24.11")
        // последняя активность — новые сверху; событие только с записью периода — monthOnly
        #expect(rub.map(\.name) == ["Поездка", "Ремонт", "Отпуск 2025"])
        let vacation = rub[2]
        #expect(vacation.monthOnly && vacation.opCount == 0 && vacation.total == "7000.00")
        #expect(vacation.firstDate == "2025-06-01" && vacation.lastDate == "2025-06-30")
    }

    @Test func detailGroupsByCategoryAndMonth() throws {
        let f = try Fixture()
        let d = try f.read { try Events.detail($0, tag: "Поездка", in: "RUB") }
        #expect(d.summary.total == "2200.00")
        #expect(d.byCategory == [.init(name: "Еда", total: "1300.00"), .init(name: "Такси", total: "900.00")])
        #expect(d.byMonth == [.init(name: "2026-01", total: "1900.00"), .init(name: "2026-02", total: "300.00")])
        #expect(d.ops.map(\.id) == [f.trip, f.taxi, f.refund])
        #expect(d.ops[1].amount == "900.00" && d.ops[1].originalAmount == "10.00" && d.ops[1].originalCurrency == "USD")
        #expect(d.ops[2].amount == "-200.00" && d.ops[2].kind == "refund")
        #expect(throws: APIError.self) { try f.read { try Events.detail($0, tag: "Нет", in: "RUB") } }
    }

    @Test func candidatesFlagOtherEvent() throws {
        let f = try Fixture()
        let c = try f.read { try Events.candidates($0, from: D("2026-01-01"), to: D("2026-01-31"), tag: "Поездка") }
        #expect(c.map(\.id) == [f.trip, f.free, f.taxi, f.repair])   // возврат — не трата
        #expect(c.map(\.event) == ["Поездка", nil, "Поездка", "Ремонт"])
        #expect(c[2].amount == "900.00" && c[2].originalAmount == "10.00" && c[2].originalCurrency == "USD")
    }

    @Test func markAddsRemovesWithinRangeAndUndoes() throws {
        let f = try Fixture()
        let r = try f.write { try Events.mark($0, tag: "Поездка", from: D("2026-01-01"), to: D("2026-01-31"), selected: [f.trip, f.free]) }
        #expect(r.added == [f.free] && r.removed == [f.taxi])
        #expect(try f.tagged("Поездка") == [f.trip, f.free])   // возврат вне диапазона и не трата — не тронут, период тоже
        try f.write { try Events.undo($0, r) }
        #expect(try f.tagged("Поездка") == [f.trip, f.taxi])
    }

    @Test func markRejectsOutOfRangeNonExpenseAndOtherEvent() throws {
        let f = try Fixture()
        let mark = { (selected: Set<Int64>) in try f.write { try Events.mark($0, tag: "Поездка", from: D("2026-01-01"), to: D("2026-01-31"), selected: selected) } }
        #expect(throws: APIError.self) { try mark([f.refund]) }
        do { _ = try mark([f.trip, f.repair]); Issue.record("ожидалась ошибка") } catch let e as APIError {
            #expect(e.code == .conflict && e.message.contains("Ремонт"))
        }
        #expect(throws: APIError.self) { try f.write { try Events.mark($0, tag: "Нет", from: D("2026-01-01"), to: D("2026-01-31"), selected: []) } }
        #expect(try f.tagged("Поездка") == [f.trip, f.taxi])   // ошибки ничего не записали
        #expect(try f.tagged("Ремонт") == [f.repair])
    }

    @Test func tagOpsAddsAndRemoves() throws {
        let f = try Fixture()
        let r = try f.write { try Events.tagOps($0, tag: "Поездка", add: [f.free, f.trip], remove: [f.taxi, f.repair]) }
        #expect(r.added == [f.free] && r.removed == [f.taxi])   // trip уже в событии, repair не в нём
        #expect(try f.tagged("Поездка") == [f.trip, f.free])
        #expect(throws: APIError.self) { try f.write { try Events.tagOps($0, tag: "Поездка", add: [f.repair], remove: []) } }
        #expect(throws: APIError.self) { try f.write { try Events.tagOps($0, tag: "Поездка", add: [f.refund], remove: []) } }
        #expect(throws: APIError.self) { try f.write { try Events.tagOps($0, tag: "Поездка", add: [f.free], remove: [f.free]) } }
        #expect(throws: APIError.self) { try f.write { try Events.tagOps($0, tag: "Поездка", add: [999], remove: []) } }
    }

    @Test func createDelegatesToTags() throws {
        let f = try Fixture()
        let tag = try f.write { try Events.create($0, name: "Свадьба", from: D("2026-05-01"), to: D("2026-05-03"), note: "друзья") }
        #expect(tag == TagInfo(name: "Свадьба", from: "2026-05-01", to: "2026-05-03", note: "друзья"))
        let e = try f.read { try Events.list($0, in: "RUB") }.first { $0.name == "Свадьба" }
        #expect(e?.total == "0.00" && e?.opCount == 0 && !e!.monthOnly && e?.lastDate == "2026-05-03")
    }

    @Test func deleteRemovesEventAndLinks() throws {
        let f = try Fixture()
        try f.write { try Events.delete($0, name: "Поездка") }
        #expect(try f.tagged("Поездка").isEmpty)
        #expect(try f.read { try Events.list($0, in: "RUB") }.map(\.name).contains("Поездка") == false)
        #expect(throws: APIError.self) { try f.write { try Events.delete($0, name: "Поездка") } }
    }
}
