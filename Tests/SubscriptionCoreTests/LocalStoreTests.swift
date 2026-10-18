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
}
