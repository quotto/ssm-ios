import Foundation

public protocol IDTokenProvider {
    func validIDToken() async throws -> String
    func refreshedIDToken() async throws -> String
}

public extension IDTokenProvider {
    func refreshedIDToken() async throws -> String {
        try await validIDToken()
    }
}

public protocol PresetAPI {
    func fetchVersion() async throws -> Int64
    func fetchPresets() async throws -> PresetSnapshot
}

public enum PresetAPIError: Error, Equatable, LocalizedError {
    case invalidBaseURL
    case missingIDToken
    case unauthorized
    case serviceUnavailable
    case server(code: String)
    case httpStatus(Int)
    case invalidResponse
    case transportFailure

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL: "API接続先の設定が不正です"
        case .missingIDToken: "認証情報を取得できませんでした"
        case .unauthorized: "認証を確認できませんでした"
        case .serviceUnavailable: "サーバーが一時的に利用できません"
        case .server: "サーバーが要求を処理できませんでした"
        case .httpStatus: "サーバーが予期しない応答を返しました"
        case .invalidResponse: "サーバー応答が仕様に適合しません"
        case .transportFailure: "通信に失敗しました"
        }
    }
}

public final class PresetAPIClient: PresetAPI {
    private let baseURL: URL
    private let tokenProvider: any IDTokenProvider
    private let session: URLSession
    private let decoder: JSONDecoder

    public init(baseURL: URL, tokenProvider: any IDTokenProvider, session: URLSession = .shared) throws {
        guard Self.isSecureOrigin(baseURL) else { throw PresetAPIError.invalidBaseURL }
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.session = session
        decoder = JSONDecoder()
    }

    public func fetchVersion() async throws -> Int64 {
        let data = try await get(path: "/v1/preset-version")
        do {
            let response = try decoder.decode(PresetVersionDTO.self, from: data)
            guard response.version > 0, response.version <= 9_007_199_254_740_991 else {
                throw PresetAPIError.invalidResponse
            }
            return response.version
        } catch let error as PresetAPIError {
            throw error
        } catch {
            throw PresetAPIError.invalidResponse
        }
    }

    public func fetchPresets() async throws -> PresetSnapshot {
        let data = try await get(path: "/v1/presets")
        do {
            let dto = try decoder.decode(PresetSnapshotDTO.self, from: data)
            let presets = try dto.presets.map { try $0.validated() }
            return try PresetSnapshot(version: dto.version, presets: presets)
        } catch let error as PresetAPIError {
            throw error
        } catch {
            throw PresetAPIError.invalidResponse
        }
    }

    private func get(path: String) async throws -> Data {
        let token: String
        do { token = try await tokenProvider.validIDToken() }
        catch { throw PresetAPIError.missingIDToken }
        guard token.utf8.count <= 8_000,
              token.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw PresetAPIError.missingIDToken
        }

        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = "GET"
        request.httpBody = nil
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var responseData: Data
        var response: URLResponse
        do { (responseData, response) = try await session.data(for: request) }
        catch { throw PresetAPIError.transportFailure }

        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let refreshedToken: String
            do { refreshedToken = try await tokenProvider.refreshedIDToken() }
            catch { throw PresetAPIError.missingIDToken }
            guard Self.isValidIDToken(refreshedToken) else { throw PresetAPIError.missingIDToken }
            request.setValue("Bearer \(refreshedToken)", forHTTPHeaderField: "Authorization")
            do { (responseData, response) = try await session.data(for: request) }
            catch { throw PresetAPIError.transportFailure }
        }

        guard let httpResponse = response as? HTTPURLResponse else { throw PresetAPIError.invalidResponse }
        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 { throw PresetAPIError.unauthorized }
            if httpResponse.statusCode == 503 { throw PresetAPIError.serviceUnavailable }
            if let code = Self.serverErrorCode(from: responseData) { throw PresetAPIError.server(code: code) }
            throw PresetAPIError.httpStatus(httpResponse.statusCode)
        }
        guard let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
              contentType.hasPrefix("application/json") else {
            throw PresetAPIError.invalidResponse
        }
        return responseData
    }

    private static func isValidIDToken(_ token: String) -> Bool {
        token.utf8.count <= 8_000
            && token.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }

    private static func isSecureOrigin(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.port == nil,
              components.path.isEmpty || components.path == "/" else { return false }
        return true
    }

    private static func serverErrorCode(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let code = error["code"] as? String,
              !code.isEmpty else { return nil }
        return code
    }
}

private struct PresetVersionDTO: Decodable {
    let version: Int64

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PresetCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == ["version"] else { throw PresetAPIError.invalidResponse }
        version = try container.decode(Int64.self, forKey: .init("version"))
    }
}

private struct PresetSnapshotDTO: Decodable {
    let version: Int64
    let presets: [PresetDTO]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PresetCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == ["version", "presets"] else { throw PresetAPIError.invalidResponse }
        version = try container.decode(Int64.self, forKey: .init("version"))
        guard version > 0, version <= 9_007_199_254_740_991 else { throw PresetAPIError.invalidResponse }
        presets = try container.decode([PresetDTO].self, forKey: .init("presets"))
    }
}

private struct PresetDTO: Decodable {
    let serviceID: String
    let serviceName: String
    let planID: String
    let planName: String
    let category: String
    let monthlyPrice: Decimal?
    let annualPrice: Decimal?
    let currency: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case serviceID = "serviceId"
        case serviceName
        case planID = "planId"
        case planName
        case category
        case monthlyPrice
        case annualPrice
        case currency
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PresetCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.rawValue)) else {
            throw PresetAPIError.invalidResponse
        }
        serviceID = try container.decode(String.self, forKey: .init("serviceId"))
        serviceName = try container.decode(String.self, forKey: .init("serviceName"))
        planID = try container.decode(String.self, forKey: .init("planId"))
        planName = try container.decode(String.self, forKey: .init("planName"))
        category = try container.decode(String.self, forKey: .init("category"))
        monthlyPrice = try container.decode(Decimal?.self, forKey: .init("monthlyPrice"))
        annualPrice = try container.decode(Decimal?.self, forKey: .init("annualPrice"))
        currency = try container.decode(String.self, forKey: .init("currency"))
    }

    func validated() throws -> Preset {
        guard let currency = Currency(rawValue: currency) else { throw PresetAPIError.invalidResponse }
        let monthly = try monthlyPrice.map { try Self.amount($0, currency: currency) }
        let annual = try annualPrice.map { try Self.amount($0, currency: currency) }
        return try Preset(
            serviceID: serviceID,
            serviceName: serviceName,
            planID: planID,
            planName: planName,
            category: category,
            monthlyPrice: monthly,
            annualPrice: annual,
            currency: currency
        )
    }

    private static func amount(_ value: Decimal, currency: Currency) throws -> SubscriptionAmount {
        guard value >= 0, !value.isNaN else { throw PresetAPIError.invalidResponse }
        let string = NSDecimalNumber(decimal: value).stringValue
        do { return try SubscriptionAmount.parse(string, currency: currency) }
        catch { throw PresetAPIError.invalidResponse }
    }
}

private struct PresetCodingKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(stringValue: String) {
        self.init(stringValue)
    }

    init?(intValue: Int) { return nil }
}
