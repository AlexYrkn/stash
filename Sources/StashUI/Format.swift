import Foundation
import StashCore

/// Показ денег и процентов. Ядро отдаёт суммы десятичными строками (Д1), здесь — только оформление.
enum Fmt {
    static func symbol(_ currency: String) -> String {
        switch currency { case "RUB": "₽"; case "USD": "$"; default: currency }
    }

    /// `"-1234567.89"` → `"−1 234 568 ₽"` (без копеек) или с копейками при `cents`.
    static func money(_ text: String, _ currency: String, cents: Bool = false, sign: Bool = false) -> String {
        guard let value = Decimal(string: text) else { return text }
        let style = Decimal.FormatStyle.number
            .grouping(.automatic)
            .precision(.fractionLength(cents ? 2 : 0))
            .sign(strategy: sign ? .always(includingZero: false) : .automatic)
            .locale(Locale(identifier: "ru_RU"))
        return value.formatted(style).replacingOccurrences(of: "-", with: "−") + " " + symbol(currency)
    }

    /// Компактно для осей и плиток: `1,2 млн ₽`, `850 тыс ₽`.
    static func compact(_ text: String, _ currency: String) -> String {
        guard let value = Decimal(string: text) else { return text }
        let d = NSDecimalNumber(decimal: value).doubleValue
        let a = abs(d)
        let (v, unit) = a >= 1_000_000 ? (d / 1_000_000, " млн") : a >= 10_000 ? (d / 1_000, " тыс") : (d, "")
        let digits = a >= 1_000_000 ? 1 : 0
        return v.formatted(.number.precision(.fractionLength(digits)).locale(Locale(identifier: "ru_RU")))
            .replacingOccurrences(of: "-", with: "−") + unit + " " + symbol(currency)
    }

    /// `"38.2"` → `"38,2 %"`.
    static func percent(_ text: String?) -> String {
        guard let text else { return "—" }
        return text.replacingOccurrences(of: ".", with: ",").replacingOccurrences(of: "-", with: "−") + " %"
    }

    /// Для графиков: десятичная строка → `Double` (только отрисовка, не деньги в расчётах).
    static func plot(_ text: String?) -> Double {
        text.flatMap { Decimal(string: $0) }.map { NSDecimalNumber(decimal: $0).doubleValue } ?? 0
    }

    static func day(_ day: Day, year: Bool = false) -> String {
        day.date.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "ru_RU")).year(year ? .defaultDigits : .omitted))
    }

    static func period(_ from: Day, _ to: Day) -> String {
        from.y == to.y ? "\(day(from)) – \(day(to, year: true))" : "\(day(from, year: true)) – \(day(to, year: true))"
    }

    /// Цена за единицу: до двух знаков, у мелких (< 10) — до четырёх, без лишних нулей. `"1.920395"` → `"1,9204 ₽"`.
    static func price(_ value: Decimal, _ currency: String) -> String {
        let digits = abs(value) < 10 ? 4 : 2
        return value.formatted(.number.precision(.fractionLength(0...digits)).locale(Locale(identifier: "ru_RU")))
            .replacingOccurrences(of: "-", with: "−") + " " + symbol(currency)
    }

    /// Количество: целые с разрядами; доли — 8 знаков у мелких, 4 от единицы, 2 от тысячи (точное — у агента).
    /// `"0.01405514"` → `"0,01405514"`, `"1100.71079499"` → `"1 100,71"`.
    static func quantity(_ text: String) -> String {
        guard let value = Decimal(string: text) else { return text }
        let digits = abs(value) >= 1000 ? 2 : abs(value) >= 1 ? 4 : 8
        return value.formatted(.number.precision(.fractionLength(0...digits)).locale(Locale(identifier: "ru_RU")))
    }

    /// Доля в процентах с одним знаком: `12.345` → `"12,3 %"`.
    static func share(_ value: Decimal) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier: "ru_RU"))).replacingOccurrences(of: "-", with: "−") + " %"
    }

    static let accountClass: [String: String] = [
        "cash": "Наличные", "bank": "Карты и банки", "deposit": "Вклады", "bonds": "Облигации",
        "fx_bonds": "Валютные облигации", "stocks": "Акции", "fund": "Фонды", "money_market": "Денежный рынок", "crypto": "Крипта",
        Schema.stablecoinAssetClass: "Стейблкоины", "receivable": "Мне должны", "other": "Прочее",
    ]
}

/// Русское число: `plural(3, "счёт", "счёта", "счетов")` → «счёта».
func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let (a, b) = (n % 10, n % 100)
    return (11...14).contains(b) ? many : a == 1 ? one : (2...4).contains(a) ? few : many
}

func plural(_ n: Int, _ forms: [String]) -> String { plural(n, forms[0], forms[1], forms[2]) }
