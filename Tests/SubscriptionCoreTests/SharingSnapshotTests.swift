import XCTest
@testable import SubscriptionCore

final class SharingSnapshotTests: XCTestCase {
    func testValidatesFullSnapshotAndNormalizesStandardColors() throws {
        let snapshot = SharingSnapshotInput(
            workspaceID: "00000000-0000-4000-8000-000000000001",
            workspaceRevision: 4,
            members: [
                SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER", label: "オーナー"),
                SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111112", role: "MEMBER", label: "家族")
            ],
            categories: [
                SharingCategoryInput(id: "22222222-2222-4222-8222-222222222222", name: "動画", color: "#42a5f5", revision: 1, createdAt: 1, updatedAt: 2)
            ],
            subscriptions: [
                SharingSubscriptionInput(
                    id: "33333333-3333-4333-8333-333333333333", serviceName: "動画サービス",
                    billingCycle: "MONTHLY", amount: 100_000_000, currency: "USD",
                    categoryID: "22222222-2222-4222-8222-222222222222", status: "ACTIVE",
                    revision: 1, createdAt: 1, updatedAt: 2
                )
            ]
        )

        let result = try ValidatedSharingSnapshot(
            snapshot: snapshot,
            selfMembership: SharingSelfMembershipInput(membershipID: "11111111-1111-4111-8111-111111111112", role: "MEMBER")
        )

        XCTAssertEqual(result.lifecycleState, .sharedMember)
        XCTAssertEqual(result.categories[0].color, "#42A5F5")
        XCTAssertEqual(result.subscriptions[0].item.amount.minorUnits, 100_000_000)
        XCTAssertEqual(result.subscriptions[0].item.categoryID, result.categories[0].id)
    }

    func testRejectsSnapshotWithUnsupportedColorEvenWhenOtherDataIsValid() throws {
        let snapshot = validInput(color: "#123456")
        XCTAssertThrowsError(try ValidatedSharingSnapshot(
            snapshot: snapshot,
            selfMembership: SharingSelfMembershipInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER")
        )) { error in
            XCTAssertEqual(error as? SharingSnapshotError, .invalidSnapshot)
        }
    }

    func testRejectsMembershipMismatchDuplicateOwnerDanglingCategoryAndUnsortedRows() throws {
        let owner = SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER", label: "オーナー")
        let otherMember = SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111112", role: "MEMBER", label: "家族")
        let category = SharingCategoryInput(id: "22222222-2222-4222-8222-222222222222", name: "動画", color: "#42A5F5", revision: 1, createdAt: 1, updatedAt: 2)
        let subscription = SharingSubscriptionInput(id: "33333333-3333-4333-8333-333333333333", serviceName: "動画", billingCycle: "MONTHLY", amount: 1, currency: "JPY", categoryID: "44444444-4444-4444-8444-444444444444", status: "ACTIVE", revision: 1, createdAt: 1, updatedAt: 2)
        assertInvalid(
            SharingSnapshotInput(workspaceID: "00000000-0000-4000-8000-000000000001", workspaceRevision: 1, members: [owner], categories: [], subscriptions: []),
            selfMembership: SharingSelfMembershipInput(membershipID: "11111111-1111-4111-8111-111111111112", role: "MEMBER")
        )
        assertInvalid(
            SharingSnapshotInput(workspaceID: "00000000-0000-4000-8000-000000000001", workspaceRevision: 1, members: [owner, SharingMemberInput(membershipID: otherMember.membershipID, role: "OWNER", label: "もう一人")], categories: [], subscriptions: []),
            selfMembership: SharingSelfMembershipInput(membershipID: owner.membershipID, role: "OWNER")
        )
        assertInvalid(
            SharingSnapshotInput(workspaceID: "00000000-0000-4000-8000-000000000001", workspaceRevision: 1, members: [owner], categories: [category], subscriptions: [subscription]),
            selfMembership: SharingSelfMembershipInput(membershipID: owner.membershipID, role: "OWNER")
        )
        assertInvalid(
            SharingSnapshotInput(workspaceID: "00000000-0000-4000-8000-000000000001", workspaceRevision: 1, members: [otherMember, owner], categories: [], subscriptions: []),
            selfMembership: SharingSelfMembershipInput(membershipID: owner.membershipID, role: "OWNER")
        )
    }

    private func validInput(color: String, members: [SharingMemberInput] = [SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER", label: "オーナー")]) -> SharingSnapshotInput {
        SharingSnapshotInput(
            workspaceID: "00000000-0000-4000-8000-000000000001",
            workspaceRevision: 1,
            members: members,
            categories: [SharingCategoryInput(id: "22222222-2222-4222-8222-222222222222", name: "動画", color: color, revision: 1, createdAt: 1, updatedAt: 2)],
            subscriptions: []
        )
    }

    private func assertInvalid(
        _ snapshot: SharingSnapshotInput,
        selfMembership: SharingSelfMembershipInput,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try ValidatedSharingSnapshot(snapshot: snapshot, selfMembership: selfMembership), file: file, line: line)
    }
}
