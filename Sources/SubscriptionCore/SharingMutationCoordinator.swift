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

public struct SharingMutationCommand: Equatable, Sendable {
    public let operationType: String
    public let targetID: UUID
    public let expectedRevision: Int64?
    public let requestBody: Data

    public init(operationType: String, targetID: UUID, expectedRevision: Int64? = nil, requestBody: Data) throws {
        guard ["CATEGORY_CREATE", "CATEGORY_UPDATE", "CATEGORY_DELETE", "SUBSCRIPTION_CREATE", "SUBSCRIPTION_UPDATE", "SUBSCRIPTION_DELETE"].contains(operationType),
              requestBody.count <= 16_384,
              let object = try? JSONSerialization.jsonObject(with: requestBody), object is [String: Any] else {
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
        guard let recovery = try store.pendingSharingMutation() else { throw SharingMutationCoordinatorError.noPendingMutation }
        try await api.performSharedMutation(recovery)
        let snapshot = try await api.fetchWorkspace(workspaceHint: recovery.workspaceID)
        guard snapshot.workspaceID == recovery.workspaceID else { throw SharingMutationCoordinatorError.responseWorkspaceMismatch }
        try store.replaceSharedSnapshot(snapshot)
        return snapshot
    }
}
