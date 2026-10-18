import XCTest
@testable import SubscriptionCore

final class SharingStartCoordinatorTests: XCTestCase {
    func testRetryResumesWithSameMutationIDsAndAppliesActivatedSnapshotAtomically() async throws {
        let store = try LocalStore(inMemory: true)
        let category = try XCTUnwrap(store.categories().first)
        let subscription = Subscription(name: "共有テスト", cycle: .monthly, amount: try .init(minorUnits: 1_200, currency: .jpy), categoryID: category.id)
        try store.add(subscription)
        var generated = 0
        let plan = try SharingUploadPlan(categories: store.categories(), subscriptions: store.subscriptions(), mutationID: {
            generated += 1
            return UUID(uuidString: String(format: "aaaaaaaa-aaaa-4aaa-8aaa-%012d", generated))!
        })
        let api = FakeSharingUploadAPI()
        var operationMutationIndex = 0
        let coordinator = SharingStartCoordinator(store: store, api: api, mutationID: {
            operationMutationIndex += 1
            return UUID(uuidString: operationMutationIndex == 1
                ? "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
                : "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        })

        do {
            _ = try await coordinator.start(plan: plan, consentVersion: "sharing-consent-v1", consentedAt: 100)
            XCTFail("The first subscription chunk should simulate a lost response")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .transportFailure)
        }
        let pending = try XCTUnwrap(store.sharingUploadRecovery())
        XCTAssertEqual(pending.workspaceID?.uuidString.lowercased(), "dddddddd-dddd-4ddd-8ddd-dddddddddddd")
        XCTAssertTrue(pending.isAccepted(try XCTUnwrap(pending.plan.categoryChunks.first)))
        XCTAssertEqual(try store.subscriptions(), [subscription])
        XCTAssertThrowsError(try store.add(Subscription(name: "操作中", cycle: .monthly, amount: try .init(minorUnits: 0, currency: .jpy)))) { error in
            XCTAssertEqual(error as? LocalStoreError, .sharingOperationInProgress)
        }

        let result = try await coordinator.resumePendingUpload()

        XCTAssertEqual(result.lifecycleState, .sharedOwner)
        XCTAssertEqual(try store.sharingWorkspaceID(), result.workspaceID)
        XCTAssertNil(try store.sharingUploadRecovery())
        XCTAssertEqual(try store.subscriptions(), [subscription])
        let log = await api.requestLog()
        XCTAssertEqual(log.startMutationIDs, ["bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"])
        XCTAssertEqual(log.categoryChunkMutationIDs, ["aaaaaaaa-aaaa-4aaa-8aaa-000000000001"])
        XCTAssertEqual(log.subscriptionChunkMutationIDs, [
            "aaaaaaaa-aaaa-4aaa-8aaa-000000000002",
            "aaaaaaaa-aaaa-4aaa-8aaa-000000000002"
        ])
        XCTAssertEqual(log.activationMutationIDs, ["cccccccc-cccc-4ccc-8ccc-cccccccccccc"])
    }
}

private actor FakeSharingUploadAPI: SharingUploadAPI {
    struct Log: Sendable {
        var startMutationIDs: [String] = []
        var categoryChunkMutationIDs: [String] = []
        var subscriptionChunkMutationIDs: [String] = []
        var activationMutationIDs: [String] = []
    }

    private var log = Log()
    private var failFirstSubscriptionChunk = true
    private var snapshot: ValidatedSharingSnapshot?

    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot {
        guard let snapshot else { throw SharingAPIError.notFound }
        return snapshot
    }

    func startWorkspaceUpload(plan: SharingUploadPlan, mutationID: UUID) async throws -> SharingUploadStartResponse {
        log.startMutationIDs.append(mutationID.uuidString.lowercased())
        snapshot = try makeSnapshot(plan: plan)
        return SharingUploadStartResponse(
            workspaceID: UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!,
            uploadID: UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")!,
            expiresAt: 500
        )
    }

    func upload(_ chunk: SharingUploadChunk, workspaceID: UUID, uploadID: UUID) async throws {
        if chunk.kind == .category {
            log.categoryChunkMutationIDs.append(chunk.mutationID.uuidString.lowercased())
        } else {
            log.subscriptionChunkMutationIDs.append(chunk.mutationID.uuidString.lowercased())
            if failFirstSubscriptionChunk {
                failFirstSubscriptionChunk = false
                throw SharingAPIError.transportFailure
            }
        }
    }

    func activateWorkspaceUpload(workspaceID: UUID, uploadID: UUID, mutationID: UUID) async throws -> ValidatedSharingSnapshot {
        log.activationMutationIDs.append(mutationID.uuidString.lowercased())
        guard let snapshot else { throw SharingAPIError.invalidResponse }
        return snapshot
    }

    func requestLog() -> Log { log }

    private func makeSnapshot(plan: SharingUploadPlan) throws -> ValidatedSharingSnapshot {
        let membershipID = "11111111-1111-4111-8111-111111111111"
        let categories = plan.categories.map {
            SharingCategoryInput(id: $0.id.uuidString.lowercased(), name: $0.name, color: $0.color, revision: 1, createdAt: 100, updatedAt: 100)
        }
        let subscriptions = plan.subscriptions.map {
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
        return try ValidatedSharingSnapshot(
            snapshot: SharingSnapshotInput(
                workspaceID: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
                workspaceRevision: 1,
                members: [SharingMemberInput(membershipID: membershipID, role: "OWNER", label: "オーナー")],
                categories: categories,
                subscriptions: subscriptions
            ),
            selfMembership: SharingSelfMembershipInput(membershipID: membershipID, role: "OWNER")
        )
    }
}
