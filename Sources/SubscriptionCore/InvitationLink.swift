import Foundation

public struct InvitationLink: Equatable, Sendable {
    public let token: String

    public init(url: URL, expectedHost: String) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == expectedHost.lowercased(),
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              components.path == components.percentEncodedPath else {
            throw InvitationLinkError.invalidURL
        }
        let pieces = components.path.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0].isEmpty, pieces[1] == "invite" else {
            throw InvitationLinkError.invalidURL
        }
        let token = String(pieces[2])
        guard Self.isValidToken(token) else { throw InvitationLinkError.invalidURL }
        self.token = token
    }

    public init(token: String) throws {
        guard Self.isValidToken(token) else { throw InvitationLinkError.invalidToken }
        self.token = token
    }

    private static func isValidToken(_ token: String) -> Bool {
        (43...128).contains(token.utf8.count)
            && token.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }
}

public enum InvitationLinkError: Error, Equatable, LocalizedError {
    case invalidURL
    case invalidToken

    public var errorDescription: String? { "招待リンクを確認できません" }
}

public struct InvitationPreview: Equatable, Sendable {
    public let label: String
    public let expiresAt: Int64
    public let canAccept: Bool

    public init(label: String, expiresAt: Int64, canAccept: Bool) throws {
        let scalars = Array(label.unicodeScalars)
        guard (1...30).contains(scalars.count),
              !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !CharacterSet.whitespacesAndNewlines.contains(scalars[0]),
              !CharacterSet.whitespacesAndNewlines.contains(scalars[scalars.count - 1]),
              (0...9_007_199_254_740_991).contains(expiresAt) else {
            throw SharingSnapshotError.invalidSnapshot
        }
        self.label = label
        self.expiresAt = expiresAt
        self.canAccept = canAccept
    }
}

public struct IssuedInvitation: Equatable, Sendable {
    public let url: URL
    public let expiresAt: Int64

    public init(url: URL, expectedHost: String, expiresAt: Int64) throws {
        _ = try InvitationLink(url: url, expectedHost: expectedHost)
        guard (1...9_007_199_254_740_991).contains(expiresAt) else {
            throw SharingSnapshotError.invalidSnapshot
        }
        self.url = url
        self.expiresAt = expiresAt
    }
}
