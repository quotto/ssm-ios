import XCTest
@testable import SubscriptionCore

final class SubscriptionAmountTests: XCTestCase {
    func testJPYAcceptsAsciiIntegerWithinLimit() throws {
        XCTAssertEqual(try SubscriptionAmount.parse("0", currency: .jpy).minorUnits, 0)
        XCTAssertEqual(try SubscriptionAmount.parse("100000000", currency: .jpy).minorUnits, 100_000_000)
        XCTAssertThrowsError(try SubscriptionAmount.parse("100000001", currency: .jpy))
        XCTAssertThrowsError(try SubscriptionAmount.parse("１", currency: .jpy))
        XCTAssertThrowsError(try SubscriptionAmount.parse("1.0", currency: .jpy))
        XCTAssertThrowsError(try SubscriptionAmount.parse("-1", currency: .jpy))
    }

    func testUSDIsParsedAsCentsWithoutFloatingPoint() throws {
        XCTAssertEqual(try SubscriptionAmount.parse("12", currency: .usd).minorUnits, 1_200)
        XCTAssertEqual(try SubscriptionAmount.parse("12.3", currency: .usd).minorUnits, 1_230)
        XCTAssertEqual(try SubscriptionAmount.parse("12.34", currency: .usd).minorUnits, 1_234)
        XCTAssertThrowsError(try SubscriptionAmount.parse(".5", currency: .usd))
        XCTAssertThrowsError(try SubscriptionAmount.parse("12.", currency: .usd))
        XCTAssertThrowsError(try SubscriptionAmount.parse("12.345", currency: .usd))
        XCTAssertThrowsError(try SubscriptionAmount.parse("100000000.01", currency: .usd))
    }

    func testFormattingPreservesUSDTrailingZero() throws {
        XCTAssertEqual(try SubscriptionAmount(minorUnits: 1_230, currency: .usd).inputString, "12.30")
        XCTAssertEqual(try SubscriptionAmount(minorUnits: 12, currency: .usd).inputString, "0.12")
        XCTAssertEqual(try SubscriptionAmount(minorUnits: 12_000, currency: .jpy).inputString, "12000")
    }

    func testNamesCountUnicodeScalarsAndNormalizeTrailingWhitespace() throws {
        XCTAssertEqual(try ValidatedName("😀" + String(repeating: "a", count: 99)).value.count, 100)
        XCTAssertThrowsError(try ValidatedName(String(repeating: "😀", count: 101)))
        XCTAssertEqual(try ValidatedName("動画  ").value, "動画")
        XCTAssertThrowsError(try ValidatedName(" 動画"))
        XCTAssertThrowsError(try ValidatedName("動画\n"))
        XCTAssertThrowsError(try ValidatedName("\u{FEFF}動画"))
    }

    func testBillingCycleConversionsRoundUpAfterCurrencyConversion() throws {
        let monthlyUSD = Subscription(name: "monthly", cycle: .monthly, amount: try .init(minorUnits: 1, currency: .usd))
        let annualUSD = Subscription(name: "annual", cycle: .annual, amount: try .init(minorUnits: 1, currency: .usd))
        XCTAssertEqual(try monthlyUSD.monthlyYen(exchangeRate: 160), 2)
        XCTAssertEqual(try monthlyUSD.annualYen(exchangeRate: 160), 24)
        XCTAssertEqual(try annualUSD.monthlyYen(exchangeRate: 160), 1)
        XCTAssertEqual(try annualUSD.annualYen(exchangeRate: 160), 2)
    }

    func testCalculationUsesExactIntegerArithmeticAtInt64ExchangeRate() throws {
        let amount = try SubscriptionAmount(minorUnits: 10_000_000_000, currency: .usd)
        let subscription = Subscription(name: "maximum", cycle: .monthly, amount: amount)
        XCTAssertEqual(
            try subscription.monthlyYen(exchangeRate: Int64.max),
            Decimal(string: "922337203685477580700000000", locale: Locale(identifier: "en_US_POSIX"))!
        )
    }

    func testCategoryColorsUseTheStandardPaletteAndNormalizeHexCase() throws {
        XCTAssertEqual(try Category(name: "動画", color: "#42a5f5").color, "#42A5F5")
        XCTAssertThrowsError(try Category(name: "独自", color: "#123456"))
        XCTAssertThrowsError(try Category(name: "形式不正", color: "42A5F5"))
    }
}
