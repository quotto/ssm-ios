import Foundation

public enum SharingExitCoordinatorError: Error, Equatable, LocalizedError {
    case noPendingExit

    public var errorDescription: String? { "再開できる共有終了処理がありません" }
}

public protocol SharingExitAPI: Sendable {
    func leaveWorkspace(workspaceID: UUID, mutationID: UUID) async throws
    func deleteWorkspace(expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws
}

extension SharingAPIClient: SharingExitAPI {}

public final class SharingExitCoordinator {
    private let store: LocalStore
    private let api: any SharingExitAPI
    private let mutationID: () -> UUID

    public init(store: LocalStore, api: any SharingExitAPI, mutationID: @escaping () -> UUID = UUID.init) {
        self.store = store
        self.api = api
        self.mutationID = mutationID
    }

    public func leave(workspaceID: UUID) async throws {
        try store.beginSharingLeave(workspaceID: workspaceID, mutationID: mutationID())
        try await resumePendingExit()
    }

    public func deleteWorkspace(workspaceID: UUID, expectedRevision: Int64) async throws {
        try store.beginSharingWorkspaceDeletion(workspaceID: workspaceID, expectedRevision: expectedRevision, mutationID: mutationID())
        try await resumePendingExit()
    }

    public func resumePendingExit() async throws {
        guard let recovery = try store.pendingSharingExitRecovery() else { throw SharingExitCoordinatorError.noPendingExit }
        switch recovery.operationType {
        case "LEAVE":
            try await api.leaveWorkspace(workspaceID: recovery.workspaceID, mutationID: recovery.mutationID)
            try store.completeSharingLeave(workspaceID: recovery.workspaceID)
        case "CLOUD_DELETE":
            guard let revision = recovery.expectedWorkspaceRevision else { throw LocalStoreError.corruptedStore }
            try await api.deleteWorkspace(expectedRevision: revision, workspaceID: recovery.workspaceID, mutationID: recovery.mutationID)
            try store.completeSharingWorkspaceDeletion(workspaceID: recovery.workspaceID)
        default:
            throw LocalStoreError.corruptedStore
        }
    }
}
