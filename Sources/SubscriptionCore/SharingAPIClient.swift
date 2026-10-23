import Foundation

public struct SharingUploadStartResponse: Equatable, Sendable {
    public let workspaceID: UUID
    public let uploadID: UUID
    public let expiresAt: Int64
}

public struct SharingItemMutationResult: Equatable, Sendable {
    public let itemRevision: Int64
    public let workspaceRevision: Int64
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

public protocol SharingDataMutationAPI: Sendable {
    func createSharedCategory(_ category: Category, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult
    func updateSharedCategory(_ category: Category, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult
    func deleteSharedCategory(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int
    func createSharedSubscription(_ subscription: Subscription, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult
    func updateSharedSubscription(_ subscription: Subscription, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult
    func deleteSharedSubscription(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int64
    func performSharedMutation(_ recovery: SharingMutationRecovery) async throws
    func updateMemberLabel(membershipID: UUID, label: String, workspaceID: UUID, mutationID: UUID) async throws -> Int64
    func removeMember(membershipID: UUID, workspaceID: UUID, mutationID: UUID) async throws -> Int64
    func leaveWorkspace(workspaceID: UUID, mutationID: UUID) async throws
    func deleteWorkspace(expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws
}

public final class SharingAPIClient: SharingUploadAPI, SharingJoinAPI, SharingInvitationAPI, SharingDataMutationAPI, @unchecked Sendable {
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

    public func createSharedCategory(_ category: Category, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult {
        let body = try JSONSerialization.data(withJSONObject: [
            "id": category.id.uuidString.lowercased(), "name": category.name, "color": category.color
        ], options: [.sortedKeys])
        let data = try await sendRequest(path: "/v1/sharing/categories", method: "POST", body: body, mutationID: mutationID, workspaceHint: workspaceID, expectedStatusCodes: [201])
        return try Self.decodeItemMutation(data)
    }

    public func updateSharedCategory(_ category: Category, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult {
        let body = try JSONSerialization.data(withJSONObject: [
            "expectedRevision": expectedRevision, "name": category.name, "color": category.color
        ], options: [.sortedKeys])
        let data = try await sendRequest(path: "/v1/sharing/categories/\(category.id.uuidString.lowercased())", method: "PATCH", body: body, mutationID: mutationID, workspaceHint: workspaceID)
        return try Self.decodeItemMutation(data)
    }

    public func deleteSharedCategory(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int {
        let data = try await sendRequest(
            path: "/v1/sharing/categories/\(id.uuidString.lowercased())", method: "DELETE",
            body: try Self.expectedRevisionBody(expectedRevision), mutationID: mutationID, workspaceHint: workspaceID
        )
        do {
            let dto = try JSONDecoder().decode(DeleteCategoryResponseDTO.self, from: data)
            return dto.uncategorizedSubscriptionCount
        } catch { throw SharingAPIError.invalidResponse }
    }

    public func createSharedSubscription(_ subscription: Subscription, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult {
        let body = try Self.subscriptionBody(subscription)
        let data = try await sendRequest(path: "/v1/sharing/subscriptions", method: "POST", body: body, mutationID: mutationID, workspaceHint: workspaceID, expectedStatusCodes: [201])
        return try Self.decodeItemMutation(data)
    }

    public func updateSharedSubscription(_ subscription: Subscription, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> SharingItemMutationResult {
        var object = try JSONSerialization.jsonObject(with: Self.subscriptionBody(subscription)) as! [String: Any]
        object.removeValue(forKey: "id")
        object["expectedRevision"] = expectedRevision
        let data = try await sendRequest(
            path: "/v1/sharing/subscriptions/\(subscription.id.uuidString.lowercased())", method: "PATCH",
            body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), mutationID: mutationID, workspaceHint: workspaceID
        )
        return try Self.decodeItemMutation(data)
    }

    public func deleteSharedSubscription(id: UUID, expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws -> Int64 {
        let data = try await sendRequest(
            path: "/v1/sharing/subscriptions/\(id.uuidString.lowercased())", method: "DELETE",
            body: try Self.expectedRevisionBody(expectedRevision), mutationID: mutationID, workspaceHint: workspaceID
        )
        do { return try JSONDecoder().decode(WorkspaceMutationResponseDTO.self, from: data).workspaceRevision }
        catch { throw SharingAPIError.invalidResponse }
    }

    public func performSharedMutation(_ recovery: SharingMutationRecovery) async throws {
        let path: String
        let method: String
        let successStatus: Set<Int>
        let responseKind: String
        switch recovery.operationType {
        case "CATEGORY_CREATE":
            path = "/v1/sharing/categories"; method = "POST"; successStatus = [201]; responseKind = "item"
        case "CATEGORY_UPDATE":
            path = "/v1/sharing/categories/\(recovery.targetID.uuidString.lowercased())"; method = "PATCH"; successStatus = [200]; responseKind = "item"
        case "CATEGORY_DELETE":
            path = "/v1/sharing/categories/\(recovery.targetID.uuidString.lowercased())"; method = "DELETE"; successStatus = [200]; responseKind = "categoryDelete"
        case "SUBSCRIPTION_CREATE":
            path = "/v1/sharing/subscriptions"; method = "POST"; successStatus = [201]; responseKind = "item"
        case "SUBSCRIPTION_UPDATE":
            path = "/v1/sharing/subscriptions/\(recovery.targetID.uuidString.lowercased())"; method = "PATCH"; successStatus = [200]; responseKind = "item"
        case "SUBSCRIPTION_DELETE":
            path = "/v1/sharing/subscriptions/\(recovery.targetID.uuidString.lowercased())"; method = "DELETE"; successStatus = [200]; responseKind = "workspace"
        case "MEMBER_UPDATE":
            path = "/v1/sharing/members/\(recovery.targetID.uuidString.lowercased())"; method = "PATCH"; successStatus = [200]; responseKind = "workspace"
        case "MEMBER_DELETE":
            path = "/v1/sharing/members/\(recovery.targetID.uuidString.lowercased())"; method = "DELETE"; successStatus = [200]; responseKind = "workspace"
        default:
            throw SharingAPIError.invalidResponse
        }
        let body = recovery.operationType == "MEMBER_DELETE" ? nil : recovery.requestBody
        let data = try await sendRequest(path: path, method: method, body: body, mutationID: recovery.mutationID, workspaceHint: recovery.workspaceID, expectedStatusCodes: successStatus)
        do {
            switch responseKind {
            case "item": _ = try Self.decodeItemMutation(data)
            case "categoryDelete": _ = try JSONDecoder().decode(DeleteCategoryResponseDTO.self, from: data)
            case "workspace": _ = try JSONDecoder().decode(WorkspaceMutationResponseDTO.self, from: data)
            default: throw SharingAPIError.invalidResponse
            }
        } catch { throw SharingAPIError.invalidResponse }
    }

    public func updateMemberLabel(membershipID: UUID, label: String, workspaceID: UUID, mutationID: UUID) async throws -> Int64 {
        try Self.validateMemberLabel(label)
        let body = try JSONSerialization.data(withJSONObject: ["label": label], options: [.sortedKeys])
        let data = try await sendRequest(
            path: "/v1/sharing/members/\(membershipID.uuidString.lowercased())", method: "PATCH", body: body,
            mutationID: mutationID, workspaceHint: workspaceID
        )
        do { return try JSONDecoder().decode(WorkspaceMutationResponseDTO.self, from: data).workspaceRevision }
        catch { throw SharingAPIError.invalidResponse }
    }

    public func removeMember(membershipID: UUID, workspaceID: UUID, mutationID: UUID) async throws -> Int64 {
        let data = try await sendRequest(
            path: "/v1/sharing/members/\(membershipID.uuidString.lowercased())", method: "DELETE",
            mutationID: mutationID, workspaceHint: workspaceID
        )
        do { return try JSONDecoder().decode(WorkspaceMutationResponseDTO.self, from: data).workspaceRevision }
        catch { throw SharingAPIError.invalidResponse }
    }

    public func leaveWorkspace(workspaceID: UUID, mutationID: UUID) async throws {
        let data = try await sendRequest(path: "/v1/sharing/leave", method: "POST", mutationID: mutationID, workspaceHint: workspaceID)
        do { try JSONDecoder().decode(LeaveWorkspaceResponseDTO.self, from: data).validate() }
        catch { throw SharingAPIError.invalidResponse }
    }

    public func deleteWorkspace(expectedRevision: Int64, workspaceID: UUID, mutationID: UUID) async throws {
        let data = try await sendRequest(
            path: "/v1/sharing/workspace", method: "DELETE", body: try Self.expectedWorkspaceRevisionBody(expectedRevision),
            mutationID: mutationID, workspaceHint: workspaceID
        )
        do { try JSONDecoder().decode(DeleteWorkspaceResponseDTO.self, from: data).validate() }
        catch { throw SharingAPIError.invalidResponse }
    }

    private static func validateMemberLabel(_ label: String) throws {
        let scalars = Array(label.unicodeScalars)
        guard (1...30).contains(scalars.count),
              !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let first = scalars.first, !CharacterSet.whitespacesAndNewlines.contains(first),
              let last = scalars.last, !CharacterSet.whitespacesAndNewlines.contains(last) else {
            throw SharingAPIError.invalidResponse
        }
    }

    private static func subscriptionBody(_ subscription: Subscription) throws -> Data {
        var object: [String: Any] = [
            "id": subscription.id.uuidString.lowercased(), "serviceName": subscription.name,
            "billingCycle": subscription.cycle.rawValue, "amount": subscription.amount.minorUnits,
            "currency": subscription.amount.currency.rawValue, "status": subscription.status.rawValue
        ]
        object["categoryId"] = subscription.categoryID?.uuidString.lowercased() ?? NSNull()
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func expectedRevisionBody(_ revision: Int64) throws -> Data {
        guard (1...9_007_199_254_740_991).contains(revision) else { throw SharingAPIError.invalidResponse }
        return try JSONSerialization.data(withJSONObject: ["expectedRevision": revision], options: [.sortedKeys])
    }

    private static func expectedWorkspaceRevisionBody(_ revision: Int64) throws -> Data {
        guard (1...9_007_199_254_740_991).contains(revision) else { throw SharingAPIError.invalidResponse }
        return try JSONSerialization.data(withJSONObject: ["expectedWorkspaceRevision": revision], options: [.sortedKeys])
    }

    private static func decodeItemMutation(_ data: Data) throws -> SharingItemMutationResult {
        do { return try JSONDecoder().decode(ItemMutationResponseDTO.self, from: data).result }
        catch { throw SharingAPIError.invalidResponse }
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

        var data: Data
        var response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw SharingAPIError.transportFailure }
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let refreshedToken: String
            do { refreshedToken = try await tokenProvider.refreshedIDToken() }
            catch { throw SharingAPIError.missingIDToken }
            guard refreshedToken.utf8.count <= 8_000,
                  refreshedToken.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
                throw SharingAPIError.missingIDToken
            }
            request.setValue("Bearer \(refreshedToken)", forHTTPHeaderField: "Authorization")
            do { (data, response) = try await session.data(for: request) }
            catch { throw SharingAPIError.transportFailure }
        }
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

private struct ItemMutationResponseDTO: Decodable {
    let result: SharingItemMutationResult

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["itemRevision", "workspaceRevision"])
        let itemRevision = try container.decode(Int64.self, forKey: .init("itemRevision"))
        let workspaceRevision = try container.decode(Int64.self, forKey: .init("workspaceRevision"))
        guard (1...9_007_199_254_740_991).contains(itemRevision), (1...9_007_199_254_740_991).contains(workspaceRevision) else {
            throw SharingAPIError.invalidResponse
        }
        result = SharingItemMutationResult(itemRevision: itemRevision, workspaceRevision: workspaceRevision)
    }
}

private struct WorkspaceMutationResponseDTO: Decodable {
    let workspaceRevision: Int64

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["workspaceRevision"])
        workspaceRevision = try container.decode(Int64.self, forKey: .init("workspaceRevision"))
        guard (1...9_007_199_254_740_991).contains(workspaceRevision) else { throw SharingAPIError.invalidResponse }
    }
}

private struct DeleteCategoryResponseDTO: Decodable {
    let uncategorizedSubscriptionCount: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["workspaceRevision", "uncategorizedSubscriptionCount"])
        let revision = try container.decode(Int64.self, forKey: .init("workspaceRevision"))
        uncategorizedSubscriptionCount = try container.decode(Int.self, forKey: .init("uncategorizedSubscriptionCount"))
        guard (1...9_007_199_254_740_991).contains(revision), (0...1_000).contains(uncategorizedSubscriptionCount) else {
            throw SharingAPIError.invalidResponse
        }
    }
}

private struct LeaveWorkspaceResponseDTO: Decodable {
    let left: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["left"])
        left = try container.decode(Bool.self, forKey: .init("left"))
    }

    func validate() throws {
        guard left else { throw SharingAPIError.invalidResponse }
    }
}

private struct DeleteWorkspaceResponseDTO: Decodable {
    let deleted: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SharingCodingKey.self)
        try container.requireKeys(["deleted"])
        deleted = try container.decode(Bool.self, forKey: .init("deleted"))
    }

    func validate() throws {
        guard deleted else { throw SharingAPIError.invalidResponse }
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
