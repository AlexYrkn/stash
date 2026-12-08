import Foundation
import GRDB
import Testing
@testable import StashCore

/// Курс ЦБ: адрес, разбор, диапазон дозагрузки, запись. Структура фикстуры — как у живого ответа `XML_dynamic.asp`, числа выдуманные.
@Suite struct CBRTests {
    /// Живой ответ — windows-1251 (в прологе), `Value` с запятой. Вторая запись — с `Nominal` 10, как бывает у других валют.
    /// Кириллица в атрибуте проверяет, что байты читаются в заявленной кодировке.
    private func fixture(_ records: String? = nil) -> Data {
        let body = records ?? """
        <Record Date="01.12.2026" Id="R01235"><Nominal>1</Nominal><Value>82,3692</Value><VunitRate>82,3692</VunitRate></Record>
        <Record Date="02.12.2026" Id="R01235"><Nominal>10</Nominal><Value>823,1000</Value><VunitRate>82,31</VunitRate></Record>
        <Record Date="05.12.2026" Id="R01235"><Nominal>1</Nominal><Value>80,0000</Value><VunitRate>80</VunitRate></Record>
        """
        let xml = """
        <?xml version="1.0" encoding="windows-1251"?><ValCurs ID="R01235" DateRange1="01.12.2026" DateRange2="05.12.2026" name="Курс доллара">\(body)</ValCurs>
        """
        return xml.data(using: .windowsCP1251)!
    }

    // MARK: URL, разбор

    @Test func urlHasRussianDateFormatAndUSDCode() {
        let url = CBR.url(from: D("2026-01-05"), to: D("2026-12-31"))
        #expect(url.absoluteString ==
            "https://www.cbr.ru/scripts/XML_dynamic.asp?date_req1=05/01/2026&date_req2=31/12/2026&VAL_NM_RQ=R01235")
    }

    @Test func parsesCommaDecimalsNominalAndWindows1251() throws {
        let rates = try CBR.parse(fixture())
        #expect(rates.map(\.day) == [D("2026-12-01"), D("2026-12-02"), D("2026-12-05")])
        #expect(rates.map(\.rate) == [Decimal(string: "82.3692")!, Decimal(string: "82.31")!, Decimal(80)])
    }

    @Test func emptyRangeParsesToEmptyList() throws {
        #expect(try CBR.parse(fixture("")).isEmpty)
    }

    @Test func rejectsGarbage() {
        #expect(throws: APIError.self) { try CBR.parse(Data("<html><body>Bad gateway</body></html>".utf8)) }
        #expect(throws: APIError.self) { try CBR.parse(Data("not xml".utf8)) }
        #expect(throws: APIError.self) { try CBR.parse(fixture("<Record Date=\"1.12.2026\"><Nominal>1</Nominal><Value>1,0</Value></Record>")) }
        #expect(throws: APIError.self) { try CBR.parse(fixture("<Record Date=\"01.12.2026\"><Nominal>0</Nominal><Value>1,0</Value></Record>")) }
        #expect(throws: APIError.self) { try CBR.parse(fixture("<Record Date=\"01.12.2026\"><Nominal>1</Nominal></Record>")) }
    }

    // MARK: диапазон

    private func range(_ b: Book, today: String = "2026-12-05") throws -> (from: Day, to: Day)? {
        try b.vault.db.read { try CBR.missingRange($0, today: D(today)) }
    }

    @Test func rangeStartsAfterLastUSDRate() throws {
        let t = try TempStore(); let b = try Book(t.store)
        try b.fx("2026-11-20", 80)
        try b.fx("2026-12-01", 81)
        try b.fx("2026-12-04", 82)
        let r = try range(b)
        #expect(r?.from == D("2026-12-05") && r?.to == D("2026-12-05"))
    }

    @Test func rangeIgnoresOtherCurrencyRates() throws {
        let t = try TempStore(); let b = try Book(t.store)
        try b.fx("2026-12-01", 81)
        try b.run("INSERT INTO fx_rate (date, currency, rate) VALUES ('2026-12-04', 'BTC', 5000000)")
        let r = try range(b)
        #expect(r?.from == D("2026-12-02") && r?.to == D("2026-12-05"))
    }

    @Test func rangeWithoutUSDStartsAtEarliestRecord() throws {
        let t = try TempStore(); let b = try Book(t.store)
        let acc = try b.account("Карта")
        try b.op("2026-10-15", -100, account: acc, kind: "expense")
        try b.snapshot(acc, "2026-09-30", 1000)
        let cat = try b.category("Еда", "expense")
        try b.period(from: "2026-08-01", to: "2026-08-31", category: cat, 500)
        let r = try range(b)
        #expect(r?.from == D("2026-08-01") && r?.to == D("2026-12-05"))
    }

    @Test func rangeWithoutUSDCountsOtherFXAndEmptyVault() throws {
        let t = try TempStore(); let b = try Book(t.store)
        let empty = try range(b)
        #expect(empty?.from == D("2026-12-05") && empty?.to == D("2026-12-05"))

        try b.run("INSERT INTO fx_rate (date, currency, rate) VALUES ('2026-07-01', 'BTC', 5000000)")
        let r = try range(b)
        #expect(r?.from == D("2026-07-01"))
    }

    @Test func rangeIsNilWhenUpToDate() throws {
        let t = try TempStore(); let b = try Book(t.store)
        try b.fx("2026-12-05", 80)
        #expect(try range(b) == nil)
        try b.fx("2026-12-09", 80)
        #expect(try range(b) == nil)  // курс на будущую дату (ЦБ публикует вперёд)
    }

    // MARK: запись

    @Test func storeInsertsOnlyMissingDatesAndNeverOverwrites() throws {
        let t = try TempStore(); let b = try Book(t.store)
        try b.fx("2026-12-02", 99.5)
        let rates = try CBR.parse(fixture())
        let inserted = try b.vault.db.write { try CBR.store($0, rates) }
        #expect(inserted == 2)
        try b.vault.db.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT date, rate, currency, batch_id FROM fx_rate ORDER BY date")
            #expect(rows.map { $0["date"] as String } == ["2026-12-01", "2026-12-02", "2026-12-05"])
            #expect(rows.map { $0["rate"] as Double } == [82.3692, 99.5, 80])
            #expect(rows.allSatisfy { ($0["currency"] as String) == "USD" && ($0["batch_id"] as Int64?) == nil })
        }
        #expect(try b.vault.db.write { try CBR.store($0, rates) } == 0)
    }

    @Test func storedRateReadsBackThroughLedger() throws {
        let t = try TempStore(); let b = try Book(t.store)
        _ = try b.vault.db.write { try CBR.store($0, CBR.parse(fixture())) }
        #expect(try b.ledger { try $0.rate("USD", on: D("2026-12-03")) } == 82.31)
    }
}
