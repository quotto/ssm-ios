import Foundation

public enum SharingIdentityCheckResult: Equatable, Sendable {
    case localOnly
    case restored(workspaceID: UUID)
    case replacementRequiresConfirmation(workspaceID: UUID)
    case refreshed(workspaceID: UUID)
    case membershipRevoked
    case workspaceDeleted
    case savedWorkspaceUnavailable
}

public protocol SharingIdentityAPI: Sendable {
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot
}

extension SharingAPIClient: SharingIdentityAPI {}

public final class SharingIdentityCoordinator: Sendable {
    private let store: LocalStore
    private let api: any SharingIdentityAPI

    public init(store: LocalStore, api: any SharingIdentityAPI) {
        self.store = store
        self.api = api
    }

    public func checkOnLaunch() async throws -> SharingIdentityCheckResult {
        let savedWorkspaceID = try store.sharingWorkspaceID()
        do {
            let snapshot = try await api.fetchWorkspace(workspaceHint: savedWorkspaceID)
            if let savedWorkspaceID {
                guard snapshot.workspaceID == savedWorkspaceID else { throw LocalStoreError.workspaceMismatch }
                try store.replaceSharedSnapshot(snapshot)
                return .refreshed(workspaceID: snapshot.workspaceID)
            }
            if try store.hasLocalUserChanges() {
                return .replacementRequiresConfirmation(workspaceID: snapshot.workspaceID)
            }
            try store.replaceSharedSnapshot(snapshot)
            return .restored(workspaceID: snapshot.workspaceID)
        } catch SharingAPIError.notFound {
            return savedWorkspaceID == nil ? .localOnly : .savedWorkspaceUnavailable
        } catch SharingAPIError.sharingRevoked {
            guard let savedWorkspaceID,
                  try store.sharingLifecycleState() == .sharedMember else { throw SharingAPIError.sharingRevoked }
            try store.completeSharingLeave(workspaceID: savedWorkspaceID)
            return .membershipRevoked
        } catch SharingAPIError.workspaceDeleted {
            guard let savedWorkspaceID else { throw SharingAPIError.workspaceDeleted }
            if try store.sharingLifecycleState() == .sharedOwner {
                try store.completeSharingWorkspaceDeletion(workspaceID: savedWorkspaceID)
            } else {
                try store.completeSharingLeave(workspaceID: savedWorkspaceID)
            }
            return .workspaceDeleted
        }
    }

    public func confirmRestore(workspaceID: UUID) async throws {
        guard try store.sharingWorkspaceID() == nil else { throw LocalStoreError.sharingAlreadyActive }
        let snapshot = try await api.fetchWorkspace(workspaceHint: nil)
        guard snapshot.workspaceID == workspaceID else { throw LocalStoreError.workspaceMismatch }
        try store.replaceSharedSnapshot(snapshot, replacingLocalData: true)
    }
}
