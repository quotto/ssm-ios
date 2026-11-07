import XCTest
@testable import SubscriptionCore

final class SharingIdentityCoordinatorTests: XCTestCase {
    func testLaunchCheckAsksBeforeReplacingExistingLocalDataThenRestoresSnapshot() async throws {
        let store = try LocalStore(inMemory: true)
        let localItem = Subscription(name: "端末データ", cycle: .monthly, amount: try .init(minorUnits: 800, currency: .jpy))
        try store.add(localItem)
        let snapshot = try identitySnapshot(role: "OWNER")
        let coordinator = SharingIdentityCoordinator(store: store, api: FakeSharingIdentityAPI(result: .success(snapshot)))

        let result = try await coordinator.checkOnLaunch()

        guard case let .replacementRequiresConfirmation(workspaceID) = result else {
            return XCTFail("Expected a local replacement prompt")
        }
        XCTAssertEqual(workspaceID, snapshot.workspaceID)
        XCTAssertEqual(try store.subscriptions(), [localItem])
        XCTAssertNil(try store.sharingWorkspaceID())

        try await coordinator.confirmRestore(workspaceID: workspaceID)

        XCTAssertEqual(try store.sharingWorkspaceID(), snapshot.workspaceID)
        XCTAssertEqual(try store.subscriptions().map(\.name), ["共有登録"])
    }

    func testExplicitMembershipRevocationClearsMemberCache() async throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try identitySnapshot(role: "MEMBER")
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let api = FakeSharingIdentityAPI(result: .failure(SharingAPIError.sharingRevoked))
        let coordinator = SharingIdentityCoordinator(store: store, api: api)

        let result = try await coordinator.checkOnLaunch()

        XCTAssertEqual(result, .membershipRevoked)
        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertTrue(try store.subscriptions().isEmpty)
        XCTAssertEqual(try store.categories().count, 16)
    }

    func testTransportFailureDoesNotClearSavedWorkspace() async throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try identitySnapshot(role: "MEMBER")
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let coordinator = SharingIdentityCoordinator(
            store: store,
            api: FakeSharingIdentityAPI(result: .failure(SharingAPIError.transportFailure))
        )

        do {
            _ = try await coordinator.checkOnLaunch()
            XCTFail("Expected transport failure")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .transportFailure)
        }
        XCTAssertEqual(try store.sharingWorkspaceID(), snapshot.workspaceID)
        XCTAssertEqual(try store.subscriptions().map(\.name), ["共有登録"])
    }
}

final class SharingRefreshCoordinatorTests: XCTestCase {
    func testRefreshReplacesSavedWorkspaceWithLatestSnapshot() async throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(identitySnapshot(role: "OWNER", name: "更新前", workspaceRevision: 3), replacingLocalData: true)
        let latest = try identitySnapshot(role: "OWNER", name: "更新後", workspaceRevision: 4)
        let coordinator = SharingRefreshCoordinator(
            store: store,
            api: FakeSharingIdentityAPI(result: .success(latest))
        )

        let result = try await coordinator.refresh()

        XCTAssertEqual(result, .refreshed(workspaceID: latest.workspaceID))
        XCTAssertEqual(try store.subscriptions().map(\.name), ["更新後"])
    }

    func testConcurrentRefreshesShareOneAPIRequest() async throws {
        let store = try LocalStore(inMemory: true)
        let saved = try identitySnapshot(role: "OWNER", name: "更新前", workspaceRevision: 3)
        try store.replaceSharedSnapshot(saved, replacingLocalData: true)
        let latest = try identitySnapshot(role: "OWNER", name: "更新後", workspaceRevision: 4)
        let api = CountingSharingIdentityAPI(snapshot: latest)
        let coordinator = SharingRefreshCoordinator(store: store, api: api)

        async let first = coordinator.refresh()
        async let second = coordinator.refresh()
        let results = try await [first, second]
        let fetchCount = await api.fetchCount

        XCTAssertEqual(fetchCount, 1)
        XCTAssertEqual(results, [.refreshed(workspaceID: latest.workspaceID), .refreshed(workspaceID: latest.workspaceID)])
    }

    func testNotFoundKeepsSavedWorkspace() async throws {
        let store = try LocalStore(inMemory: true)
        let saved = try identitySnapshot(role: "MEMBER")
        try store.replaceSharedSnapshot(saved, replacingLocalData: true)
        let coordinator = SharingRefreshCoordinator(
            store: store,
            api: FakeSharingIdentityAPI(result: .failure(SharingAPIError.notFound))
        )

        let result = try await coordinator.refresh()

        XCTAssertEqual(result, .savedWorkspaceUnavailable)
        XCTAssertEqual(try store.sharingWorkspaceID(), saved.workspaceID)
        XCTAssertEqual(try store.subscriptions().map(\.name), ["共有登録"])
    }

    func testRefreshDoesNotRestoreWorkspaceAfterConcurrentLeave() async throws {
        let store = try LocalStore(inMemory: true)
        let saved = try identitySnapshot(role: "MEMBER")
        try store.replaceSharedSnapshot(saved, replacingLocalData: true)
        let api = SuspendedSharingIdentityAPI()
        let coordinator = SharingRefreshCoordinator(store: store, api: api)

        let refresh = Task { try await coordinator.refresh() }
        await api.waitUntilRequested()
        try store.completeSharingLeave(workspaceID: saved.workspaceID)
        await api.succeed(with: saved)

        let result = try await refresh.value
        XCTAssertEqual(result, .localOnly)
        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertTrue(try store.subscriptions().isEmpty)
        XCTAssertEqual(try store.categories().count, 16)
    }
}

private actor FakeSharingIdentityAPI: SharingIdentityAPI {
    private let result: Result<ValidatedSharingSnapshot, SharingAPIError>
    init(result: Result<ValidatedSharingSnapshot, SharingAPIError>) { self.result = result }
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot { try result.get() }
}

private actor CountingSharingIdentityAPI: SharingIdentityAPI {
    private(set) var fetchCount = 0
    private let snapshot: ValidatedSharingSnapshot

    init(snapshot: ValidatedSharingSnapshot) {
        self.snapshot = snapshot
    }

    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot {
        fetchCount += 1
        try await Task.sleep(for: .milliseconds(50))
        return snapshot
    }
}

private actor SuspendedSharingIdentityAPI: SharingIdentityAPI {
    private var requested = false
    private var continuation: CheckedContinuation<ValidatedSharingSnapshot, Error>?

    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot {
        requested = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func waitUntilRequested() async {
        while !requested { await Task.yield() }
    }

    func succeed(with snapshot: ValidatedSharingSnapshot) {
        continuation?.resume(returning: snapshot)
        continuation = nil
    }
}

private func identitySnapshot(
    role: String,
    name: String = "共有登録",
    workspaceRevision: Int64 = 3
) throws -> ValidatedSharingSnapshot {
    let member = role == "MEMBER"
    let ownerID = "11111111-1111-4111-8111-111111111111"
    let selfID = member ? "22222222-2222-4222-8222-222222222222" : ownerID
    let members = member
        ? [SharingMemberInput(membershipID: ownerID, role: "OWNER", label: "オーナー"), SharingMemberInput(membershipID: selfID, role: "MEMBER", label: "家族")]
        : [SharingMemberInput(membershipID: ownerID, role: "OWNER", label: "オーナー")]
    return try ValidatedSharingSnapshot(
        snapshot: SharingSnapshotInput(
            workspaceID: "33333333-3333-4333-8333-333333333333",
            workspaceRevision: workspaceRevision,
            members: members,
            categories: [SharingCategoryInput(id: "44444444-4444-4444-8444-444444444444", name: "動画", color: "#42A5F5", revision: 1, createdAt: 10, updatedAt: 20)],
            subscriptions: [SharingSubscriptionInput(id: "55555555-5555-4555-8555-555555555555", serviceName: name, billingCycle: "MONTHLY", amount: 1_200, currency: "JPY", categoryID: "44444444-4444-4444-8444-444444444444", status: "ACTIVE", revision: 1, createdAt: 10, updatedAt: 20)]
        ),
        selfMembership: SharingSelfMembershipInput(membershipID: selfID, role: role)
    )
}
