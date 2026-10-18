import Foundation

public enum BillingCycle: String, CaseIterable, Sendable {
    case monthly = "MONTHLY"
    case annual = "ANNUAL"
}

public enum Currency: String, CaseIterable, Sendable {
    case jpy = "JPY"
    case usd = "USD"
}

public enum SubscriptionStatus: String, CaseIterable, Sendable {
    case active = "ACTIVE"
    case inactive = "INACTIVE"
}

public enum DomainValidationError: Error, Equatable, LocalizedError {
    case invalidName
    case controlCharacter
    case invalidAmount
    case amountTooLarge
    case invalidExchangeRate
    case calculationTooLarge
    case invalidCategoryColor

    public var errorDescription: String? {
        switch self {
        case .invalidName: "名称は1〜100文字で入力してください"
        case .controlCharacter: "制御文字は入力できません"
        case .invalidAmount: "金額の形式が正しくありません"
        case .amountTooLarge: "金額が上限を超えています"
        case .invalidExchangeRate: "換算レートは1以上の整数を入力してください"
        case .calculationTooLarge: "計算結果が大きすぎます"
        case .invalidCategoryColor: "カテゴリカラーが不正です"
        }
    }
}

public struct ValidatedName: Equatable, Sendable {
    public let value: String

    public init(_ input: String) throws {
        let scalars = Array(input.unicodeScalars)
        guard !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw DomainValidationError.controlCharacter
        }
        guard scalars.first.map(Self.isWhitespace) != true else { throw DomainValidationError.invalidName }
        let end = scalars.lastIndex(where: { !Self.isWhitespace($0) }).map { $0 + 1 } ?? 0
        let normalized = String(String.UnicodeScalarView(scalars[..<end]))
        guard !normalized.isEmpty, normalized.unicodeScalars.count <= 100 else {
            throw DomainValidationError.invalidName
        }
        value = normalized
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.value == 0xFEFF
    }
}

public struct SubscriptionAmount: Equatable, Sendable {
    public static let maxJPY: Int64 = 100_000_000
    public static let maxUSDCents: Int64 = 10_000_000_000

    public let minorUnits: Int64
    public let currency: Currency

    public init(minorUnits: Int64, currency: Currency) throws {
        let max = currency == .jpy ? Self.maxJPY : Self.maxUSDCents
        guard minorUnits >= 0 else { throw DomainValidationError.invalidAmount }
        guard minorUnits <= max else { throw DomainValidationError.amountTooLarge }
        self.minorUnits = minorUnits
        self.currency = currency
    }

    public static func parse(_ input: String, currency: Currency) throws -> Self {
        let pattern = currency == .jpy ? #"^[0-9]+$"# : #"^[0-9]+(?:\.[0-9]{1,2})?$"#
        guard input.range(of: pattern, options: .regularExpression) != nil else {
            throw DomainValidationError.invalidAmount
        }
        if currency == .jpy {
            guard let value = Int64(input) else { throw DomainValidationError.amountTooLarge }
            return try Self(minorUnits: value, currency: currency)
        }
        let parts = input.split(separator: ".", omittingEmptySubsequences: false)
        guard let dollars = Int64(parts[0]) else { throw DomainValidationError.amountTooLarge }
        let fractional: Int64
        if parts.count == 1 { fractional = 0 }
        else if parts[1].count == 1 { fractional = Int64(parts[1])! * 10 }
        else { fractional = Int64(parts[1])! }
        let (whole, overflow1) = dollars.multipliedReportingOverflow(by: 100)
        let (total, overflow2) = whole.addingReportingOverflow(fractional)
        guard !overflow1, !overflow2 else { throw DomainValidationError.amountTooLarge }
        return try Self(minorUnits: total, currency: currency)
    }

    public var inputString: String {
        if currency == .jpy { return String(minorUnits) }
        return "\(minorUnits / 100).\(String(format: "%02lld", minorUnits % 100))"
    }
}

public struct Subscription: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var cycle: BillingCycle
    public var amount: SubscriptionAmount
    public var categoryID: UUID?
    public var status: SubscriptionStatus

    public init(
        id: UUID = UUID(),
        name: String,
        cycle: BillingCycle,
        amount: SubscriptionAmount,
        categoryID: UUID? = nil,
        status: SubscriptionStatus = .active
    ) {
        self.id = id
        self.name = name
        self.cycle = cycle
        self.amount = amount
        self.categoryID = categoryID
        self.status = status
    }

    public func monthlyYen(exchangeRate: Int64) throws -> Decimal {
        let yen = try convertedYen(exchangeRate: exchangeRate)
        return cycle == .monthly ? yen : ceil(yen / 12)
    }

    public func annualYen(exchangeRate: Int64) throws -> Decimal {
        let yen = try convertedYen(exchangeRate: exchangeRate)
        return cycle == .annual ? yen : yen * 12
    }

    private func convertedYen(exchangeRate: Int64) throws -> Decimal {
        guard exchangeRate > 0 else { throw DomainValidationError.invalidExchangeRate }
        guard amount.currency == .jpy else {
            return ceil(Decimal(amount.minorUnits) * Decimal(exchangeRate) / 100)
        }
        return Decimal(amount.minorUnits)
    }
}

private func ceil(_ value: Decimal) -> Decimal {
    var value = value
    var result = Decimal()
    NSDecimalRound(&result, &value, 0, .up)
    return result
}

public struct Category: Equatable, Identifiable, Sendable {
    public static let colors = [
        "#78909C", "#29B6F6", "#42A5F5", "#26C6DA", "#26A69A", "#43A047", "#66BB6A", "#9CCC65",
        "#5C6BC0", "#7E57C2", "#AB47BC", "#EC407A", "#8D6E63", "#FFCA28", "#FFA726", "#EF5350",
    ]

    public let id: UUID
    public var name: String
    public var color: String

    public init(id: UUID = UUID(), name: String, color: String) throws {
        let normalizedColor = color.uppercased()
        guard Self.colors.contains(normalizedColor) else { throw DomainValidationError.invalidCategoryColor }
        self.id = id
        self.name = try ValidatedName(name).value
        self.color = normalizedColor
    }
}

public enum DefaultCategories {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let color: String
    }

    public static let all: [Entry] = [
        .init(name: "動画配信", color: "#EF5350"),
        .init(name: "音楽配信", color: "#EC407A"),
        .init(name: "ゲーム", color: "#AB47BC"),
        .init(name: "クラウドストレージ", color: "#5C6BC0"),
        .init(name: "コミュニケーション", color: "#42A5F5"),
        .init(name: "電子書籍・オーディオブック", color: "#26C6DA"),
        .init(name: "教育", color: "#26A69A"),
        .init(name: "ニュース・雑誌", color: "#66BB6A"),
        .init(name: "仕事・業務ツール", color: "#7E57C2"),
        .init(name: "クリエイティブ制作", color: "#FFCA28"),
        .init(name: "AIアシスタント", color: "#9CCC65"),
        .init(name: "セキュリティ・VPN", color: "#FFA726"),
        .init(name: "健康・フィットネス", color: "#8D6E63"),
        .init(name: "ファイナンス", color: "#29B6F6"),
        .init(name: "開発者ツール", color: "#43A047"),
        .init(name: "その他", color: "#78909C"),
    ]
}
