import Foundation

/// Григорианская дата без часового пояса, `YYYY-MM-DD`. Так хранятся все даты в сейфе.
public struct Day: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public var y: Int
    public var m: Int
    public var d: Int

    public init(y: Int, m: Int, d: Int) { (self.y, self.m, self.d) = (y, m, d) }

    public init(_ text: String) throws {
        let p = text.split(separator: "-").compactMap { Int($0) }
        guard text.count == 10, p.count == 3, (1...12).contains(p[1]), p[2] >= 1 else {
            throw APIError(.badInput, "Ожидалась дата YYYY-MM-DD: \(text)")
        }
        self.init(y: p[0], m: p[1], d: p[2])
        guard d <= daysInMonth else { throw APIError(.badInput, "Нет такой даты: \(text)") }
    }

    public init(from decoder: Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }

    public static func < (a: Day, b: Day) -> Bool { (a.y, a.m, a.d) < (b.y, b.m, b.d) }

    public var text: String { String(format: "%04d-%02d-%02d", y, m, d) }
    public var description: String { text }
    /// `YYYY-MM`
    public var month: String { String(format: "%04d-%02d", y, m) }

    public var daysInMonth: Int {
        switch m {
        case 2: (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Первое число месяца, сдвинутого на `offset` месяцев.
    public func monthStart(_ offset: Int = 0) -> Day {
        let index = y * 12 + (m - 1) + offset
        return Day(y: index / 12, m: index % 12 + 1, d: 1)
    }

    public var monthEnd: Day { Day(y: y, m: m, d: daysInMonth) }
    public var next: Day { d < daysInMonth ? Day(y: y, m: m, d: d + 1) : monthStart(1) }
    public var previous: Day { d > 1 ? Day(y: y, m: m, d: d - 1) : monthStart(-1).monthEnd }
}
