import Foundation
import XCTest
@testable import SubscriptionCore

final class PresetAPIClientTests: XCTestCase {
    func testFetchVersionSendsAuthenticatedGETWithoutBody() async throws {
        let (client, recorder) = try makeClient(response: #"{"version":1786838400000}"#)

        let version = try await client.fetchVersion()

        XCTAssertEqual(version, 1_786_838_400_000)
        XCTAssertEqual(recorder.request?.url?.absoluteString, "https://api.example.com/v1/preset-version")
        XCTAssertEqual(recorder.request?.httpMethod, "GET")
        XCTAssertNil(recorder.request?.httpBody)
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "Authorization"), "Bearer a.b.c")
        XCTAssertEqual(recorder.request?.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testFetchPresetsValidatesAndConvertsCurrencyPricesToMinorUnits() async throws {
        let body = #"{"version":42,"presets":[{"serviceId":"example-video","serviceName":"Example Video","planId":"standard","planName":"スタンダード","category":"動画配信","monthlyPrice":12.3,"annualPrice":null,"currency":"USD"}]}"#
        let (client, _) = try makeClient(response: body)

        let snapshot = try await client.fetchPresets()

        XCTAssertEqual(snapshot.version, 42)
        XCTAssertEqual(snapshot.presets.count, 1)
        XCTAssertEqual(snapshot.presets[0].monthlyPrice?.minorUnits, 1_230)
        XCTAssertEqual(snapshot.presets[0].annualPrice, nil)
    }

    func testRejectsUnknownFields() async throws {
        let unknown = #"{"version":42,"presets":[],"extra":true}"#
        let (client, _) = try makeClient(response: unknown)
        do {
            _ = try await client.fetchPresets()
            XCTFail("Expected malformed response to fail")
        } catch {
            XCTAssertEqual(error as? PresetAPIError, .invalidResponse)
        }
    }

    func testRejectsPresetsNotInStrictIdentifierOrder() async throws {
        let body = #"{"version":42,"presets":[{"serviceId":"zeta","serviceName":"Zeta","planId":"basic","planName":"Basic","category":"その他","monthlyPrice":100,"annualPrice":null,"currency":"JPY"},{"serviceId":"alpha","serviceName":"Alpha","planId":"basic","planName":"Basic","category":"その他","monthlyPrice":100,"annualPrice":null,"currency":"JPY"}]}"#
        let (client, _) = try makeClient(response: body)
        do {
            _ = try await client.fetchPresets()
            XCTFail("Expected unsorted data to fail")
        } catch {
            XCTAssertEqual(error as? PresetAPIError, .invalidResponse)
        }
    }

    func testPresetSelectionRequiresCycleOnlyWhenBothPricesExistAndTruncatesName() throws {
        let both = try Preset(
            serviceID: "service", serviceName: String(repeating: "あ", count: 99), planID: "plan",
            planName: "プラン", category: "動画配信",
            monthlyPrice: try SubscriptionAmount(minorUnits: 1_200, currency: .jpy),
            annualPrice: try SubscriptionAmount(minorUnits: 12_000, currency: .jpy), currency: .jpy
        )
        XCTAssertThrowsError(try both.selection())
        let selection = try both.selection(for: .annual)
        XCTAssertEqual(selection.name.unicodeScalars.count, 100)
        XCTAssertEqual(selection.cycle, .annual)
        XCTAssertEqual(selection.amount.minorUnits, 12_000)

        let monthlyOnly = try Preset(
            serviceID: "service", serviceName: "サービス", planID: "monthly", planName: "",
            category: "動画配信", monthlyPrice: try SubscriptionAmount(minorUnits: 100, currency: .jpy),
            annualPrice: nil, currency: .jpy
        )
        XCTAssertEqual(try monthlyOnly.selection().cycle, .monthly)
        XCTAssertThrowsError(try monthlyOnly.selection(for: .annual))
    }

    func testMapsUnauthorizedAndServiceUnavailable() async throws {
        for (status, expected) in [(401, PresetAPIError.unauthorized), (503, PresetAPIError.serviceUnavailable)] {
            let (client, recorder) = try makeClient(response: "{}", status: status)
            do {
                _ = try await client.fetchVersion()
                XCTFail("Expected HTTP \(status) to fail")
            } catch {
                XCTAssertEqual(error as? PresetAPIError, expected)
            }
            XCTAssertEqual(recorder.requestCount, status == 401 ? 2 : 1)
        }
    }

    func testRejectsInsecureOrNonOriginBaseURL() throws {
        XCTAssertThrowsError(try PresetAPIClient(baseURL: URL(string: "http://api.example.com")!, tokenProvider: StaticTokenProvider())) { error in
            XCTAssertEqual(error as? PresetAPIError, .invalidBaseURL)
        }
        XCTAssertThrowsError(try PresetAPIClient(baseURL: URL(string: "https://api.example.com/v1")!, tokenProvider: StaticTokenProvider())) { error in
            XCTAssertEqual(error as? PresetAPIError, .invalidBaseURL)
        }
    }

    private func makeClient(response: String, status: Int = 200) throws -> (PresetAPIClient, RequestRecorder) {
        let recorder = RequestRecorder(data: Data(response.utf8), status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.recorder = recorder
        let session = URLSession(configuration: configuration)
        return (try PresetAPIClient(baseURL: URL(string: "https://api.example.com")!, tokenProvider: StaticTokenProvider(), session: session), recorder)
    }
}

private struct StaticTokenProvider: IDTokenProvider {
    func validIDToken() async throws -> String { "a.b.c" }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequest: URLRequest?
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

    func record(_ request: URLRequest) {
        lock.lock()
        storedRequest = request
        storedRequestCount += 1
        lock.unlock()
    }
}

private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var recorder: RequestRecorder?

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
