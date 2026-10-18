import XCTest
import CoreData
@testable import SubscriptionCore

final class LocalStoreTests: XCTestCase {
    func testFirstLaunchCreatesAllDefaultCategoriesExactlyOnce() throws {
        let store = try LocalStore(inMemory: true)

        XCTAssertEqual(try store.categories().map(\.name), DefaultCategories.all.map(\.name).sorted())
        XCTAssertEqual(try store.categories().count, 16)
        try store.initializeIfNeeded()
        XCTAssertEqual(try store.categories().count, 16)
    }

    func testSubscriptionPersistsAndCategoryDeletionNullifiesReference() throws {
        let store = try LocalStore(inMemory: true)
        let category = try XCTUnwrap(store.categories().first)
        let item = Subscription(
            name: "動画サービス",
            cycle: .monthly,
            amount: try SubscriptionAmount(minorUnits: 1_200, currency: .jpy),
            categoryID: category.id
        )

        try store.add(item)
        XCTAssertEqual(try store.subscriptions(), [item])

        try store.deleteCategory(id: category.id)
        XCTAssertNil(try XCTUnwrap(store.subscriptions().first).categoryID)
    }

    func testCategoryNameUniquenessAndSubscriptionLimitAreCheckedBeforeSave() throws {
        let store = try LocalStore(inMemory: true, subscriptionLimit: 1)
        XCTAssertThrowsError(try store.addCategory(name: "動画配信", color: "#EF5350"))

        let first = Subscription(name: "一つ目", cycle: .monthly, amount: try .init(minorUnits: 0, currency: .jpy))
        let second = Subscription(name: "二つ目", cycle: .monthly, amount: try .init(minorUnits: 0, currency: .jpy))
        try store.add(first)
        XCTAssertThrowsError(try store.add(second))
        XCTAssertEqual(try store.subscriptions(), [first])
    }

    func testPersistentStoreRestoresSubscriptionsCategoriesAndSettings() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("store.sqlite")
        let original = try LocalStore(storeURL: url)
        let customCategory = try original.addCategory(name: "生活", color: "#42A5F5")
        let item = Subscription(
            name: "保存テスト",
            cycle: .annual,
            amount: try SubscriptionAmount(minorUnits: 12_345, currency: .usd),
            categoryID: customCategory.id,
            status: .inactive
        )
        try original.add(item)
        try original.setExchangeRate(172)
        XCTAssertTrue(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false)

        let reopened = try LocalStore(storeURL: url)
        XCTAssertEqual(try reopened.subscriptions(), [item])
        XCTAssertEqual(try reopened.categories().first(where: { $0.id == customCategory.id }), customCategory)
        XCTAssertEqual(try reopened.exchangeRate(), 172)
    }

    func testUpdatingSubscriptionPreservesIDAndCanRemoveItsCategory() throws {
        let store = try LocalStore(inMemory: true)
        let category = try XCTUnwrap(store.categories().first)
        let item = Subscription(name: "変更前", cycle: .monthly, amount: try .init(minorUnits: 100, currency: .jpy), categoryID: category.id)
        try store.add(item)
        let updated = Subscription(id: item.id, name: "変更後", cycle: .annual, amount: try .init(minorUnits: 2_500, currency: .jpy))

        try store.update(updated)

        XCTAssertEqual(try store.subscriptions(), [updated])
    }

    func testPresetSnapshotAndVersionAreSavedAndReplacedTogether() throws {
        let store = try LocalStore(inMemory: true)
        let first = try Preset(
            serviceID: "example-video", serviceName: "Example Video", planID: "standard",
            planName: "スタンダード", category: "動画配信",
            monthlyPrice: try SubscriptionAmount(minorUnits: 1_200, currency: .jpy),
            annualPrice: nil, currency: .jpy
        )
        let second = try Preset(
            serviceID: "music", serviceName: "音楽", planID: "premium",
            planName: "プレミアム", category: "音楽",
            monthlyPrice: nil,
            annualPrice: try SubscriptionAmount(minorUnits: 12_000, currency: .jpy),
            currency: .jpy
        )
        let firstSnapshot = try PresetSnapshot(version: 10, presets: [first])
        let secondSnapshot = try PresetSnapshot(version: 11, presets: [second])

        XCTAssertNil(try store.presetSnapshot())
        try store.replacePresetSnapshot(firstSnapshot)
        let firstStored = try XCTUnwrap(store.presetSnapshot())
        XCTAssertEqual(firstStored, firstSnapshot)

        try store.replacePresetSnapshot(secondSnapshot)
        let secondStored = try XCTUnwrap(store.presetSnapshot())
        XCTAssertEqual(secondStored, secondSnapshot)
    }

    func testPresetCheckDateCanBeStoredWithoutTouchingPresetVersion() throws {
        let store = try LocalStore(inMemory: true)
        try store.setLastPresetCheckLocalDate("2026-10-18")

        XCTAssertEqual(try store.lastPresetCheckLocalDate(), "2026-10-18")
        XCTAssertNil(try store.presetSnapshot())
    }

    func testApplyingSharedSnapshotRequiresLocalReplacementApprovalAndPreservesSettings() throws {
        let store = try LocalStore(inMemory: true)
        try store.setExchangeRate(172)
        let local = Subscription(name: "端末の登録", cycle: .monthly, amount: try .init(minorUnits: 500, currency: .jpy))
        try store.add(local)
        let shared = try makeSharedSnapshot(revision: 5)

        XCTAssertThrowsError(try store.replaceSharedSnapshot(shared)) { error in
            XCTAssertEqual(error as? LocalStoreError, .localDataReplacementRequiresConfirmation)
        }
        XCTAssertEqual(try store.subscriptions(), [local])
        XCTAssertNil(try store.sharingWorkspaceID())

        try store.replaceSharedSnapshot(shared, replacingLocalData: true)

        XCTAssertEqual(try store.subscriptions().map(\.id), [UUID(uuidString: "33333333-3333-4333-8333-333333333333")!])
        XCTAssertEqual(try store.categories().map(\.color), ["#42A5F5"])
        XCTAssertEqual(try store.exchangeRate(), 172)
        XCTAssertEqual(try store.sharingWorkspaceID(), UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        XCTAssertEqual(try store.sharingLifecycleState(), .sharedOwner)
        XCTAssertEqual(try store.sharingMembers().count, 1)
        XCTAssertFalse(try store.hasLocalUserChanges())
    }

    func testSharedSnapshotCannotSilentlySwitchWorkspaceOrMoveBackwards() throws {
        let store = try LocalStore(inMemory: true)
        let current = try makeSharedSnapshot(revision: 5)
        try store.replaceSharedSnapshot(current)
        let differentWorkspace = try makeSharedSnapshot(revision: 8, workspaceID: "00000000-0000-4000-8000-000000000002")
        XCTAssertThrowsError(try store.replaceSharedSnapshot(differentWorkspace)) { error in
            XCTAssertEqual(error as? LocalStoreError, .workspaceMismatch)
        }
        let older = try makeSharedSnapshot(revision: 4)
        XCTAssertThrowsError(try store.replaceSharedSnapshot(older)) { error in
            XCTAssertEqual(error as? LocalStoreError, .staleSharingSnapshot)
        }
        XCTAssertEqual(try store.sharingWorkspaceID(), current.workspaceID)
        XCTAssertEqual(try store.subscriptions().first?.name, "共有登録")
    }

    func testSharingUploadSnapshotAndMutationIDsSurviveStoreReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("store.sqlite")
        let original = try LocalStore(storeURL: url)
        let category = try XCTUnwrap(original.categories().first)
        let item = Subscription(name: "回復テスト", cycle: .annual, amount: try .init(minorUnits: 12_340, currency: .usd), categoryID: category.id)
        try original.add(item)
        let categories = try original.categories()
        let subscriptions = try original.subscriptions()
        var generated = 0
        let plan = try SharingUploadPlan(categories: categories, subscriptions: subscriptions, mutationID: {
            generated += 1
            return UUID(uuidString: String(format: "aaaaaaaa-aaaa-4aaa-8aaa-%012d", generated))!
        })
        let createMutationID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let activateMutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!

        try original.beginSharingUpload(plan: plan, createMutationID: createMutationID, activateMutationID: activateMutationID, createdAt: 100)
        try original.setSharingUploadChunkState(kind: .category, index: 0, state: "SENDING")
        try original.recordSharingUploadStart(
            workspaceID: UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!,
            uploadID: UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")!,
            expiresAt: 500,
            createMutationID: createMutationID
        )

        let reopened = try LocalStore(storeURL: url)
        let recovery = try XCTUnwrap(reopened.sharingUploadRecovery())
        XCTAssertEqual(recovery.plan.checksum, plan.checksum)
        XCTAssertEqual(recovery.plan.categories, plan.categories)
        XCTAssertEqual(recovery.plan.subscriptions, plan.subscriptions)
        XCTAssertEqual(recovery.createMutationID, createMutationID)
        XCTAssertEqual(recovery.activateMutationID, activateMutationID)
        XCTAssertEqual(recovery.workspaceID?.uuidString.lowercased(), "dddddddd-dddd-4ddd-8ddd-dddddddddddd")
        XCTAssertEqual(recovery.uploadID?.uuidString.lowercased(), "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")
        XCTAssertTrue(recovery.acceptedChunks.isEmpty)
        XCTAssertEqual(recovery.plan.categoryChunks.first?.mutationID.uuidString.lowercased(), "aaaaaaaa-aaaa-4aaa-8aaa-000000000001")
        XCTAssertEqual(try reopened.subscriptions(), [item])
    }

    func testSharedMutationRequestBodyAndRevisionAreDurableUntilSnapshotApply() throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try makeSharedSnapshot(revision: 1)
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let mutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let targetID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let body = Data(##"{"color":"#42A5F5","expectedRevision":7,"name":"動画"}"##.utf8)

        try store.beginSharingMutation(
            operationType: "CATEGORY_UPDATE", targetID: targetID, mutationID: mutationID,
            expectedRevision: 7, requestBody: body
        )

        let recovery = try XCTUnwrap(store.pendingSharingMutation())
        XCTAssertEqual(recovery.operationType, "CATEGORY_UPDATE")
        XCTAssertEqual(recovery.targetID, targetID)
        XCTAssertEqual(recovery.mutationID, mutationID)
        XCTAssertEqual(recovery.expectedRevision, 7)
        XCTAssertEqual(recovery.requestBody, body)
        XCTAssertEqual(recovery.workspaceID, snapshot.workspaceID)

        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        XCTAssertNil(try store.pendingSharingMutation())
    }

    func testMemberDeletionRecoveryPersistsWithoutRequestBody() throws {
        let store = try LocalStore(inMemory: true)
        let snapshot = try makeSharedSnapshot(revision: 1)
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        let membershipID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let mutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!

        try store.beginSharingMutation(
            operationType: "MEMBER_DELETE", targetID: membershipID, mutationID: mutationID,
            requestBody: nil
        )

        let recovery = try XCTUnwrap(store.pendingSharingMutation())
        XCTAssertEqual(recovery.operationType, "MEMBER_DELETE")
        XCTAssertEqual(recovery.targetID, membershipID)
        XCTAssertEqual(recovery.mutationID, mutationID)
        XCTAssertNil(recovery.requestBody)
    }

    func testMemberCannotStartOwnerOnlyMemberMutation() throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try makeMemberSharedSnapshot(), replacingLocalData: true)

        XCTAssertThrowsError(try store.beginSharingMutation(
            operationType: "MEMBER_DELETE",
            targetID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            mutationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            requestBody: nil
        )) { error in
            XCTAssertEqual(error as? LocalStoreError, .sharedDataReadOnly)
        }
        XCTAssertNil(try store.pendingSharingMutation())
    }

    func testSharedItemRevisionsAreAvailableForOptimisticMutationChecks() throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try makeSharedSnapshot(revision: 1), replacingLocalData: true)

        XCTAssertEqual(try store.sharingCategoryRevision(id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!), 1)
        XCTAssertEqual(try store.sharingSubscriptionRevision(id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!), 1)
        XCTAssertThrowsError(try store.sharingCategoryRevision(id: UUID()))
    }

    func testConfirmedMemberLeaveClearsSharedDataAndRestoresFreshDefaultCategories() throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try makeMemberSharedSnapshot(), replacingLocalData: true)

        try store.completeSharingLeave(workspaceID: try XCTUnwrap(store.sharingWorkspaceID()))

        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertTrue(try store.subscriptions().isEmpty)
        XCTAssertEqual(try store.categories().map(\.name), DefaultCategories.all.map(\.name).sorted())
        XCTAssertTrue(try store.hasLocalUserChanges() == false)
    }

    func testConfirmedOwnerWorkspaceDeletionKeepsDataAsLocalChanges() throws {
        let store = try LocalStore(inMemory: true)
        try store.replaceSharedSnapshot(try makeSharedSnapshot(revision: 1), replacingLocalData: true)
        let originalSubscriptions = try store.subscriptions()
        let originalCategories = try store.categories()
        let workspaceID = try XCTUnwrap(store.sharingWorkspaceID())

        try store.completeSharingWorkspaceDeletion(workspaceID: workspaceID)

        XCTAssertNil(try store.sharingWorkspaceID())
        XCTAssertEqual(try store.subscriptions(), originalSubscriptions)
        XCTAssertEqual(try store.categories(), originalCategories)
        XCTAssertTrue(try store.hasLocalUserChanges())
    }

    func testExpiredUploadCleanupRequiresTenMinuteGraceAndPreservesLocalRows() throws {
        let store = try LocalStore(inMemory: true)
        let categories = try store.categories()
        let plan = try SharingUploadPlan(categories: categories, subscriptions: [])
        let createID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        try store.beginSharingUpload(
            plan: plan,
            createMutationID: createID,
            activateMutationID: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            createdAt: 1
        )
        try store.recordSharingUploadStart(
            workspaceID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            uploadID: UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!,
            expiresAt: 100,
            createMutationID: createID
        )

        XCTAssertThrowsError(try store.clearExpiredSharingUpload(createMutationID: createID, now: 600_099))
        try store.clearExpiredSharingUpload(createMutationID: createID, now: 600_100)

        XCTAssertNil(try store.sharingUploadRecovery())
        XCTAssertEqual(try store.categories(), categories)
        XCTAssertNil(try store.sharingWorkspaceID())
    }

    private func makeSharedSnapshot(revision: Int64, workspaceID: String = "00000000-0000-4000-8000-000000000001") throws -> ValidatedSharingSnapshot {
        let snapshot = SharingSnapshotInput(
            workspaceID: workspaceID,
            workspaceRevision: revision,
            members: [SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER", label: "オーナー")],
            categories: [SharingCategoryInput(id: "22222222-2222-4222-8222-222222222222", name: "動画", color: "#42a5f5", revision: 1, createdAt: 10, updatedAt: 20)],
            subscriptions: [SharingSubscriptionInput(id: "33333333-3333-4333-8333-333333333333", serviceName: "共有登録", billingCycle: "MONTHLY", amount: 1_200, currency: "JPY", categoryID: "22222222-2222-4222-8222-222222222222", status: "ACTIVE", revision: 1, createdAt: 10, updatedAt: 20)]
        )
        return try ValidatedSharingSnapshot(snapshot: snapshot, selfMembership: SharingSelfMembershipInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER"))
    }

    private func makeMemberSharedSnapshot() throws -> ValidatedSharingSnapshot {
        try ValidatedSharingSnapshot(
            snapshot: SharingSnapshotInput(
                workspaceID: "00000000-0000-4000-8000-000000000001",
                workspaceRevision: 1,
                members: [
                    SharingMemberInput(membershipID: "11111111-1111-4111-8111-111111111111", role: "OWNER", label: "オーナー"),
                    SharingMemberInput(membershipID: "22222222-2222-4222-8222-222222222222", role: "MEMBER", label: "家族")
                ],
                categories: [SharingCategoryInput(id: "33333333-3333-4333-8333-333333333333", name: "動画", color: "#42A5F5", revision: 1, createdAt: 10, updatedAt: 20)],
                subscriptions: [SharingSubscriptionInput(id: "44444444-4444-4444-8444-444444444444", serviceName: "共有登録", billingCycle: "MONTHLY", amount: 1_200, currency: "JPY", categoryID: "33333333-3333-4333-8333-333333333333", status: "ACTIVE", revision: 1, createdAt: 10, updatedAt: 20)]
            ),
            selfMembership: SharingSelfMembershipInput(membershipID: "22222222-2222-4222-8222-222222222222", role: "MEMBER")
        )
    }
}
