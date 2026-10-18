import FirebaseAuth
import FirebaseCore
import Foundation
import SubscriptionCore

enum FirebaseRuntimeError: Error, LocalizedError {
    case configurationMissing
    case configurationMismatch
    case notConfigured
    case nonAnonymousUser

    var errorDescription: String? {
        switch self {
        case .configurationMissing:
            "Firebase設定が見つかりません。共有機能を利用できません。"
        case .configurationMismatch:
            "Firebase設定とアプリ環境が一致しません。共有機能を利用できません。"
        case .notConfigured:
            "Firebase認証を初期化できませんでした。"
        case .nonAnonymousUser:
            "匿名ユーザー以外の認証状態が検出されました。安全のため処理を中止しました。"
        }
    }
}

@MainActor
final class FirebaseRuntime {
    static let shared = FirebaseRuntime()

    private(set) var setupError: FirebaseRuntimeError?

    func configure() {
        guard let path = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
              let options = FirebaseOptions(contentsOfFile: path) else {
            setupError = .configurationMissing
            return
        }
        let expectedProjectID = Bundle.main.object(forInfoDictionaryKey: "FIREBASE_PROJECT_ID") as? String
        guard options.projectID == expectedProjectID,
              options.bundleID == Bundle.main.bundleIdentifier else {
            setupError = .configurationMismatch
            return
        }
        FirebaseApp.configure(options: options)
        setupError = nil
    }

    func tokenProvider() throws -> FirebaseAnonymousTokenProvider {
        guard setupError == nil, let app = FirebaseApp.app() else {
            throw setupError ?? FirebaseRuntimeError.notConfigured
        }
        return FirebaseAnonymousTokenProvider(auth: Auth.auth(app: app))
    }
}

final class FirebaseAnonymousTokenProvider: IDTokenProvider, @unchecked Sendable {
    private let auth: Auth

    init(auth: Auth) {
        self.auth = auth
    }

    func validIDToken() async throws -> String {
        let user: User
        if let currentUser = auth.currentUser {
            user = currentUser
        } else {
            user = try await auth.signInAnonymously().user
        }
        guard user.isAnonymous else { throw FirebaseRuntimeError.nonAnonymousUser }
        return try await user.getIDToken()
    }

    func refreshedIDToken() async throws -> String {
        guard let user = auth.currentUser else { return try await validIDToken() }
        guard user.isAnonymous else { throw FirebaseRuntimeError.nonAnonymousUser }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            user.getIDTokenForcingRefresh(true) { token, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let token {
                    continuation.resume(returning: token)
                } else {
                    continuation.resume(throwing: FirebaseRuntimeError.notConfigured)
                }
            }
        }
    }
}
