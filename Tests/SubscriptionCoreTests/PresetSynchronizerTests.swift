import Foundation
import XCTest
@testable import SubscriptionCore

final class PresetSynchronizerTests: XCTestCase {
    func testNewerSnapshotReplacesAllPresetsAndRecordsSuccessfulLocalDate() async throws {
        let store = try LocalStore(inMemory: true)
        let previous = try makePreset(id: "old")
        let current = try makePreset(id: "new")
        let currentSnapshot = try PresetSnapshot(version: 12, presets: [current])
        try store.replacePresetSnapshot(PresetSnapshot(version: 10, presets: [previous]))
        let api = FakePresetAPI(version: 12, snapshot: currentSnapshot)
        let synchronizer = PresetSynchronizer(api: api, store: store)
        let now = ISO8601DateFormatter().date(from: "2026-10-18T12:00:00Z")!

        let result = try await synchronizer.synchronize(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        XCTAssertEqual(result, .updated(version: 12, count: 1))
        XCTAssertEqual(try store.presetSnapshot(), currentSnapshot)
        XCTAssertEqual(try store.lastPresetCheckLocalDate(), "2026-10-18")
        let counts = await api.callCounts()
        XCTAssertEqual(counts.version, 1)
        XCTAssertEqual(counts.presets, 1)
    }

    func testOlderMasterAfterNewerVersionCheckPreservesPreviousSnapshotAndDate() async throws {
        let store = try LocalStore(inMemory: true)
        let previous = try makePreset(id: "old")
        let oldSnapshot = try PresetSnapshot(version: 10, presets: [previous])
        try store.replacePresetSnapshot(oldSnapshot)
        try store.setLastPresetCheckLocalDate("2026-10-17")
        let api = FakePresetAPI(version: 12, snapshot: oldSnapshot)
        let synchronizer = PresetSynchronizer(api: api, store: store)
        let now = ISO8601DateFormatter().date(from: "2026-10-18T12:00:00Z")!

        do {
            _ = try await synchronizer.synchronize(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
            XCTFail("Expected stale snapshot to fail")
        } catch {
            XCTAssertEqual(error as? PresetSyncError, .snapshotOlderThanCheckedVersion)
        }

        XCTAssertEqual(try store.presetSnapshot(), oldSnapshot)
        XCTAssertEqual(try store.lastPresetCheckLocalDate(), "2026-10-17")
    }

    func testSameLocalDaySkipsNetworkRequests() async throws {
        let store = try LocalStore(inMemory: true)
        try store.setLastPresetCheckLocalDate("2026-10-18")
        let api = FakePresetAPI(version: 12, snapshot: try PresetSnapshot(version: 12, presets: []))
        let synchronizer = PresetSynchronizer(api: api, store: store)
        let now = ISO8601DateFormatter().date(from: "2026-10-18T12:00:00Z")!

        let result = try await synchronizer.synchronize(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        XCTAssertEqual(result, .skippedAlreadyCheckedToday)
        let counts = await api.callCounts()
        XCTAssertEqual(counts.version, 0)
        XCTAssertEqual(counts.presets, 0)
    }

    func testNewerVersionWithoutNewerSnapshotDoesNotUpdateSuccessfulCheckDate() async throws {
        let store = try LocalStore(inMemory: true)
        let oldSnapshot = try PresetSnapshot(version: 10, presets: [makePreset(id: "old")])
        try store.replacePresetSnapshot(oldSnapshot)
        try store.setLastPresetCheckLocalDate("2026-10-17")
        let api = FakePresetAPI(version: 10, snapshot: try PresetSnapshot(version: 10, presets: []))
        let synchronizer = PresetSynchronizer(api: api, store: store)
        let now = ISO8601DateFormatter().date(from: "2026-10-18T12:00:00Z")!

        let result = try await synchronizer.synchronize(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)

        XCTAssertEqual(result, .confirmedCurrent(version: 10))
        XCTAssertEqual(try store.presetSnapshot(), oldSnapshot)
        XCTAssertEqual(try store.lastPresetCheckLocalDate(), "2026-10-18")
        let counts = await api.callCounts()
        XCTAssertEqual(counts.version, 1)
        XCTAssertEqual(counts.presets, 0)
    }

    private func makePreset(id: String) throws -> Preset {
        try Preset(
            serviceID: id, serviceName: id.capitalized, planID: "standard", planName: "",
            category: "動画配信", monthlyPrice: try SubscriptionAmount(minorUnits: 1_200, currency: .jpy),
            annualPrice: nil, currency: .jpy
        )
    }
}

private actor FakePresetAPI: PresetAPI {
    private let version: Int64
    private let snapshot: PresetSnapshot
    private var versionCalls = 0
    private var presetCalls = 0

    init(version: Int64, snapshot: PresetSnapshot) {
        self.version = version
        self.snapshot = snapshot
    }

    func fetchVersion() async throws -> Int64 {
        versionCalls += 1
        return version
    }

    func fetchPresets() async throws -> PresetSnapshot {
        presetCalls += 1
        return snapshot
    }

    func callCounts() -> (version: Int, presets: Int) { (versionCalls, presetCalls) }
}
