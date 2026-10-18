import XCTest
@testable import SubscriptionCore

final class SharingJoinCoordinatorTests: XCTestCase {
    func testUncertainAcceptRecoversMembershipWithoutPersistingInvitationToken() async throws {
        let store = try LocalStore(inMemory: true)
        let category = try XCTUnwrap(store.categories().first)
        let localItem = Subscription(name: "端末だけ", cycle: .monthly, amount: try .init(minorUnits: 800, currency: .jpy))
        try store.add(localItem)
        let sharedItem = Subscription(name: "共有登録", cycle: .annual, amount: try .init(minorUnits: 2_000, currency: .jpy), categoryID: category.id)
        let snapshot = try makeMemberSnapshot(categories: store.categories(), subscriptions: [sharedItem])
        let api = FakeSharingJoinAPI(snapshot: snapshot, loseAcceptResponse: true)
        let coordinator = SharingJoinCoordinator(store: store, api: api, mutationID: {
            UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        })
        let token = String(repeating: "T", count: 43)

        do {
            _ = try await coordinator.accept(token: token)
            XCTFail("The fake API should lose the accept response")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .transportFailure)
        }

        XCTAssertEqual(try store.pendingSharingOperationType(), "JOIN")
        XCTAssertEqual(try store.subscriptions(), [localItem])
        XCTAssertNil(try store.sharingWorkspaceID())

        let recovered = try await coordinator.resumePendingJoin(replacingLocalData: true)

        XCTAssertEqual(recovered.lifecycleState, .sharedMember)
        XCTAssertEqual(try store.sharingWorkspaceID(), recovered.workspaceID)
        XCTAssertEqual(try store.subscriptions(), [sharedItem])
        XCTAssertNil(try store.pendingSharingOperationType())
    }
}

private actor FakeSharingJoinAPI: SharingJoinAPI {
    private let snapshot: ValidatedSharingSnapshot
    private var loseAcceptResponse: Bool

    init(snapshot: ValidatedSharingSnapshot, loseAcceptResponse: Bool) {
        self.snapshot = snapshot
        self.loseAcceptResponse = loseAcceptResponse
    }

    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot { snapshot }

    func previewInvitation(token: String) async throws -> InvitationPreview {
        try InvitationPreview(label: "家族", expiresAt: 1_800_000_000_000, canAccept: true)
    }

    func acceptInvitation(token: String, mutationID: UUID) async throws -> ValidatedSharingSnapshot {
        if loseAcceptResponse {
            loseAcceptResponse = false
            throw SharingAPIError.transportFailure
        }
        return snapshot
    }
}

private func makeMemberSnapshot(categories: [SubscriptionCore.Category], subscriptions: [Subscription]) throws -> ValidatedSharingSnapshot {
    let ownerID = "11111111-1111-4111-8111-111111111111"
    let memberID = "22222222-2222-4222-8222-222222222222"
    return try ValidatedSharingSnapshot(
        snapshot: SharingSnapshotInput(
            workspaceID: "33333333-3333-4333-8333-333333333333",
            workspaceRevision: 1,
            members: [
                SharingMemberInput(membershipID: ownerID, role: "OWNER", label: "オーナー"),
                SharingMemberInput(membershipID: memberID, role: "MEMBER", label: "家族")
            ],
            categories: categories.sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }.map {
                SharingCategoryInput(id: $0.id.uuidString.lowercased(), name: $0.name, color: $0.color, revision: 1, createdAt: 100, updatedAt: 100)
            },
            subscriptions: subscriptions.sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }.map {
                SharingSubscriptionInput(
                    id: $0.id.uuidString.lowercased(),
                    serviceName: $0.name,
                    billingCycle: $0.cycle.rawValue,
                    amount: $0.amount.minorUnits,
                    currency: $0.amount.currency.rawValue,
                    categoryID: $0.categoryID?.uuidString.lowercased(),
                    status: $0.status.rawValue,
                    revision: 1,
                    createdAt: 100,
                    updatedAt: 100
                )
            }
        ),
        selfMembership: SharingSelfMembershipInput(membershipID: memberID, role: "MEMBER")
    )
}
