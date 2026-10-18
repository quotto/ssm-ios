import Foundation

public struct SharingUploadStartResponse: Equatable, Sendable {
    public let workspaceID: UUID
    public let uploadID: UUID
    public let expiresAt: Int64
}

public enum SharingAPIError: Error, Equatable, LocalizedError {
    case invalidBaseURL
    case missingIDToken
    case unauthorized
    case notFound
    case sharingRevoked
    case workspaceDeleted
    case invitationUnavailable
    case alreadyMember
    case workspaceFull
    case serviceUnavailable
    case server(status: Int, code: String)
    case httpStatus(Int)
    case invalidResponse
    case transportFailure

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL: "API接続先の設定が不正です"
        case .missingIDToken: "認証情報を取得できませんでした"
        case .unauthorized: "認証を確認できませんでした"
        case .notFound: "共有データが見つかりません"
        case .sharingRevoked: "共有から削除されています"
        case .workspaceDeleted: "共有データは削除されています"
        case .invitationUnavailable: "招待は有効期限切れか、利用できません"
        case .alreadyMember: "すでに共有へ参加しています"
        case .workspaceFull: "共有の参加人数が上限に達しています"
        case .serviceUnavailable: "サーバーが一時的に利用できません"
        case .server: "共有サーバーが要求を処理できませんでした"
        case .httpStatus: "サーバーが予期しない応答を返しました"
        case .invalidResponse: "共有サーバーの応答が仕様に適合しません"
        case .transportFailure: "通信に失敗しました"
        }
    }
}

public protocol SharingUploadAPI: Sendable {
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot
    func startWorkspaceUpload(plan: SharingUploadPlan, mutationID: UUID) async throws -> SharingUploadStartResponse
    func upload(_ chunk: SharingUploadChunk, workspaceID: UUID, uploadID: UUID) async throws
    func activateWorkspaceUpload(workspaceID: UUID, uploadID: UUID, mutationID: UUID) async throws -> ValidatedSharingSnapshot
}

public protocol SharingJoinAPI: Sendable {
    func fetchWorkspace(workspaceHint: UUID?) async throws -> ValidatedSharingSnapshot
    func previewInvitation(token: String) async throws -> InvitationPreview
    func acceptInvitation(token: String, mutationID: UUID) async throws -> ValidatedSharingSnapshot
}

public protocol SharingInvitationAPI: Sendable {
    func createInvitation(label: String, workspaceID: UUID) async throws -> IssuedInvitation
}

public final class SharingAPIClient: SharingUploadAPI, SharingJoinAPI, SharingInvitationAPI, @unchecked Sendable {
    private let baseURL: URL
    private let tokenProvider: any IDTokenProvider
    private let session: URLSession

    public init(baseURL: URL, tokenProvider: any IDTokenProvider, session: URLSession = .shared) throws {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port == nil, components.path.isEmpty || components.path == "/" else {
            throw SharingAPIError.invalidBaseURL
        }
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.session = session
    }

    public func fetchWorkspace(workspaceHint: UUID? = nil) async throws -> ValidatedSharingSnapshot {
        let data = try await sendRequest(path: "/v1/sharing/workspace", method: "GET", workspaceHint: workspaceHint)
        do {
            let envelope = try JSONDecoder().decode(WorkspaceStateDTO.self, from: data)
            return try ValidatedSharingSnapshot(
                snapshot: envelope.snapshot.input,
                selfMembership: envelope.selfMembership.input
            )
        } catch is SharingSnapshotError {
            throw SharingAPIError.invalidResponse
        } catch let error as SharingAPIError {
            throw error
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    public func startWorkspaceUpload(plan: SharingUploadPlan, mutationID: UUID) async throws -> SharingUploadStartResponse {
        let body = try JSONSerialization.data(withJSONObject: [
            "categoryCount": plan.categoryCount,
            "subscriptionCount": plan.subscriptionCount,
            "checksum": plan.checksum
        ], options: [.sortedKeys])
        let data = try await sendRequest(
            path: "/v1/sharing/workspaces",
            method: "POST",
            body: body,
            mutationID: mutationID,
            expectedStatusCodes: [201]
        )
        do {
            return try JSONDecoder().decode(SharingUploadStartDTO.self, from: data).response
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    public func upload(_ chunk: SharingUploadChunk, workspaceID: UUID, uploadID: UUID) async throws {
        let kindPath = chunk.kind == .category ? "categories" : "subscriptions"
        let data = try await sendRequest(
            path: "/v1/sharing/workspaces/\(workspaceID.uuidString.lowercased())/uploads/\(uploadID.uuidString.lowercased())/\(kindPath)/\(chunk.index)",
            method: "PUT",
            body: chunk.body,
            mutationID: chunk.mutationID,
            expectedStatusCodes: [200]
        )
        do { try JSONDecoder().decode(UploadProgressDTO.self, from: data).validate() }
        catch { throw SharingAPIError.invalidResponse }
    }

    public func activateWorkspaceUpload(workspaceID: UUID, uploadID: UUID, mutationID: UUID) async throws -> ValidatedSharingSnapshot {
        let data = try await sendRequest(
            path: "/v1/sharing/workspaces/\(workspaceID.uuidString.lowercased())/uploads/\(uploadID.uuidString.lowercased())/activate",
            method: "POST",
            mutationID: mutationID,
            expectedStatusCodes: [201]
        )
        do {
            let envelope = try JSONDecoder().decode(WorkspaceStateDTO.self, from: data)
            return try ValidatedSharingSnapshot(snapshot: envelope.snapshot.input, selfMembership: envelope.selfMembership.input)
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    public func previewInvitation(token: String) async throws -> InvitationPreview {
        let validatedToken: String
        do { validatedToken = try InvitationLink(token: token).token }
        catch { throw SharingAPIError.invalidResponse }
        let data = try await sendRequest(path: "/v1/sharing/invitations/\(validatedToken)", method: "GET")
        do {
            return try JSONDecoder().decode(InvitationPreviewDTO.self, from: data).preview
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    public func acceptInvitation(token: String, mutationID: UUID) async throws -> ValidatedSharingSnapshot {
        let validatedToken: String
        do { validatedToken = try InvitationLink(token: token).token }
        catch { throw SharingAPIError.invalidResponse }
        let data = try await sendRequest(
            path: "/v1/sharing/invitations/\(validatedToken)/accept",
            method: "POST",
            mutationID: mutationID
        )
        do {
            let envelope = try JSONDecoder().decode(WorkspaceStateDTO.self, from: data)
            return try ValidatedSharingSnapshot(snapshot: envelope.snapshot.input, selfMembership: envelope.selfMembership.input)
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    public func createInvitation(label: String, workspaceID: UUID) async throws -> IssuedInvitation {
        let scalars = Array(label.unicodeScalars)
        guard (1...30).contains(scalars.count),
              !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let first = scalars.first, !CharacterSet.whitespacesAndNewlines.contains(first),
              let last = scalars.last, !CharacterSet.whitespacesAndNewlines.contains(last) else {
            throw SharingAPIError.invalidResponse
        }
        let body = try JSONSerialization.data(withJSONObject: ["label": label], options: [.sortedKeys])
        let data = try await sendRequest(
            path: "/v1/sharing/invitations",
            method: "POST",
            body: body,
            workspaceHint: workspaceID,
            expectedStatusCodes: [201]
        )
        do {
            let dto = try JSONDecoder().decode(InvitationCreatedDTO.self, from: data)
            return try IssuedInvitation(url: dto.url, expectedHost: baseURL.host ?? "", expiresAt: dto.expiresAt)
        } catch {
            throw SharingAPIError.invalidResponse
        }
    }

    private func sendRequest(
        path: String,
        method: String,
        body: Data? = nil,
        mutationID: UUID? = nil,
        workspaceHint: UUID? = nil,
        expectedStatusCodes: Set<Int> = [200]
    ) async throws -> Data {
        let token: String
        do { token = try await tokenProvider.validIDToken() }
        catch { throw SharingAPIError.missingIDToken }
        guard token.utf8.count <= 8_000,
              token.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw SharingAPIError.missingIDToken
        }
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let mutationID { request.setValue(mutationID.uuidString.lowercased(), forHTTPHeaderField: "X-Mutation-Id") }
        if let workspaceHint {
            request.setValue(workspaceHint.uuidString.lowercased(), forHTTPHeaderField: "X-Workspace-Id")
        }

        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw SharingAPIError.transportFailure }
        guard let httpResponse = response as? HTTPURLResponse else { throw SharingAPIError.invalidResponse }
        guard expectedStatusCodes.contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 { throw SharingAPIError.unauthorized }
            if httpResponse.statusCode == 503 { throw SharingAPIError.serviceUnavailable }
            let code = Self.errorCode(from: data)
            switch code {
            case "NOT_FOUND": throw SharingAPIError.notFound
            case "SHARING_REVOKED": throw SharingAPIError.sharingRevoked
            case "WORKSPACE_DELETED": throw SharingAPIError.workspaceDeleted
            case "INVITATION_UNAVAILABLE": throw SharingAPIError.invitationUnavailable
            case "ALREADY_MEMBER": throw SharingAPIError.alreadyMember
            case "WORKSPACE_FULL": throw SharingAPIError.workspaceFull
            case let code? where !code.isEmpty: throw SharingAPIError.server(status: httpResponse.statusCode, code: code)
            default: throw SharingAPIError.httpStatus(httpResponse.statusCode)
            }
        }
        guard let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
              contentType.hasPrefix("application/json") else {
            throw SharingAPIError.invalidResponse
        }
        return data
    }

    private static func errorCode(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let code = error["code"] as? String,
              !code.isEmpty else { return nil }
        return code
    }
}

private struct WorkspaceStateDTO: Decodable {
    let snapshot: WorkspaceSnapshotDTO
    let selfMembership: SelfMembershipDTO

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["snapshot", "selfMembership"])
        snapshot = try container.decode(WorkspaceSnapshotDTO.self, forKey: .init("snapshot"))
        selfMembership = try container.decode(SelfMembershipDTO.self, forKey: .init("selfMembership"))
    }
}

private struct SharingUploadStartDTO: Decodable {
    let workspaceId: String
    let uploadId: String
    let expiresAt: Int64

    var response: SharingUploadStartResponse {
        get throws {
            guard let workspaceID = UUID(uuidString: workspaceId),
                  workspaceID.uuidString.lowercased() == workspaceId,
                  let uploadID = UUID(uuidString: uploadId),
                  uploadID.uuidString.lowercased() == uploadId,
                  expiresAt > 0 else { throw SharingAPIError.invalidResponse }
            return SharingUploadStartResponse(workspaceID: workspaceID, uploadID: uploadID, expiresAt: expiresAt)
        }
    }

    enum CodingKeys: String, CodingKey { case workspaceId, uploadId, expiresAt }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["workspaceId", "uploadId", "expiresAt"])
        workspaceId = try container.decode(String.self, forKey: .init("workspaceId"))
        uploadId = try container.decode(String.self, forKey: .init("uploadId"))
        expiresAt = try container.decode(Int64.self, forKey: .init("expiresAt"))
    }
}

private struct UploadProgressDTO: Decodable {
    let accepted: Bool

    func validate() throws {
        guard accepted else { throw SharingAPIError.invalidResponse }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["accepted"])
        accepted = try container.decode(Bool.self, forKey: .init("accepted"))
    }
}

private struct WorkspaceSnapshotDTO: Decodable {
    let input: SharingSnapshotInput

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["workspaceId", "workspaceRevision", "members", "categories", "subscriptions"])
        let members = try container.decode([SharingMemberDTO].self, forKey: .init("members"))
        let categories = try container.decode([SharingCategoryDTO].self, forKey: .init("categories"))
        let subscriptions = try container.decode([SharingSubscriptionDTO].self, forKey: .init("subscriptions"))
        input = SharingSnapshotInput(
            workspaceID: try container.decode(String.self, forKey: .init("workspaceId")),
            workspaceRevision: try container.decode(Int64.self, forKey: .init("workspaceRevision")),
            members: members.map(\.input),
            categories: categories.map(\.input),
            subscriptions: subscriptions.map(\.input)
        )
    }
}

private struct SharingMemberDTO: Decodable {
    let input: SharingMemberInput

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["membershipId", "role", "label"])
        input = SharingMemberInput(
            membershipID: try container.decode(String.self, forKey: .init("membershipId")),
            role: try container.decode(String.self, forKey: .init("role")),
            label: try container.decode(String.self, forKey: .init("label"))
        )
    }
}

private struct SelfMembershipDTO: Decodable {
    let input: SharingSelfMembershipInput

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["membershipId", "role"])
        input = SharingSelfMembershipInput(
            membershipID: try container.decode(String.self, forKey: .init("membershipId")),
            role: try container.decode(String.self, forKey: .init("role"))
        )
    }
}

private struct InvitationPreviewDTO: Decodable {
    let preview: InvitationPreview

    enum CodingKeys: String, CodingKey { case label, expiresAt, canAccept }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["label", "expiresAt", "canAccept"])
        preview = try InvitationPreview(
            label: container.decode(String.self, forKey: .init("label")),
            expiresAt: container.decode(Int64.self, forKey: .init("expiresAt")),
            canAccept: container.decode(Bool.self, forKey: .init("canAccept"))
        )
    }
}

private struct InvitationCreatedDTO: Decodable {
    let url: URL
    let expiresAt: Int64

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["inviteUrl", "expiresAt"])
        let value = try container.decode(String.self, forKey: .init("inviteUrl"))
        guard let url = URL(string: value) else { throw SharingAPIError.invalidResponse }
        self.url = url
        expiresAt = try container.decode(Int64.self, forKey: .init("expiresAt"))
    }
}

private struct SharingCategoryDTO: Decodable {
    let input: SharingCategoryInput

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["id", "name", "color", "revision", "createdAt", "updatedAt"])
        input = SharingCategoryInput(
            id: try container.decode(String.self, forKey: .init("id")),
            name: try container.decode(String.self, forKey: .init("name")),
            color: try container.decode(String.self, forKey: .init("color")),
            revision: try container.decode(Int64.self, forKey: .init("revision")),
            createdAt: try container.decode(Int64.self, forKey: .init("createdAt")),
            updatedAt: try container.decode(Int64.self, forKey: .init("updatedAt"))
        )
    }
}

private struct SharingSubscriptionDTO: Decodable {
    let input: SharingSubscriptionInput

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["id", "serviceName", "billingCycle", "amount", "currency", "categoryId", "status", "revision", "createdAt", "updatedAt"])
        guard container.contains(.init("categoryId")) else { throw SharingAPIError.invalidResponse }
        input = SharingSubscriptionInput(
            id: try container.decode(String.self, forKey: .init("id")),
            serviceName: try container.decode(String.self, forKey: .init("serviceName")),
            billingCycle: try container.decode(String.self, forKey: .init("billingCycle")),
            amount: try container.decode(Int64.self, forKey: .init("amount")),
            currency: try container.decode(String.self, forKey: .init("currency")),
            categoryID: try container.decodeIfPresent(String.self, forKey: .init("categoryId")),
            status: try container.decode(String.self, forKey: .init("status")),
            revision: try container.decode(Int64.self, forKey: .init("revision")),
            createdAt: try container.decode(Int64.self, forKey: .init("createdAt")),
            updatedAt: try container.decode(Int64.self, forKey: .init("updatedAt"))
        )
    }
}

private struct SharingCodingKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int?

    init(_ value: String) { stringValue = value; intValue = nil }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { return nil }
}

private extension KeyedDecodingContainer where Key == SharingCodingKey {
    func requireKeys(_ expected: Set<String>) throws {
        guard Set(allKeys.map(\.stringValue)) == expected else { throw SharingAPIError.invalidResponse }
    }
}
