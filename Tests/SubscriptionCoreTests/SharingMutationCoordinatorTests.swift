import XCTest
@testable import SubscriptionCore

final class SharingMutationCoordinatorTests: XCTestCase {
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
