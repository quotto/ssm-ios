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

/// Coalesces explicit refresh requests so every screen observes one complete
/// workspace snapshot instead of starting independent fetches.
public actor SharingRefreshCoordinator {
    private let identityCoordinator: SharingIdentityCoordinator
    private var inFlightRefresh: Task<SharingIdentityCheckResult, Error>?

    public init(store: LocalStore, api: any SharingIdentityAPI) {
        identityCoordinator = SharingIdentityCoordinator(store: store, api: api)
    }

    public func refresh() async throws -> SharingIdentityCheckResult {
        if let inFlightRefresh {
            return try await inFlightRefresh.value
        }

        let identityCoordinator = self.identityCoordinator
        let refresh = Task {
            try await identityCoordinator.checkOnLaunch()
        }
        inFlightRefresh = refresh

        do {
            let result = try await refresh.value
            inFlightRefresh = nil
            return result
        } catch {
            inFlightRefresh = nil
            throw error
        }
    }
}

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
                guard try store.sharingWorkspaceID() == savedWorkspaceID else {
                    return .localOnly
                }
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
            guard let savedWorkspaceID else { return .localOnly }
            return try store.sharingWorkspaceID() == savedWorkspaceID ? .savedWorkspaceUnavailable : .localOnly
        } catch SharingAPIError.sharingRevoked {
            guard let savedWorkspaceID else { throw SharingAPIError.sharingRevoked }
            guard try store.sharingWorkspaceID() == savedWorkspaceID else { return .localOnly }
            guard try store.sharingLifecycleState() == .sharedMember else { throw SharingAPIError.sharingRevoked }
            try store.completeSharingLeave(workspaceID: savedWorkspaceID)
            return .membershipRevoked
        } catch SharingAPIError.workspaceDeleted {
            guard let savedWorkspaceID,
                  try store.sharingWorkspaceID() == savedWorkspaceID else { return .localOnly }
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
