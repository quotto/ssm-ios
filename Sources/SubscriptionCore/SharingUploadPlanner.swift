import CryptoKit
import Foundation

public enum SharingUploadError: Error, Equatable, LocalizedError {
    case invalidData
    case limitExceeded
    case chunkTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidData: "共有する登録内容を検証できませんでした"
        case .limitExceeded: "共有できるカテゴリまたは登録件数を超えています"
        case .chunkTooLarge: "共有データを送信可能な大きさに分割できません"
        }
    }
}

public enum SharingUploadKind: String, Equatable, Sendable {
    case category = "CATEGORY"
    case subscription = "SUBSCRIPTION"
}

public struct SharingUploadChunk: Equatable, Sendable {
    public let kind: SharingUploadKind
    public let index: Int
    public let mutationID: UUID
    public let body: Data
}

public struct SharingUploadPlan: Equatable, Sendable {
    public let categories: [Category]
    public let subscriptions: [Subscription]
    public let canonicalBody: Data
    public let checksum: String
    public let categoryChunks: [SharingUploadChunk]
    public let subscriptionChunks: [SharingUploadChunk]

    public var categoryCount: Int { categories.count }
    public var subscriptionCount: Int { subscriptions.count }

    public init(categories: [Category], subscriptions: [Subscription], mutationID: () -> UUID = UUID.init) throws {
        guard categories.count <= 100, subscriptions.count <= 1_000 else { throw SharingUploadError.limitExceeded }
        guard Set(categories.map(\.id)).count == categories.count,
              Set(categories.map(\.name)).count == categories.count,
              Set(subscriptions.map(\.id)).count == subscriptions.count else {
            throw SharingUploadError.invalidData
        }
        let categoryIDs = Set(categories.map(\.id))
        for item in subscriptions {
            let hasValidCategory = item.categoryID.map(categoryIDs.contains) ?? true
            guard (try? ValidatedName(item.name)) != nil,
                  (try? SubscriptionAmount(minorUnits: item.amount.minorUnits, currency: item.amount.currency)) != nil,
                  hasValidCategory else {
                throw SharingUploadError.invalidData
            }
        }

        let sortedCategories = categories.sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }
        let sortedSubscriptions = subscriptions.sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }
        let canonical = Data(Self.snapshotJSON(categories: sortedCategories, subscriptions: sortedSubscriptions).utf8)
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        let categoryChunks = try Self.makeCategoryChunks(sortedCategories, mutationID: mutationID)
        let subscriptionChunks = try Self.makeSubscriptionChunks(sortedSubscriptions, mutationID: mutationID)
        let chunkMutationIDs = (categoryChunks + subscriptionChunks).map(\.mutationID)
        guard Set(chunkMutationIDs).count == chunkMutationIDs.count else { throw SharingUploadError.invalidData }

        self.categories = sortedCategories
        self.subscriptions = sortedSubscriptions
        canonicalBody = canonical
        checksum = "sha256:\(digest)"
        self.categoryChunks = categoryChunks
        self.subscriptionChunks = subscriptionChunks
    }

    private static func makeCategoryChunks(_ categories: [Category], mutationID: () -> UUID) throws -> [SharingUploadChunk] {
        try stride(from: 0, to: categories.count, by: 100).enumerated().map { index, start in
            let entries = categories[start..<min(start + 100, categories.count)]
            let body = Data("{\"categories\":[\(entries.map(categoryJSON).joined(separator: ","))]}".utf8)
            guard body.count <= 256 * 1_024 else { throw SharingUploadError.chunkTooLarge }
            return SharingUploadChunk(kind: .category, index: index, mutationID: mutationID(), body: body)
        }
    }

    private static func makeSubscriptionChunks(_ subscriptions: [Subscription], mutationID: () -> UUID) throws -> [SharingUploadChunk] {
        try stride(from: 0, to: subscriptions.count, by: 100).enumerated().map { index, start in
            let entries = subscriptions[start..<min(start + 100, subscriptions.count)]
            let body = Data("{\"subscriptions\":[\(entries.map(subscriptionJSON).joined(separator: ","))]}".utf8)
            guard body.count <= 256 * 1_024 else { throw SharingUploadError.chunkTooLarge }
            return SharingUploadChunk(kind: .subscription, index: index, mutationID: mutationID(), body: body)
        }
    }

    private static func snapshotJSON(categories: [Category], subscriptions: [Subscription]) -> String {
        "{\"categories\":[\(categories.map(categoryJSON).joined(separator: ","))],\"subscriptions\":[\(subscriptions.map(subscriptionJSON).joined(separator: ","))]}"
    }

    private static func categoryJSON(_ category: Category) -> String {
        "{\"id\":\(jsonString(category.id.uuidString.lowercased())),\"name\":\(jsonString(category.name)),\"color\":\(jsonString(category.color))}"
    }

    private static func subscriptionJSON(_ subscription: Subscription) -> String {
        let categoryID = subscription.categoryID.map { jsonString($0.uuidString.lowercased()) } ?? "null"
        return "{\"id\":\(jsonString(subscription.id.uuidString.lowercased())),\"serviceName\":\(jsonString(subscription.name)),\"billingCycle\":\(jsonString(subscription.cycle.rawValue)),\"amount\":\(subscription.amount.minorUnits),\"currency\":\(jsonString(subscription.amount.currency.rawValue)),\"categoryId\":\(categoryID),\"status\":\(jsonString(subscription.status.rawValue))}"
    }

    private static func jsonString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            case 0x00...0x1F: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}

public struct PersistedSharingUploadChunk: Equatable, Sendable {
    public let kind: SharingUploadKind
    public let index: Int
    public let mutationID: UUID
    public let accepted: Bool
}

public struct SharingUploadRecovery: Equatable, Sendable {
    public let plan: SharingUploadPlan
    public let createMutationID: UUID
    public let workspaceID: UUID?
    public let uploadID: UUID?
    public let expiresAt: Int64?
    public let activateMutationID: UUID
    public let acceptedChunks: Set<String>

    public func isAccepted(_ chunk: SharingUploadChunk) -> Bool {
        acceptedChunks.contains(Self.chunkKey(kind: chunk.kind, index: chunk.index))
    }

    public static func chunkKey(kind: SharingUploadKind, index: Int) -> String {
        "\(kind.rawValue):\(index)"
    }
}
