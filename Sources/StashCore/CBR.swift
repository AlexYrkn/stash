import Foundation
import GRDB

/// Курсы ЦБ РФ: доллар (Е4) и юань (И18). Сетевой вызов — в приложении; здесь адрес, разбор ответа и запись в `fx_rate`.
public enum CBR {
    /// Валюты, которые грузит автоматика, и их коды в справочнике ЦБ.
    public static let codes = ["USD": "R01235", "CNY": "R01375"]

    /// `XML_dynamic.asp`: динамика курса валюты за [from, to].
    public static func url(_ currency: String = "USD", from: Day, to: Day) -> URL {
        let f = { (d: Day) in String(format: "%02d/%02d/%04d", d.d, d.m, d.y) }
        return URL(string: "https://www.cbr.ru/scripts/XML_dynamic.asp?date_req1=\(f(from))&date_req2=\(f(to))&VAL_NM_RQ=\(codes[currency]!)")!
    }

    /// `ValCurs/Record[@Date="DD.MM.YYYY"]`: `Value` с запятой, делённый на `Nominal`. Кодировку (windows-1251)
    /// берёт из пролога XML сам `XMLParser`. Пустой диапазон даёт пустой массив.
    public static func parse(_ data: Data) throws -> [(day: Day, rate: Decimal)] {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        let parsed = parser.parse()
        if let failure = reader.failure { throw failure }
        guard parsed else {
            throw APIError(.badInput, "Ответ ЦБ не разобрать: \(parser.parserError?.localizedDescription ?? "неизвестная ошибка")")
        }
        guard reader.sawRoot else { throw APIError(.badInput, "Ответ ЦБ: нет корня ValCurs") }
        return reader.rates
    }

    /// Какие даты надо подтянуть: от дня после последнего курса валюты до `today`. Курсов нет — от самой ранней даты
    /// в сейфе (операции, сверки, записи периодов, любые курсы); сейф пуст — только `today`. `nil` — курс уже свежий.
    public static func missingRange(_ db: Database, _ currency: String = "USD", today: Day) throws -> (from: Day, to: Day)? {
        let last = try String.fetchOne(db, sql: "SELECT MAX(date) FROM fx_rate WHERE currency = ?", arguments: [currency])
        let from: Day
        if let last {
            from = try Day(last).next
        } else {
            let earliest = try String.fetchOne(db, sql: """
                SELECT MIN(d) FROM (
                    SELECT MIN(date) AS d FROM operation
                    UNION ALL SELECT MIN(date) FROM balance_snapshot
                    UNION ALL SELECT MIN(from_date) FROM period_entry
                    UNION ALL SELECT MIN(date) FROM fx_rate
                )
                """)
            from = try min(earliest.map { try Day($0) } ?? today, today)
        }
        return from <= today ? (from, today) : nil
    }

    /// Пишет только отсутствующие для валюты даты (чужие курсы не перезаписывает), `batch_id` пуст. Возвращает число вставленных.
    @discardableResult
    public static func store(_ db: Database, _ rates: [(day: Day, rate: Decimal)], currency: String = "USD") throws -> Int {
        var inserted = 0
        for r in rates {
            try db.execute(
                sql: "INSERT OR IGNORE INTO fx_rate (date, currency, rate) VALUES (?, ?, ?)",
                arguments: [r.day.text, currency, NSDecimalNumber(decimal: r.rate).doubleValue])
            inserted += db.changesCount
        }
        return inserted
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var rates: [(day: Day, rate: Decimal)] = []
        var sawRoot = false
        var failure: APIError?

        private var day: Day?
        private var nominal: Decimal?
        private var value: Decimal?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            text = ""
            switch name {
            case "ValCurs": sawRoot = true
            case "Record":
                (nominal, value) = (nil, nil)
                do { day = try Self.day(attributes["Date"] ?? "") } catch let e as APIError { fail(parser, e) } catch {}
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "Nominal": nominal = Decimal(string: content)
            case "Value": value = Decimal(string: content.replacingOccurrences(of: ",", with: "."))
            case "Record":
                guard let day, let nominal, let value, nominal > 0, value > 0 else {
                    return fail(parser, APIError(.badInput, "Ответ ЦБ: запись курса без даты, номинала или значения (\(day?.text ?? "?"))"))
                }
                rates.append((day, value / nominal))
            default: break
            }
        }

        private func fail(_ parser: XMLParser, _ error: APIError) {
            failure = failure ?? error
            parser.abortParsing()
        }

        /// `DD.MM.YYYY`.
        private static func day(_ text: String) throws -> Day {
            let p = text.split(separator: ".").compactMap { Int($0) }
            guard text.count == 10, p.count == 3 else { throw APIError(.badInput, "Ответ ЦБ: дата записи «\(text)», ждали DD.MM.YYYY") }
            return try Day(String(format: "%04d-%02d-%02d", p[2], p[1], p[0]))
        }
    }
}
