import Foundation

public enum SharingStartError: Error, Equatable, LocalizedError {
    case noPendingUpload
    case incompleteServerResponse
    case activatedSnapshotDoesNotMatchUpload
    case uploadExpiredWithoutWorkspace

    public var errorDescription: String? {
        switch self {
        case .noPendingUpload: "再開できる共有開始処理がありません"
        case .incompleteServerResponse: "共有開始のサーバー応答を復元できません"
        case .activatedSnapshotDoesNotMatchUpload: "共有開始後のデータが送信内容と一致しません"
        case .uploadExpiredWithoutWorkspace: "共有開始の有効期限が切れました。端末内のデータは残っているため、再度共有を開始できます"
        }
    }
}

public final class SharingStartCoordinator {
    private let store: LocalStore
    private let api: any SharingUploadAPI
    private let mutationID: () -> UUID

    public init(store: LocalStore, api: any SharingUploadAPI, mutationID: @escaping () -> UUID = UUID.init) {
        self.store = store
        self.api = api
        self.mutationID = mutationID
    }

    public func start(
        plan: SharingUploadPlan,
        consentVersion: String,
        consentedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) async throws -> ValidatedSharingSnapshot {
        try store.recordSharingConsent(version: consentVersion, consentedAt: consentedAt)
        try store.beginSharingUpload(plan: plan, createMutationID: mutationID(), activateMutationID: mutationID())
        return try await resumePendingUpload()
    }

    public func resumePendingUpload() async throws -> ValidatedSharingSnapshot {
        guard var recovery = try store.sharingUploadRecovery() else { throw SharingStartError.noPendingUpload }

        if recovery.workspaceID == nil && recovery.uploadID == nil {
            let created = try await api.startWorkspaceUpload(plan: recovery.plan, mutationID: recovery.createMutationID)
            try store.recordSharingUploadStart(
                workspaceID: created.workspaceID,
                uploadID: created.uploadID,
                expiresAt: created.expiresAt,
                createMutationID: recovery.createMutationID
            )
            guard let updated = try store.sharingUploadRecovery() else { throw SharingStartError.incompleteServerResponse }
            recovery = updated
        }
        guard let workspaceID = recovery.workspaceID, let uploadID = recovery.uploadID else {
            throw SharingStartError.incompleteServerResponse
        }

        for chunk in recovery.plan.categoryChunks + recovery.plan.subscriptionChunks where !recovery.isAccepted(chunk) {
            try store.setSharingUploadChunkState(kind: chunk.kind, index: chunk.index, state: "SENDING")
            try await api.upload(chunk, workspaceID: workspaceID, uploadID: uploadID)
            try store.setSharingUploadChunkState(kind: chunk.kind, index: chunk.index, state: "ACCEPTED")
        }

        let snapshot: ValidatedSharingSnapshot
        do {
            snapshot = try await api.activateWorkspaceUpload(
                workspaceID: workspaceID,
                uploadID: uploadID,
                mutationID: recovery.activateMutationID
            )
        } catch let error as SharingAPIError {
            guard case .server(_, "UPLOAD_INCOMPLETE") = error,
                  let expiresAt = recovery.expiresAt,
                  expiresAt <= Int64(Date().timeIntervalSince1970 * 1_000) - 10 * 60 * 1_000 else { throw error }
            do {
                let activeSnapshot = try await api.fetchWorkspace(workspaceHint: workspaceID)
                guard Self.matches(snapshot: activeSnapshot, plan: recovery.plan) else {
                    throw SharingStartError.activatedSnapshotDoesNotMatchUpload
                }
                try store.replaceSharedSnapshot(activeSnapshot, replacingLocalData: true)
                return activeSnapshot
            } catch SharingAPIError.notFound {
                try store.clearExpiredSharingUpload(createMutationID: recovery.createMutationID)
                throw SharingStartError.uploadExpiredWithoutWorkspace
            }
        }
        guard Self.matches(snapshot: snapshot, plan: recovery.plan) else {
            throw SharingStartError.activatedSnapshotDoesNotMatchUpload
        }
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
        return snapshot
    }

    private static func matches(snapshot: ValidatedSharingSnapshot, plan: SharingUploadPlan) -> Bool {
        guard snapshot.categories.count == plan.categories.count,
              snapshot.subscriptions.count == plan.subscriptions.count else { return false }
        let categories = snapshot.categories.map { SharedCategoryKey(id: $0.id, name: $0.name, color: $0.color) }
        let expectedCategories = plan.categories.map { SharedCategoryKey(id: $0.id, name: $0.name, color: $0.color) }
        let subscriptions = snapshot.subscriptions.map(\.item)
        return categories.sorted(by: { $0.id.uuidString < $1.id.uuidString }) == expectedCategories.sorted(by: { $0.id.uuidString < $1.id.uuidString })
            && subscriptions.sorted(by: { $0.id.uuidString < $1.id.uuidString }) == plan.subscriptions.sorted(by: { $0.id.uuidString < $1.id.uuidString })
    }
}

private struct SharedCategoryKey: Equatable {
    let id: UUID
    let name: String
    let color: String
}
