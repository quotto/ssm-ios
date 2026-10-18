import Foundation
import XCTest
@testable import SubscriptionCore

final class SharingUploadPlannerTests: XCTestCase {
    func testEmptyPlanUsesExactCanonicalJSONAndSHA256Checksum() throws {
        let plan = try SharingUploadPlan(categories: [], subscriptions: [])

        XCTAssertEqual(String(decoding: plan.canonicalBody, as: UTF8.self), #"{"categories":[],"subscriptions":[]}"#)
        XCTAssertEqual(plan.checksum, "sha256:55eab46c6477df99a872d9df60b3204680b201fa7cf2bdda4ea68418c83a0599")
        XCTAssertEqual(plan.categoryChunks, [])
        XCTAssertEqual(plan.subscriptionChunks, [])
    }

    func testCanonicalDataUsesServerKeyOrderAndEscapesStrings() throws {
        let categoryID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let subscriptionID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let category = try Category(id: categoryID, name: "Video", color: "#42a5f5")
        let item = Subscription(id: subscriptionID, name: "Video \"Plus\"", cycle: .monthly, amount: try .init(minorUnits: 1_230, currency: .usd), categoryID: categoryID)

        let plan = try SharingUploadPlan(categories: [category], subscriptions: [item])

        XCTAssertEqual(
            String(decoding: plan.canonicalBody, as: UTF8.self),
            ##"{"categories":[{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","name":"Video","color":"#42A5F5"}],"subscriptions":[{"id":"cccccccc-cccc-4ccc-8ccc-cccccccccccc","serviceName":"Video \"Plus\"","billingCycle":"MONTHLY","amount":1230,"currency":"USD","categoryId":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","status":"ACTIVE"}]}"##
        )
    }

    func testChunksAreSortedAndLimitedToOneHundredWithStableIndexes() throws {
        let subscriptions = try (0..<101).map { index in
            Subscription(
                id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index + 1))!,
                name: "登録\(index)",
                cycle: .monthly,
                amount: try .init(minorUnits: Int64(index), currency: .jpy)
            )
        }
        var mutationIndex = 0
        let plan = try SharingUploadPlan(categories: [], subscriptions: Array(subscriptions.reversed()), mutationID: {
            mutationIndex += 1
            return UUID(uuidString: String(format: "aaaaaaaa-aaaa-4aaa-8aaa-%012d", mutationIndex))!
        })

        XCTAssertEqual(plan.subscriptionCount, 101)
        XCTAssertEqual(plan.subscriptionChunks.map(\.index), [0, 1])
        XCTAssertEqual(plan.subscriptionChunks.map(\.mutationID).count, 2)
        XCTAssertNotEqual(plan.subscriptionChunks[0].mutationID, plan.subscriptionChunks[1].mutationID)
        XCTAssertTrue(String(decoding: plan.canonicalBody, as: UTF8.self).range(of: "00000000-0000-4000-8000-000000000001")!.lowerBound < String(decoding: plan.canonicalBody, as: UTF8.self).range(of: "00000000-0000-4000-8000-000000000101")!.lowerBound)
    }

    func testRejectsItemsReferencingCategoriesOutsideFixedSnapshot() throws {
        let item = Subscription(name: "なし", cycle: .monthly, amount: try .init(minorUnits: 0, currency: .jpy), categoryID: UUID())
        XCTAssertThrowsError(try SharingUploadPlan(categories: [], subscriptions: [item])) { error in
            XCTAssertEqual(error as? SharingUploadError, .invalidData)
        }
    }

    func testRejectsDuplicateChunkMutationIDs() throws {
        let subscriptions = try (0..<101).map { index in
            Subscription(name: "登録\(index)", cycle: .monthly, amount: try .init(minorUnits: Int64(index), currency: .jpy))
        }
        XCTAssertThrowsError(try SharingUploadPlan(categories: [], subscriptions: subscriptions) {
            UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        }) { error in
            XCTAssertEqual(error as? SharingUploadError, .invalidData)
        }
    }
}
