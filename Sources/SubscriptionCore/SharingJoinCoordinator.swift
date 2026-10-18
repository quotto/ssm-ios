import Foundation

public enum SharingJoinError: Error, Equatable, LocalizedError {
    case invitationCannotBeAccepted
    case noPendingJoin
    case membershipNotFound

    public var errorDescription: String? {
        switch self {
        case .invitationCannotBeAccepted: "この招待には参加できません"
        case .noPendingJoin: "再開できる招待参加処理がありません"
        case .membershipNotFound: "共有への参加を確認できませんでした。招待URLを開き直してください"
        }
    }
}

public final class SharingJoinCoordinator {
    private let store: LocalStore
    private let api: any SharingJoinAPI
    private let mutationID: () -> UUID

    public init(store: LocalStore, api: any SharingJoinAPI, mutationID: @escaping () -> UUID = UUID.init) {
        self.store = store
        self.api = api
        self.mutationID = mutationID
    }

    public func preview(token: String) async throws -> InvitationPreview {
        try await api.previewInvitation(token: token)
    }

    public func accept(token: String, replacingLocalData: Bool = false) async throws -> ValidatedSharingSnapshot {
        let preview = try await api.previewInvitation(token: token)
        guard preview.canAccept else { throw SharingJoinError.invitationCannotBeAccepted }
        try store.beginSharingJoin()
        do {
            let snapshot = try await api.acceptInvitation(token: token, mutationID: mutationID())
            try store.replaceSharedSnapshot(snapshot, replacingLocalData: replacingLocalData)
            return snapshot
        } catch let error as SharingAPIError {
            if error == .invitationUnavailable || error == .workspaceFull || error == .alreadyMember {
                try store.clearSharingJoinRecovery()
            }
            throw error
        }
    }

    public func resumePendingJoin(replacingLocalData: Bool = false) async throws -> ValidatedSharingSnapshot {
        guard try store.pendingSharingOperationType() == "JOIN" else { throw SharingJoinError.noPendingJoin }
        do {
            let snapshot = try await api.fetchWorkspace(workspaceHint: nil)
            try store.replaceSharedSnapshot(snapshot, replacingLocalData: replacingLocalData)
            return snapshot
        } catch SharingAPIError.notFound {
            try store.clearSharingJoinRecovery()
            throw SharingJoinError.membershipNotFound
        }
    }
}
