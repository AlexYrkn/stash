import Testing
@testable import StashCore

@Suite struct MoneyTests {
    @Test func parseScale2() throws {
        #expect(try Money.parse("1234.50", scale: 2) == 123_450)
        #expect(try Money.parse("-1234.5", scale: 2) == -123_450)
        #expect(try Money.parse("+7", scale: 2) == 700)
        #expect(try Money.parse("-0.05", scale: 2) == -5)
        #expect(try Money.parse(" 10.00 ", scale: 2) == 1_000)
        #expect(try Money.parse("0", scale: 2) == 0)
    }

    @Test func parseScale0And8() throws {
        #expect(try Money.parse("1500", scale: 0) == 1_500)
        #expect(try Money.parse("-3", scale: 0) == -3)
        #expect(try Money.parse("0.00000001", scale: 8) == 1)
        #expect(try Money.parse("1.5", scale: 8) == 150_000_000)
    }

    @Test func tooManyFractionDigitsIsAnError() {
        #expect(throws: APIError.self) { try Money.parse("1.234", scale: 2) }
        #expect(throws: APIError.self) { try Money.parse("1.5", scale: 0) }
        #expect(throws: APIError.self) { try Money.parse("0.000000001", scale: 8) }
    }

    @Test func malformedIsAnError() {
        for text in ["", "abc", "1,5", ".5", "1.", "--1", "1.2.3", "٣"] {
            #expect(throws: APIError.self, "\(text)") { try Money.parse(text, scale: 2) }
        }
        #expect(throws: APIError.self) { try Money.parse("99999999999999999999", scale: 2) }
    }

    @Test func format() {
        #expect(Money.format(123_450, scale: 2) == "1234.50")
        #expect(Money.format(-123_450, scale: 2) == "-1234.50")
        #expect(Money.format(-5, scale: 2) == "-0.05")
        #expect(Money.format(0, scale: 2) == "0.00")
        #expect(Money.format(1_500, scale: 0) == "1500")
        #expect(Money.format(-3, scale: 0) == "-3")
        #expect(Money.format(1, scale: 8) == "0.00000001")
        #expect(Money.format(Int64.min, scale: 2) == "-92233720368547758.08")
    }

    @Test func roundTrip() throws {
        for (minor, scale) in [(Int64(0), 2), (1, 2), (-99, 2), (123_456_789, 8), (-42, 0), (Int64.max, 6)] {
            #expect(try Money.parse(Money.format(minor, scale: scale), scale: scale) == minor)
        }
    }
}
