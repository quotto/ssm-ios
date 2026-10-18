import Foundation

public enum PresetSyncResult: Equatable, Sendable {
    case skippedAlreadyCheckedToday
    case confirmedCurrent(version: Int64)
    case updated(version: Int64, count: Int)
}

public enum PresetSyncError: Error, Equatable, LocalizedError {
    case snapshotOlderThanCheckedVersion

    public var errorDescription: String? {
        switch self {
        case .snapshotOlderThanCheckedVersion: "プリセットの更新確認中に版が切り替わりました。次回起動時に再確認します"
        }
    }
}

public actor PresetSynchronizer {
    private let api: any PresetAPI
    private let store: LocalStore
    private var currentSync: Task<PresetSyncResult, Error>?

    public init(api: any PresetAPI, store: LocalStore) {
        self.api = api
        self.store = store
    }

    public func synchronize(now: Date = Date(), timeZone: TimeZone = .current) async throws -> PresetSyncResult {
        if let currentSync { return try await currentSync.value }
        let task = Task { try await self.performSynchronization(now: now, timeZone: timeZone) }
        currentSync = task
        do {
            let result = try await task.value
            currentSync = nil
            return result
        } catch {
            currentSync = nil
            throw error
        }
    }

    private func performSynchronization(now: Date, timeZone: TimeZone) async throws -> PresetSyncResult {
        let dateKey = Self.localDateKey(for: now, timeZone: timeZone)
        if try store.lastPresetCheckLocalDate() == dateKey { return .skippedAlreadyCheckedToday }

        let checkedVersion = try await api.fetchVersion()
        guard checkedVersion > 0, checkedVersion <= 9_007_199_254_740_991 else {
            throw PresetAPIError.invalidResponse
        }

        let storedSnapshot = try store.presetSnapshot()
        let result: PresetSyncResult
        if let storedSnapshot, storedSnapshot.version >= checkedVersion {
            result = .confirmedCurrent(version: storedSnapshot.version)
        } else {
            let downloaded = try await api.fetchPresets()
            guard downloaded.version >= checkedVersion else {
                throw PresetSyncError.snapshotOlderThanCheckedVersion
            }
            try store.replacePresetSnapshot(downloaded)
            result = .updated(version: downloaded.version, count: downloaded.presets.count)
        }

        // The version and complete preset set are committed first. If the separate date write fails,
        // the next launch will simply check the server again.
        try? store.setLastPresetCheckLocalDate(Self.localDateKey(for: Date(), timeZone: timeZone))
        return result
    }

    private static func localDateKey(for date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
