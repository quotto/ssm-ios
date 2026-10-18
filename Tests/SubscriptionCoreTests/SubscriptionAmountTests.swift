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
        XCTAssertEqual(try SubscriptionAmount.parse("1000000.00", currency: .usd).minorUnits, 100_000_000)
        XCTAssertThrowsError(try SubscriptionAmount.parse("1000000.01", currency: .usd))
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
        let amount = try SubscriptionAmount(minorUnits: 100_000_000, currency: .usd)
        let subscription = Subscription(name: "maximum", cycle: .monthly, amount: amount)
        XCTAssertEqual(
            try subscription.monthlyYen(exchangeRate: Int64.max),
            Decimal(string: "9223372036854775807000000", locale: Locale(identifier: "en_US_POSIX"))!
        )
    }

    func testCategoryColorsUseTheStandardPaletteAndNormalizeHexCase() throws {
        XCTAssertEqual(try Category(name: "動画", color: "#42a5f5").color, "#42A5F5")
        XCTAssertThrowsError(try Category(name: "独自", color: "#123456"))
        XCTAssertThrowsError(try Category(name: "形式不正", color: "42A5F5"))
    }

    func testSummaryGroupsActiveItemsAndConvertsBeforePeriodRounding() throws {
        let video = try Category(name: "動画", color: "#EF5350")
        let music = try Category(name: "音楽", color: "#EC407A")
        let items = [
            Subscription(name: "動画A", cycle: .monthly, amount: try .init(minorUnits: 1_200, currency: .jpy), categoryID: video.id),
            Subscription(name: "動画B", cycle: .monthly, amount: try .init(minorUnits: 500, currency: .jpy), categoryID: video.id),
            Subscription(name: "音楽", cycle: .annual, amount: try .init(minorUnits: 1_200, currency: .usd), categoryID: music.id),
            Subscription(name: "停止中", cycle: .monthly, amount: try .init(minorUnits: 9_999, currency: .jpy), status: .inactive),
        ]

        let monthly = try SummaryCalculator.calculate(subscriptions: items, categories: [video, music], period: .monthly, exchangeRate: 160)
        let annual = try SummaryCalculator.calculate(subscriptions: items, categories: [video, music], period: .annual, exchangeRate: 160)

        XCTAssertEqual(monthly.totalYen, 1_860)
        XCTAssertEqual(monthly.categories.map(\.name), ["動画", "音楽"])
        XCTAssertEqual(annual.totalYen, 22_320)
        XCTAssertEqual(monthly.categories.first?.subscriptionIDs.count, 2)
    }

    func testSummaryChartGroupsItemsAfterSeventhAndKeepsOtherDistinctFromUncategorized() throws {
        let categories = try (0..<8).map { index in
            try Category(name: "カテゴリ\(index)", color: Category.colors[index])
        }
        let items = try categories.enumerated().map { index, category in
            Subscription(name: "登録\(index)", cycle: .monthly, amount: try .init(minorUnits: Int64(100 - index), currency: .jpy), categoryID: category.id)
        } + [Subscription(name: "カテゴリなし", cycle: .monthly, amount: try .init(minorUnits: 1, currency: .jpy))]

        let result = try SummaryCalculator.calculate(subscriptions: items, categories: categories, period: .monthly, exchangeRate: 160)
        let chart = result.chartCategories

        XCTAssertEqual(chart.count, 8)
        XCTAssertEqual(chart.last?.name, "その他")
        XCTAssertEqual(chart.last?.amountYen, 94)
        XCTAssertNotEqual(chart.first?.id, chart.last?.id)
    }

    func testSummaryRejectsDuplicateCategoryIdentifiersInsteadOfReturningPartialTotals() throws {
        let id = UUID()
        let first = try Category(id: id, name: "一つ目", color: "#EF5350")
        let duplicate = try Category(id: id, name: "二つ目", color: "#EC407A")

        XCTAssertThrowsError(try SummaryCalculator.calculate(
            subscriptions: [],
            categories: [first, duplicate],
            period: .monthly,
            exchangeRate: 160
        ))
    }
}
