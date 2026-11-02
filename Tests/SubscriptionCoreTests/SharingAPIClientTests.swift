import Foundation
import XCTest
@testable import SubscriptionCore

final class SharingAPIClientTests: XCTestCase {
    func testUnauthorizedRequestRefreshesTokenAndRetriesOnlyOnce() async throws {
        let (client, recorder) = try makeClient(response: "{}", status: 401)

        do {
            _ = try await client.fetchWorkspace(workspaceHint: nil)
            XCTFail("Expected unauthorized response")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .unauthorized)
        }

        XCTAssertEqual(recorder.requestCount, 2)
    }

    func testInviteLinkRequiresExactHTTPSHostPathAndTokenShape() throws {
        let token = String(repeating: "A", count: 43)
        let link = try InvitationLink(url: URL(string: "https://ssm-stg.wackwack.net/invite/\(token)")!, expectedHost: "ssm-stg.wackwack.net")
        XCTAssertEqual(link.token, token)
        XCTAssertThrowsError(try InvitationLink(url: URL(string: "http://ssm-stg.wackwack.net/invite/\(token)")!, expectedHost: "ssm-stg.wackwack.net"))
        XCTAssertThrowsError(try InvitationLink(url: URL(string: "https://ssm.wackwack.net/invite/\(token)")!, expectedHost: "ssm-stg.wackwack.net"))
        XCTAssertThrowsError(try InvitationLink(url: URL(string: "https://ssm-stg.wackwack.net/invite/\(token)?x=1")!, expectedHost: "ssm-stg.wackwack.net"))
        XCTAssertThrowsError(try InvitationLink(token: String(repeating: "A", count: 42)))
    }

    func testFetchWorkspaceAuthenticatesAndValidatesFullEnvelope() async throws {
        let (client, recorder) = try makeClient(response: validEnvelope())
        let hint = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!

        let snapshot = try await client.fetchWorkspace(workspaceHint: hint)

        XCTAssertEqual(snapshot.lifecycleState, .sharedOwner)
        XCTAssertEqual(snapshot.workspaceRevision, 3)
        XCTAssertEqual(recorder.request?.url?.absoluteString, "https://api.example.com/v1/sharing/workspace")
        XCTAssertEqual(recorder.request?.httpMethod, "GET")
        XCTAssertNil(recorder.request?.httpBody)
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "Authorization"), "Bearer a.b.c")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Workspace-Id"), hint.uuidString.lowercased())
    }

    func testRejectsInvalidStandardColorInWholeWorkspaceResponse() async throws {
        let invalidColor = validEnvelope().replacingOccurrences(of: "#42A5F5", with: "#123456")
        let (client, _) = try makeClient(response: invalidColor)

        do {
            _ = try await client.fetchWorkspace()
            XCTFail("Expected unsupported category color to fail")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .invalidResponse)
        }
    }

    func testMapsNotFoundAndExplicitRevocationSeparately() async throws {
        let cases: [(Int, String, SharingAPIError)] = [
            (404, #"{"error":{"code":"NOT_FOUND","message":"hidden","requestId":"x"}}"#, .notFound),
            (410, #"{"error":{"code":"SHARING_REVOKED","message":"hidden","requestId":"x"}}"#, .sharingRevoked)
        ]
        for (status, body, expected) in cases {
            let (client, _) = try makeClient(response: body, status: status)
            do {
                _ = try await client.fetchWorkspace()
                XCTFail("Expected (expected) to be thrown")
            } catch {
                XCTAssertEqual(error as? SharingAPIError, expected)
            }
        }
    }

    func testInvitationPreviewAndAcceptUseExpectedVerbAndStableMutationID() async throws {
        let token = String(repeating: "T", count: 43)
        let (previewClient, previewRecorder) = try makeClient(response: #"{"label":"家族","expiresAt":1786838400000,"canAccept":true}"#)
        let preview = try await previewClient.previewInvitation(token: token)
        XCTAssertEqual(preview.label, "家族")
        XCTAssertTrue(preview.canAccept)
        XCTAssertEqual(previewRecorder.request?.httpMethod, "GET")
        XCTAssertTrue(previewRecorder.request?.url?.absoluteString.hasSuffix("/v1/sharing/invitations/\(token)") == true)

        let (acceptClient, acceptRecorder) = try makeClient(response: validEnvelope())
        let mutationID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        _ = try await acceptClient.acceptInvitation(token: token, mutationID: mutationID)
        XCTAssertEqual(acceptRecorder.request?.httpMethod, "POST")
        XCTAssertNil(acceptRecorder.request?.httpBody)
        XCTAssertEqual(acceptRecorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
    }

    func testCreateInvitationValidatesLabelAndInviteURLAndDoesNotReuseMutationID() async throws {
        let token = String(repeating: "T", count: 43)
        let response = #"{"inviteUrl":"https://api.example.com/invite/\#(token)","expiresAt":1786838400000}"#
        let (client, recorder) = try makeClient(response: response, status: 201)

        let invitation = try await client.createInvitation(label: "家族", workspaceID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!)

        XCTAssertEqual(invitation.url.absoluteString, "https://api.example.com/invite/\(token)")
        XCTAssertEqual(invitation.expiresAt, 1_786_838_400_000)
        XCTAssertEqual(recorder.request?.httpMethod, "POST")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/invitations")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Workspace-Id"), "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        let body = try XCTUnwrap(recorder.body)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String], ["label": "家族"])
        XCTAssertNil(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"))

        let (invalidURLClient, _) = try makeClient(
            response: #"{"inviteUrl":"https://attacker.example/invite/\#(token)","expiresAt":1786838400000}"#,
            status: 201
        )
        do {
            _ = try await invalidURLClient.createInvitation(label: "家族", workspaceID: UUID())
            XCTFail("Expected a response from a different host to fail")
        } catch {
            XCTAssertEqual(error as? SharingAPIError, .invalidResponse)
        }
    }

    func testSharedCategoryMutationUsesExpectedRevisionAndStandardColor() async throws {
        let (client, createRecorder) = try makeClient(response: #"{"itemRevision":1,"workspaceRevision":4}"#, status: 201)
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let categoryID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let category = try SubscriptionCore.Category(id: categoryID, name: "動画", color: "#42A5F5")

        let created = try await client.createSharedCategory(category, workspaceID: workspaceID, mutationID: mutationID)
        XCTAssertEqual(created.itemRevision, 1)
        XCTAssertEqual(createRecorder.request?.httpMethod, "POST")
        XCTAssertEqual(createRecorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(createRecorder.body)) as? [String: String], ["id": categoryID.uuidString.lowercased(), "name": "動画", "color": "#42A5F5"])

        let (updateClient, updateRecorder) = try makeClient(response: #"{"itemRevision":2,"workspaceRevision":5}"#)
        let updated = try await updateClient.updateSharedCategory(category, expectedRevision: 1, workspaceID: workspaceID, mutationID: mutationID)
        XCTAssertEqual(updated.itemRevision, 2)
        XCTAssertEqual(updateRecorder.request?.httpMethod, "PATCH")
        XCTAssertTrue(updateRecorder.request?.url?.path.hasSuffix("/categories/\(categoryID.uuidString.lowercased())") == true)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(updateRecorder.body)) as? [String: Any])
        XCTAssertEqual(body["expectedRevision"] as? Int, 1)
        XCTAssertEqual(body["color"] as? String, "#42A5F5")
    }

    func testRecoverableMutationReplaysStoredBodyAndIdentityExactly() async throws {
        let body = Data(##"{"expectedRevision":7,"name":"動画","color":"#42A5F5"}"##.utf8)
        let (client, recorder) = try makeClient(response: #"{"itemRevision":8,"workspaceRevision":12}"#)
        let recovery = SharingMutationRecovery(
            operationType: "CATEGORY_UPDATE",
            workspaceID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            targetID: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            mutationID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            expectedRevision: 7,
            requestBody: body
        )

        try await client.performSharedMutation(recovery)

        XCTAssertEqual(recorder.request?.httpMethod, "PATCH")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), recovery.mutationID.uuidString.lowercased())
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Workspace-Id"), recovery.workspaceID.uuidString.lowercased())
        XCTAssertTrue(recorder.request?.url?.path.hasSuffix("/categories/\(recovery.targetID.uuidString.lowercased())") == true)
        XCTAssertEqual(recorder.body, body)
    }

    func testCreateCommandsSendRequiredIDThroughRecoveryPath() async throws {
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let category = try SubscriptionCore.Category(
            id: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!, name: "動画", color: "#42A5F5"
        )
        let subscription = Subscription(
            id: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!, name: "動画プラン", cycle: .monthly,
            amount: try SubscriptionAmount(minorUnits: 1_299, currency: .usd), categoryID: category.id, status: .active
        )
        for (command, path) in [
            (try SharingMutationCommand.createCategory(category), "/v1/sharing/categories"),
            (try SharingMutationCommand.createSubscription(subscription), "/v1/sharing/subscriptions")
        ] {
            let (client, recorder) = try makeClient(response: #"{"itemRevision":1,"workspaceRevision":2}"#, status: 201)
            let recovery = SharingMutationRecovery(
                operationType: command.operationType, workspaceID: workspaceID, targetID: command.targetID,
                mutationID: UUID(), expectedRevision: nil, requestBody: command.requestBody
            )

            try await client.performSharedMutation(recovery)

            XCTAssertEqual(recorder.request?.httpMethod, "POST")
            XCTAssertEqual(recorder.request?.url?.path, path)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(recorder.body)) as? [String: Any])
            XCTAssertEqual(body["id"] as? String, command.targetID.uuidString.lowercased())
        }
    }

    func testMemberLabelUpdateAndLeaveValidateResponsesAndWorkspaceHint() async throws {
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let memberID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let (client, updateRecorder) = try makeClient(response: #"{"workspaceRevision":5}"#)

        let revision = try await client.updateMemberLabel(membershipID: memberID, label: "家族", workspaceID: workspaceID, mutationID: mutationID)

        XCTAssertEqual(revision, 5)
        XCTAssertEqual(updateRecorder.request?.httpMethod, "PATCH")
        XCTAssertEqual(updateRecorder.request?.url?.path, "/v1/sharing/members/\(memberID.uuidString.lowercased())")
        XCTAssertEqual(updateRecorder.request?.value(forHTTPHeaderField: "X-Workspace-Id"), workspaceID.uuidString.lowercased())
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(updateRecorder.body)) as? [String: String], ["label": "家族"])

        let (leaveClient, leaveRecorder) = try makeClient(response: #"{"left":true}"#)
        try await leaveClient.leaveWorkspace(workspaceID: workspaceID, mutationID: mutationID)
        XCTAssertEqual(leaveRecorder.request?.httpMethod, "POST")
        XCTAssertEqual(leaveRecorder.request?.url?.path, "/v1/sharing/leave")
        XCTAssertNil(leaveRecorder.body)
    }

    func testDeleteWorkspaceUsesServerExpectedWorkspaceRevisionField() async throws {
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let (client, recorder) = try makeClient(response: #"{"deleted":true}"#)

        try await client.deleteWorkspace(expectedRevision: 7, workspaceID: workspaceID, mutationID: mutationID)

        XCTAssertEqual(recorder.request?.httpMethod, "DELETE")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/workspace")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Workspace-Id"), workspaceID.uuidString.lowercased())
        let body = try XCTUnwrap(recorder.body)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: body) as? [String: Int],
            ["expectedWorkspaceRevision": 7]
        )
    }

    func testRecoveredMemberDeletionHasNoBodyButReusesMutationID() async throws {
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let targetID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let (client, recorder) = try makeClient(response: #"{"workspaceRevision":9}"#)
        let recovery = SharingMutationRecovery(
            operationType: "MEMBER_DELETE", workspaceID: workspaceID, targetID: targetID,
            mutationID: mutationID, expectedRevision: nil, requestBody: nil
        )

        try await client.performSharedMutation(recovery)

        XCTAssertEqual(recorder.request?.httpMethod, "DELETE")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/members/\(targetID.uuidString.lowercased())")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
        XCTAssertNil(recorder.body)
    }

    func testStartUploadSendsCountsChecksumAndParsesProvisioningResponse() async throws {
        let response = #"{"workspaceId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","uploadId":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","expiresAt":1786838400000}"#
        let (client, recorder) = try makeClient(response: response, status: 201)
        let plan = try SharingUploadPlan(categories: [], subscriptions: [])
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!

        let started = try await client.startWorkspaceUpload(plan: plan, mutationID: mutationID)

        XCTAssertEqual(started.workspaceID.uuidString.lowercased(), "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        XCTAssertEqual(started.uploadID.uuidString.lowercased(), "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
        XCTAssertEqual(recorder.request?.httpMethod, "POST")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/workspaces")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
        let body = try XCTUnwrap(recorder.body)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["categoryCount"] as? Int, 0)
        XCTAssertEqual(object["subscriptionCount"] as? Int, 0)
        XCTAssertEqual(object["checksum"] as? String, plan.checksum)
    }

    func testUploadChunkUsesFixedBodyAndMutationID() async throws {
        let (client, recorder) = try makeClient(response: #"{"accepted":true}"#)
        let chunk = SharingUploadChunk(kind: .category, index: 2, mutationID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!, body: Data(#"{"categories":[]}"#.utf8))
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let uploadID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!

        try await client.upload(chunk, workspaceID: workspaceID, uploadID: uploadID)

        XCTAssertEqual(recorder.request?.httpMethod, "PUT")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/workspaces/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/uploads/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/categories/2")
        XCTAssertEqual(recorder.body, chunk.body)
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), chunk.mutationID.uuidString.lowercased())
    }

    func testActivateUploadUsesStableMutationAndValidatesCompleteResponse() async throws {
        let (client, recorder) = try makeClient(response: validEnvelope(), status: 201)
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let uploadID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let mutationID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!

        let snapshot = try await client.activateWorkspaceUpload(workspaceID: workspaceID, uploadID: uploadID, mutationID: mutationID)

        XCTAssertEqual(snapshot.lifecycleState, .sharedOwner)
        XCTAssertEqual(recorder.request?.httpMethod, "POST")
        XCTAssertEqual(recorder.request?.url?.path, "/v1/sharing/workspaces/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/uploads/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/activate")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "X-Mutation-Id"), mutationID.uuidString.lowercased())
        XCTAssertNil(recorder.body)
    }

    private func validEnvelope() -> String {
        ##"{"snapshot":{"workspaceId":"00000000-0000-4000-8000-000000000001","workspaceRevision":3,"members":[{"membershipId":"11111111-1111-4111-8111-111111111111","role":"OWNER","label":"オーナー"}],"categories":[{"id":"22222222-2222-4222-8222-222222222222","name":"動画","color":"#42A5F5","revision":1,"createdAt":10,"updatedAt":20}],"subscriptions":[{"id":"33333333-3333-4333-8333-333333333333","serviceName":"動画サービス","billingCycle":"MONTHLY","amount":1200,"currency":"JPY","categoryId":"22222222-2222-4222-8222-222222222222","status":"ACTIVE","revision":1,"createdAt":10,"updatedAt":20}]},"selfMembership":{"membershipId":"11111111-1111-4111-8111-111111111111","role":"OWNER"}}"##
    }

    private func makeClient(response: String, status: Int = 200) throws -> (SharingAPIClient, SharingAPIRequestRecorder) {
        let recorder = SharingAPIRequestRecorder(data: Data(response.utf8), status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SharingAPIStubURLProtocol.self]
        SharingAPIStubURLProtocol.recorder = recorder
        let session = URLSession(configuration: configuration)
        return (try SharingAPIClient(baseURL: URL(string: "https://api.example.com")!, tokenProvider: SharingAPIStaticToken(), session: session), recorder)
    }
}

private struct SharingAPIStaticToken: IDTokenProvider {
    func validIDToken() async throws -> String { "a.b.c" }
}

private final class SharingAPIRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequest: URLRequest?
    private var storedBody: Data?
    let data: Data
    let status: Int
    private var storedRequestCount = 0

    init(data: Data, status: Int) {
        self.data = data
        self.status = status
    }

    var request: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return storedRequest
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedRequestCount
    }

    var body: Data? {
        lock.lock()
        defer { lock.unlock() }
        return storedBody
    }

    func record(_ request: URLRequest) {
        lock.lock()
        storedRequest = request
        storedRequestCount += 1
        if let body = request.httpBody {
            storedBody = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            storedBody = data
        }
        lock.unlock()
    }
}

private final class SharingAPIStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var recorder: SharingAPIRequestRecorder?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let recorder = Self.recorder, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: recorder.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json; charset=utf-8"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        recorder.record(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: recorder.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
