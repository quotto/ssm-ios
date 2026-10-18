import Foundation
import XCTest
@testable import SubscriptionCore

final class SharingAPIClientTests: XCTestCase {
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
    let data: Data
    let status: Int

    init(data: Data, status: Int) {
        self.data = data
        self.status = status
    }

    var request: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return storedRequest
    }

    func record(_ request: URLRequest) {
        lock.lock()
        storedRequest = request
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
