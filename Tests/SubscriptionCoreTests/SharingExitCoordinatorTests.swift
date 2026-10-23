import XCTest
@testable import SubscriptionCore

final class SharingExitCoordinatorTests: XCTestCase {
    func testLeaveKeepsDataAfterUnknownResponseAndRetriesSameMutation() async throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try exitSnapshot(role: "MEMBER")
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let existingItems = try store.subscriptions()
        let api = FakeSharingExitAPI(failFirstRequest: true)
        let mutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let coordinator = SharingExitCoordinator(store: store, api: api, mutationID: { mutationID })

        do {
            try await coordinator.leave(workspaceID: snapshot.workspaceID)
            XCTFail("The first response should be lost")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .transportFailure)
        }
        XCTAssertEqual(try store.subscriptions(), existingItems)
        XCTAssertEqual(try store.pendingSharingExitRecovery()?.mutationID, mutationID)

        try await coordinator.resumePendingExit()

        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertTrue(try store.subscriptions().isEmpty)
        let sentMutationIDs = await api.leaveMutationIDs()
        XCTAssertEqual(sentMutationIDs, [mutationID, mutationID])
    }

    func testOwnerDeletionRetainsRegisteredDataAsLocalOnlyAfterSuccess() async throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try exitSnapshot(role: "OWNER")
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let originalItems = try store.subscriptions()
        let api = FakeSharingExitAPI(failFirstRequest: false)
        let mutationID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let coordinator = SharingExitCoordinator(store: store, api: api, mutationID: { mutationID })

        try await coordinator.deleteWorkspace(workspaceID: snapshot.workspaceID, expectedRevision: 4)

        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertEqual(try store.subscriptions(), originalItems)
        XCTAssertTrue(try store.hasLocalUserChanges())
        XCTAssertNil(try store.pendingSharingExitRecovery())

        let nextUploadPlan = try SharingUploadPlan(categories: store.categories(), subscriptions: store.subscriptions())
        try store.beginSharingUpload(
            plan: nextUploadPlan,
            createMutationID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            activateMutationID: UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!
        )
        XCTAssertNotNil(try store.sharingUploadRecovery())
    }
}

private actor FakeSharingExitAPI: SharingExitAPI {
    private var failFirstRequest: Bool
    private var leaveIDs: [UUID] = []

    init(failFirstRequest: Bool) { self.failFirstRequest = failFirstRequest }

    func leaveWorkspace(workspaceID: UUID, mutationID: UUID) async throws {
        leaveIDs.append(mutationID)
        if failFirstRequest { failFirstRequest = false; throw SharingAPIError.transportFailure }
    }

    func deleteWorkspace(expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws {}
    func leaveMutationIDs() -> [UUID] { leaveIDs }
}

private func exitSnapshot(role: String) throws -> ValidatedSharingSnapshot {
    let isMember = role == "MEMBER"
    let ownerID = "11111111-1111-4111-8111-111111111111"
    let selfID = isMember ? "22222222-2222-4222-8222-222222222222" : ownerID
    let members = isMember
        ? [SharingMemberInput(membershipID: ownerID, role: "OWNER", label: "オーナー"), SharingMemberInput(membershipID: selfID, role: "MEMBER", label: "家族")]
        : [SharingMemberInput(membershipID: ownerID, role: "OWNER", label: "オーナー")]
    return try ValidatedSharingSnapshot(
        snapshot: SharingSnapshotInput(
            workspaceID: "33333333-3333-4333-8333-333333333333",
            workspaceRevision: 4,
            members: members,
            categories: [SharingCategoryInput(id: "44444444-4444-4444-8444-444444444444", name: "動画", color: "#42A5F5", revision: 1, createdAt: 10, updatedAt: 20)],
            subscriptions: [SharingSubscriptionInput(id: "55555555-5555-4555-8555-555555555555", serviceName: "登録", billingCycle: "MONTHLY", amount: 500, currency: "JPY", categoryID: "44444444-4444-4444-8444-444444444444", status: "ACTIVE", revision: 1, createdAt: 10, updatedAt: 20)]
        ),
        selfMembership: SharingSelfMembershipInput(membershipID: selfID, role: role)
    )
}
