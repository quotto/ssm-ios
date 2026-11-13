import Foundation

public enum SharingMutationCoordinatorError: Error, Equatable, LocalizedError {
    case noPendingMutation
    case responseWorkspaceMismatch

    public var errorDescription: String? {
        switch self {
        case .noPendingMutation: "再開できる共有変更処理がありません"
        case .responseWorkspaceMismatch: "別の共有データが返されたため保存しませんでした"
        }
    }
}

public enum SharingMemberLabelValidationError: Error, Equatable, LocalizedError {
    case tooLong

    public var errorDescription: String? {
        "参加者名は30文字以内で入力してください"
    }
}

public struct SharingMutationCommand: Equatable, Sendable {
    public let operationType: String
    public let targetID: UUID
    public let expectedRevision: Int64?
    public let requestBody: Data?

    public init(operationType: String, targetID: UUID, expectedRevision: Int64? = nil, requestBody: Data?) throws {
        let hasValidBody: Bool = requestBody.map { body in
            guard body.count <= 16_384,
                  let object = try? JSONSerialization.jsonObject(with: body) else { return false }
            return object is [String: Any]
        } ?? (operationType == "MEMBER_DELETE")
        guard ["CATEGORY_CREATE", "CATEGORY_UPDATE", "CATEGORY_DELETE", "SUBSCRIPTION_CREATE", "SUBSCRIPTION_UPDATE", "SUBSCRIPTION_DELETE", "MEMBER_UPDATE", "MEMBER_DELETE"].contains(operationType),
              hasValidBody else {
            throw SharingAPIError.invalidResponse
        }
        self.operationType = operationType
        self.targetID = targetID
        self.expectedRevision = expectedRevision
        self.requestBody = requestBody
    }

    public static func updateCategory(_ category: Category, expectedRevision: Int64) throws -> Self {
        try Self(
            operationType: "CATEGORY_UPDATE", targetID: category.id, expectedRevision: expectedRevision,
            requestBody: JSONSerialization.data(withJSONObject: [
                "expectedRevision": expectedRevision, "name": category.name, "color": category.color
            ], options: [.sortedKeys])
        )
    }

    public static func createCategory(_ category: Category) throws -> Self {
        try Self(
            operationType: "CATEGORY_CREATE", targetID: category.id,
            requestBody: JSONSerialization.data(withJSONObject: [
                "id": category.id.uuidString.lowercased(), "name": category.name, "color": category.color
            ], options: [.sortedKeys])
        )
    }

    public static func deleteCategory(id: UUID, expectedRevision: Int64) throws -> Self {
        try Self(
            operationType: "CATEGORY_DELETE", targetID: id, expectedRevision: expectedRevision,
            requestBody: JSONSerialization.data(withJSONObject: ["expectedRevision": expectedRevision], options: [.sortedKeys])
        )
    }

    public static func updateSubscription(_ subscription: Subscription, expectedRevision: Int64) throws -> Self {
        var body: [String: Any] = [
            "expectedRevision": expectedRevision, "serviceName": subscription.name,
            "billingCycle": subscription.cycle.rawValue, "amount": subscription.amount.minorUnits,
            "currency": subscription.amount.currency.rawValue, "status": subscription.status.rawValue
        ]
        body["categoryId"] = subscription.categoryID?.uuidString.lowercased() ?? NSNull()
        return try Self(
            operationType: "SUBSCRIPTION_UPDATE", targetID: subscription.id, expectedRevision: expectedRevision,
            requestBody: JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        )
    }

    public static func createSubscription(_ subscription: Subscription) throws -> Self {
        var body: [String: Any] = [
            "id": subscription.id.uuidString.lowercased(),
            "serviceName": subscription.name,
            "billingCycle": subscription.cycle.rawValue,
            "amount": subscription.amount.minorUnits,
            "currency": subscription.amount.currency.rawValue,
            "status": subscription.status.rawValue
        ]
        body["categoryId"] = subscription.categoryID?.uuidString.lowercased() ?? NSNull()
        return try Self(
            operationType: "SUBSCRIPTION_CREATE", targetID: subscription.id,
            requestBody: JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        )
    }

    public static func deleteSubscription(id: UUID, expectedRevision: Int64) throws -> Self {
        try Self(
            operationType: "SUBSCRIPTION_DELETE", targetID: id, expectedRevision: expectedRevision,
            requestBody: JSONSerialization.data(withJSONObject: ["expectedRevision": expectedRevision], options: [.sortedKeys])
        )
    }

    public static func updateMemberLabel(membershipID: UUID, label: String) throws -> Self {
        let scalars = Array(label.unicodeScalars)
        guard scalars.count <= 30 else { throw SharingMemberLabelValidationError.tooLong }
        guard !scalars.isEmpty,
              !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let first = scalars.first, !CharacterSet.whitespacesAndNewlines.contains(first),
              let last = scalars.last, !CharacterSet.whitespacesAndNewlines.contains(last) else {
            throw SharingAPIError.invalidResponse
        }
        return try Self(
            operationType: "MEMBER_UPDATE", targetID: membershipID,
            requestBody: JSONSerialization.data(withJSONObject: ["label": label], options: [.sortedKeys])
        )
    }

    public static func deleteMember(membershipID: UUID) throws -> Self {
        try Self(operationType: "MEMBER_DELETE", targetID: membershipID, requestBody: nil)
    }
}

public protocol SharingMutationCoordinatorAPI: SharingDataMutationAPI {
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot
}

extension SharingAPIClient: SharingMutationCoordinatorAPI {}

public final class SharingMutationCoordinator {
    private let store: LocalStore
    private let api: any SharingMutationCoordinatorAPI
    private let mutationID: () -> UUID

    public init(store: LocalStore, api: any SharingMutationCoordinatorAPI, mutationID: @escaping () -> UUID = UUID.init) {
        self.store = store
        self.api = api
        self.mutationID = mutationID
    }

    public func perform(_ command: SharingMutationCommand) async throws -> ValidatedSharingSnapshot {
        try store.beginSharingMutation(
            operationType: command.operationType,
            targetID: command.targetID,
            mutationID: mutationID(),
            expectedRevision: command.expectedRevision,
            requestBody: command.requestBody
        )
        return try await resumePendingMutation()
    }

    public func resumePendingMutation() async throws -> ValidatedSharingSnapshot {
        guard var recovery = try store.pendingSharingMutation() else { throw SharingMutationCoordinatorError.noPendingMutation }
        if try store.isLegacyCreateMutation(recovery) {
            let snapshot = try await api.fetchWorkspace(workspaceHint: recovery.workspaceID)
            guard snapshot.workspaceID == recovery.workspaceID else { throw SharingMutationCoordinatorError.responseWorkspaceMismatch }
            if snapshot.categories.contains(where: { $0.id == recovery.targetID }) ||
                snapshot.subscriptions.contains(where: { $0.id == recovery.targetID }) {
                throw SharingAPIError.server(status: 409, code: "ITEM_CONFLICT")
            }
            try store.repairLegacyCreateMutation(recovery, mutationID: mutationID())
            guard let repaired = try store.pendingSharingMutation() else { throw SharingMutationCoordinatorError.noPendingMutation }
            recovery = repaired
        }
        try await api.performSharedMutation(recovery)
        let snapshot = try await api.fetchWorkspace(workspaceHint: recovery.workspaceID)
        guard snapshot.workspaceID == recovery.workspaceID else { throw SharingMutationCoordinatorError.responseWorkspaceMismatch }
        try store.replaceSharedSnapshot(snapshot)
        return snapshot
    }
}
