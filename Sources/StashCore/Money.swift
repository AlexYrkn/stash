import Foundation

/// Деньги на границе с внешним миром — десятичная строка (`"-1234.50"`), внутри — `amount_minor` целым (Р7).
/// `Double` в суммах не бывает: строка разбирается посимвольно.
public enum Money {
    /// `"-1234.5"` при scale 2 → `-123450`. Больше знаков после точки, чем scale, — ошибка, а не округление.
    public static func parse(_ text: String, scale: Int) throws -> Int64 {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        var negative = false
        if s.first == "-" || s.first == "+" { negative = s.first == "-"; s = s.dropFirst() }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else {
            throw APIError(.badInput, "Сумма — десятичное число с точкой: \(text)")
        }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard parts.count == 1 || !fraction.isEmpty else { throw APIError(.badInput, "Сумма — десятичное число с точкой: \(text)") }
        guard fraction.count <= scale else {
            throw APIError(.badInput, "Больше \(scale) знаков после точки: \(text)")
        }
        let digits = parts[0] + fraction + String(repeating: "0", count: scale - fraction.count)
        guard let value = Int64(digits) else { throw APIError(.badInput, "Слишком большая сумма: \(text)") }
        return negative ? -value : value
    }

    /// `-123450` при scale 2 → `"-1234.50"`.
    public static func format(_ minor: Int64, scale: Int) -> String {
        let sign = minor < 0 ? "-" : ""
        let digits = String(minor.magnitude)
        guard scale > 0 else { return sign + digits }
        let padded = String(repeating: "0", count: max(0, scale + 1 - digits.count)) + digits
        return sign + padded.dropLast(scale) + "." + padded.suffix(scale)
    }
}
