import XCTest
@testable import SubscriptionCore

final class SharingMutationCoordinatorTests: XCTestCase {
    func testMemberLabelOverThirtyUnicodeScalarsReportsInputLimit() throws {
        let memberID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

        XCTAssertNoThrow(
            try SharingMutationCommand.updateMemberLabel(
                membershipID: memberID,
                label: String(repeating: "😀", count: 30)
            )
        )
        XCTAssertThrowsError(
            try SharingMutationCommand.updateMemberLabel(
                membershipID: memberID,
                label: String(repeating: "a", count: 31)
            )
        ) { error in
            XCTAssertEqual(error.localizedDescription, "参加者名は30文字以内で入力してください")
        }
    }

    func testCreateAndDeleteCommandsKeepAPIFieldsAndOptimisticRevision() throws {
        let category = try Category(id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, name: "動画", color: "#42A5F5")
        let createCategory = try SharingMutationCommand.createCategory(category)
        XCTAssertEqual(createCategory.operationType, "CATEGORY_CREATE")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(createCategory.requestBody)) as? [String: String], ["id": category.id.uuidString.lowercased(), "name": "動画", "color": "#42A5F5"])
        let deleteCategory = try SharingMutationCommand.deleteCategory(id: category.id, expectedRevision: 7)
        XCTAssertEqual(deleteCategory.operationType, "CATEGORY_DELETE")
        XCTAssertEqual(deleteCategory.expectedRevision, 7)

        let amount = try SubscriptionAmount(minorUnits: 1_299, currency: .usd)
        let subscription = Subscription(
            id: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, name: "動画プラン", cycle: .monthly,
            amount: amount, categoryID: category.id, status: .active
        )
        let createSubscription = try SharingMutationCommand.createSubscription(subscription)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(createSubscription.requestBody)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, subscription.id.uuidString.lowercased())
        XCTAssertEqual(body["serviceName"] as? String, "動画プラン")
        XCTAssertEqual(body["billingCycle"] as? String, "MONTHLY")
        XCTAssertEqual(body["amount"] as? Int64, 1_299)
        XCTAssertEqual(body["currency"] as? String, "USD")
        XCTAssertEqual(body["categoryId"] as? String, category.id.uuidString.lowercased())

        let delete = try SharingMutationCommand.deleteSubscription(id: subscription.id, expectedRevision: 12)
        XCTAssertEqual(delete.operationType, "SUBSCRIPTION_DELETE")
        XCTAssertEqual(delete.expectedRevision, 12)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(delete.requestBody)) as? [String: Int64], ["expectedRevision": 12])
    }

    func testLegacyCreateMutationIsRepairedBeforeRetry() async throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try mutationSnapshot(revision: 1, categoryName: "動画"), replacingLocalData: true)
        let targetID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let oldMutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let legacyBody = Data(#"{"serviceName":"動画プラン","billingCycle":"MONTHLY","amount":1299,"currency":"USD","categoryId":null,"status":"ACTIVE"}"#.utf8)
        try store.beginSharingMutation(operationType: "SUBSCRIPTION_CREATE", targetID: targetID, mutationID: oldMutationID, requestBody: legacyBody)
        let api = FakeSharingMutationAPI(snapshot: try mutationSnapshot(revision: 2, categoryName: "動画"))
        let coordinator = SharingMutationCoordinator(store: store, api: api)

        _ = try? await coordinator.resumePendingMutation()
        let recovered = try XCTUnwrap(store.pendingSharingMutation())
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(recovered.requestBody)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, targetID.uuidString.lowercased())
        XCTAssertNotEqual(recovered.mutationID, oldMutationID)
    }

    func testLegacyCategoryCreateIsRepairedWithoutChangingTarget() throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try mutationSnapshot(revision: 1, categoryName: "動画"), replacingLocalData: true)
        let targetID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let oldMutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let newMutationID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        try store.beginSharingMutation(
            operationType: "CATEGORY_CREATE", targetID: targetID, mutationID: oldMutationID,
            requestBody: Data(##"{"name":"音楽","color":"#42A5F5"}"##.utf8)
        )

        let pending = try XCTUnwrap(store.pendingSharingMutation())
        XCTAssertTrue(try store.isLegacyCreateMutation(pending))
        try store.repairLegacyCreateMutation(pending, mutationID: newMutationID)

        let repaired = try XCTUnwrap(store.pendingSharingMutation())
        XCTAssertEqual(repaired.targetID, targetID)
        XCTAssertEqual(repaired.mutationID, newMutationID)
        XCTAssertFalse(try store.isLegacyCreateMutation(repaired))
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: XCTUnwrap(repaired.requestBody)) as? [String: String],
            ["id": targetID.uuidString.lowercased(), "name": "音楽", "color": "#42A5F5"]
        )
    }

    func testTransportFailureRetriesSameMutationAndAppliesCompleteWorkspaceSnapshot() async throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try mutationSnapshot(revision: 1, categoryName: "動画"), replacingLocalData: true)
        let categoryID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let category = try Category(id: categoryID, name: "動画最新版", color: "#42A5F5")
        let command = try SharingMutationCommand.updateCategory(category, expectedRevision: 1)
        let mutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let api = FakeSharingMutationAPI(snapshot: try mutationSnapshot(revision: 2, categoryName: "動画最新版"))
        let coordinator = SharingMutationCoordinator(store: store, api: api, mutationID: { mutationID })

        do {
            _ = try await coordinator.perform(command)
            XCTFail("The first API response should be lost")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .transportFailure)
        }
        let firstRecovery = try XCTUnwrap(store.pendingSharingMutation())

        let snapshot = try await coordinator.resumePendingMutation()

        let sent = await api.sentRequests()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0], firstRecovery)
        XCTAssertEqual(sent[1], firstRecovery)
        XCTAssertEqual(snapshot.workspaceRevision, 2)
        XCTAssertEqual(try store.categories().first(where: { $0.id == categoryID })?.name, "動画最新版")
        XCTAssertNil(try store.pendingSharingMutation())
    }
}

private actor FakeSharingMutationAPI: SharingMutationCoordinatorAPI {
    private let snapshot: ValidatedSharingSnapshot
    private var requests: [SharingMutationRecovery] = []

    init(snapshot: ValidatedSharingSnapshot) { self.snapshot = snapshot }

    func performSharedMutation(_ recovery: SharingMutationRecovery) async throws {
        requests.append(recovery)
        if requests.count == 1 { throw SharingAPIError.transportFailure }
    }

    func sentRequests() -> [SharingMutationRecovery] { requests }
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot { snapshot }
    func createSharedCategory(_ category: SubscriptionCore.Category, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult { fatalError("unused") }
    func updateSharedCategory(_ category: SubscriptionCore.Category, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult { fatalError("unused") }
    func deleteSharedCategory(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int { fatalError("unused") }
    func createSharedSubscription(_ subscription: Subscription, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult { fatalError("unused") }
    func updateSharedSubscription(_ subscription: Subscription, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult { fatalError("unused") }
    func deleteSharedSubscription(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int64 { fatalError("unused") }
    func updateMemberLabel(membershipID: UUID, label: String, workspaceID: UUID, mutationID: UUID) async throws -> Int64 { fatalError("unused") }
    func removeMember(membershipID: UUID, workspaceID: UUID, mutationID: UUID) async throws -> Int64 { fatalError("unused") }
    func leaveWorkspace(workspaceID: UUID, mutationID: UUID) async throws { fatalError("unused") }
    func deleteWorkspace(expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws { fatalError("unused") }
}

private func mutationSnapshot(revision: Int64, categoryName: String) throws -> ValidatedSharingSnapshot {
    try ValidatedSharingSnapshot(
        snapshot: SharingSnapshotInput(
            workspaceID: "11111111-1111-4111-8111-111111111111",
            workspaceRevision: revision,
            members: [SharingMemberInput(membershipID: "33333333-3333-4333-8333-333333333333", role: "OWNER", label: "オーナー")],
            categories: [SharingCategoryInput(id: "22222222-2222-4222-8222-222222222222", name: categoryName, color: "#42A5F5", revision: revision, createdAt: 10, updatedAt: 20)],
            subscriptions: []
        ),
        selfMembership: SharingSelfMembershipInput(membershipID: "33333333-3333-4333-8333-333333333333", role: "OWNER")
    )
}
