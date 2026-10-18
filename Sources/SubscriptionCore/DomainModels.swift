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

public enum SummaryPeriod: String, CaseIterable, Sendable {
    case monthly
    case annual

    public var title: String { self == .monthly ? "月額" : "年額" }
}

public enum DomainValidationError: Error, Equatable, LocalizedError {
    case invalidName
    case controlCharacter
    case invalidAmount
    case amountTooLarge
    case invalidExchangeRate
    case calculationTooLarge
    case invalidCategoryColor
    case invalidCategoryReference
    case summaryCalculationFailed
    case invalidPreset

    public var errorDescription: String? {
        switch self {
        case .invalidName: "名称は1〜100文字で入力してください"
        case .controlCharacter: "制御文字は入力できません"
        case .invalidAmount: "金額の形式が正しくありません"
        case .amountTooLarge: "金額が上限を超えています"
        case .invalidExchangeRate: "換算レートは1以上の整数を入力してください"
        case .calculationTooLarge: "計算結果が大きすぎます"
        case .invalidCategoryColor: "カテゴリカラーが不正です"
        case .invalidCategoryReference: "登録データのカテゴリを読み込めません。再読み込みしてください"
        case .summaryCalculationFailed: "合計を計算できませんでした。再試行してください"
        case .invalidPreset: "プリセットデータが不正です"
        }
    }
}

public struct SummaryCategory: Equatable, Hashable, Identifiable, Sendable {
    public let categoryID: UUID?
    public let name: String
    public let amountYen: Decimal
    public let subscriptionIDs: [UUID]

    public var id: String {
        if let categoryID { return categoryID.uuidString }
        return name == "その他" ? "other" : "uncategorized"
    }
}

public struct SummarySnapshot: Equatable, Sendable {
    public let period: SummaryPeriod
    public let totalYen: Decimal
    public let categories: [SummaryCategory]

    public var exceedsDisplayLimit: Bool { totalYen > Decimal(1_000_000_000_000) }
    public var displayTotalYen: Decimal { min(totalYen, Decimal(1_000_000_000_000)) }

    public var chartCategories: [SummaryCategory] {
        let positive = categories.filter { $0.amountYen > 0 }
        guard positive.count > 7 else { return positive }
        let visible = Array(positive.prefix(7))
        let remainder = positive.dropFirst(7)
        let otherTotal = remainder.reduce(Decimal.zero) { $0 + $1.amountYen }
        let otherIDs = remainder.flatMap(\.subscriptionIDs)
        return visible + [SummaryCategory(categoryID: nil, name: "その他", amountYen: otherTotal, subscriptionIDs: otherIDs)]
    }
}

public enum SummaryCalculator {
    public static func calculate(
        subscriptions: [Subscription],
        categories: [Category],
        period: SummaryPeriod,
        exchangeRate: Int64
    ) throws -> SummarySnapshot {
        guard exchangeRate > 0 else { throw DomainValidationError.invalidExchangeRate }
        var categoriesByID: [UUID: Category] = [:]
        for category in categories {
            guard categoriesByID.updateValue(category, forKey: category.id) == nil else {
                throw DomainValidationError.invalidCategoryReference
            }
        }
        var totals: [UUID?: Decimal] = [:]
        var idsByCategory: [UUID?: [UUID]] = [:]
        var namesByCategory: [UUID?: String] = [nil: "カテゴリなし"]

        for subscription in subscriptions where subscription.status == .active {
            if let id = subscription.categoryID {
                guard let category = categoriesByID[id] else { throw DomainValidationError.invalidCategoryReference }
                namesByCategory[id] = category.name
            }
            let value: Decimal
            switch period {
            case .monthly: value = try subscription.monthlyYen(exchangeRate: exchangeRate)
            case .annual: value = try subscription.annualYen(exchangeRate: exchangeRate)
            }
            let currentTotal = totals[subscription.categoryID, default: .zero]
            totals[subscription.categoryID] = try add(currentTotal, value)
            idsByCategory[subscription.categoryID, default: []].append(subscription.id)
        }

        let rows = try totals.map { categoryID, amount -> SummaryCategory in
            guard let name = namesByCategory[categoryID] else { throw DomainValidationError.invalidCategoryReference }
            return SummaryCategory(categoryID: categoryID, name: name, amountYen: amount, subscriptionIDs: idsByCategory[categoryID, default: []])
        }.sorted {
            if $0.amountYen != $1.amountYen { return $0.amountYen > $1.amountYen }
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return $0.id < $1.id
        }
        let total = try rows.reduce(Decimal.zero) { try add($0, $1.amountYen) }
        return SummarySnapshot(period: period, totalYen: total, categories: rows)
    }

    private static func add(_ lhs: Decimal, _ rhs: Decimal) throws -> Decimal {
        var left = lhs
        var right = rhs
        var result = Decimal.zero
        guard NSDecimalAdd(&result, &left, &right, .plain) == .noError, !result.isNaN else {
            throw DomainValidationError.summaryCalculationFailed
        }
        return result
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
    public static let maxUSDCents: Int64 = 100_000_000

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

public struct Preset: Equatable, Identifiable, Sendable {
    public let serviceID: String
    public let serviceName: String
    public let planID: String
    public let planName: String
    public let category: String
    public let monthlyPrice: SubscriptionAmount?
    public let annualPrice: SubscriptionAmount?
    public let currency: Currency

    public var id: String { "\(serviceID)::\(planID)" }
    public var requiresBillingCycleChoice: Bool { monthlyPrice != nil && annualPrice != nil }

    public init(
        serviceID: String,
        serviceName: String,
        planID: String,
        planName: String,
        category: String,
        monthlyPrice: SubscriptionAmount?,
        annualPrice: SubscriptionAmount?,
        currency: Currency
    ) throws {
        let idPattern = "^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$"
        guard serviceID.range(of: idPattern, options: .regularExpression) != nil,
              planID.range(of: idPattern, options: .regularExpression) != nil,
              serviceID.unicodeScalars.count <= 64,
              planID.unicodeScalars.count <= 64,
              Self.validText(serviceName, maximum: 100, allowEmpty: false),
              Self.validText(planName, maximum: 100, allowEmpty: true),
              Self.validText(category, maximum: 50, allowEmpty: false),
              monthlyPrice != nil || annualPrice != nil,
              monthlyPrice?.currency == nil || monthlyPrice?.currency == currency,
              annualPrice?.currency == nil || annualPrice?.currency == currency else {
            throw DomainValidationError.invalidPreset
        }
        if let monthlyPrice { _ = try SubscriptionAmount(minorUnits: monthlyPrice.minorUnits, currency: currency) }
        if let annualPrice { _ = try SubscriptionAmount(minorUnits: annualPrice.minorUnits, currency: currency) }
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.planID = planID
        self.planName = planName
        self.category = category
        self.monthlyPrice = monthlyPrice
        self.annualPrice = annualPrice
        self.currency = currency
    }

    public func selection(for cycle: BillingCycle? = nil) throws -> PresetSelection {
        let selectedCycle: BillingCycle
        if let cycle {
            selectedCycle = cycle
        } else if monthlyPrice != nil, annualPrice == nil {
            selectedCycle = .monthly
        } else if annualPrice != nil, monthlyPrice == nil {
            selectedCycle = .annual
        } else {
            throw DomainValidationError.invalidPreset
        }

        guard let selectedAmount = selectedCycle == .monthly ? monthlyPrice : annualPrice else {
            throw DomainValidationError.invalidPreset
        }
        let composedName = planName.isEmpty ? serviceName : "\(serviceName)（\(planName)）"
        let truncatedName = String(String.UnicodeScalarView(composedName.unicodeScalars.prefix(100)))
        return PresetSelection(name: truncatedName, cycle: selectedCycle, amount: selectedAmount, categoryName: category)
    }

    private static func validText(_ value: String, maximum: Int, allowEmpty: Bool) -> Bool {
        guard (allowEmpty || !value.isEmpty), value.unicodeScalars.count <= maximum,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        if value.isEmpty { return allowEmpty }
        let scalars = Array(value.unicodeScalars)
        let leading = CharacterSet.whitespacesAndNewlines.contains(scalars[0])
        let trailing = CharacterSet.whitespacesAndNewlines.contains(scalars[scalars.count - 1])
        return !leading && !trailing
    }
}

public struct PresetSelection: Equatable, Sendable {
    public let name: String
    public let cycle: BillingCycle
    public let amount: SubscriptionAmount
    public let categoryName: String
}

public struct PresetSnapshot: Equatable, Sendable {
    public let version: Int64
    public let presets: [Preset]

    public init(version: Int64, presets: [Preset]) throws {
        guard version > 0, version <= 9_007_199_254_740_991 else { throw DomainValidationError.invalidPreset }
        let sorted = presets.sorted {
            $0.serviceID == $1.serviceID ? $0.planID < $1.planID : $0.serviceID < $1.serviceID
        }
        guard sorted.map(\.id) == presets.map(\.id), Set(presets.map(\.id)).count == presets.count else {
            throw DomainValidationError.invalidPreset
        }
        self.version = version
        self.presets = presets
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
