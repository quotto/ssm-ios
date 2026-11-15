import SwiftUI
import UIKit
import Charts
import CoreImage.CIFilterBuiltins
import SubscriptionCore
import LicenseList

@main
struct SimpleSubscriptionManagerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(model)
                .tint(SSMStyle.primary)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        FirebaseRuntime.shared.configure()
        return true
    }
}

private enum CategoryEditConflict: LocalizedError {
    case changed(SubscriptionCore.Category)
    case removed

    var errorDescription: String? {
        switch self {
        case .changed: "カテゴリの編集が競合しました"
        case .removed: "編集中のカテゴリは削除済みです"
        }
    }
}

private enum SubscriptionEditConflict: LocalizedError {
    case removed

    var errorDescription: String? { "対象の登録が見つかりません" }
}

@MainActor
private final class AppModel: ObservableObject {
    @Published private(set) var subscriptions: [Subscription] = []
    @Published private(set) var categories: [SubscriptionCore.Category] = []
    @Published private(set) var categoryLoadError: String?
    @Published private(set) var presets: [Preset] = []
    @Published private(set) var exchangeRate: Int64 = 160
    #if E2E_TESTING
    @Published private(set) var e2eCategoryLoadError: String?
    #endif
    @Published private(set) var sharingWorkspaceID: UUID?
    @Published private(set) var sharingLifecycle: SharingLifecycleState?
    @Published private(set) var sharingMembers: [SharedMember] = []
    @Published private(set) var selfMembershipID: UUID?
    @Published private(set) var pendingSharingRestoreWorkspaceID: UUID?
    @Published private(set) var pendingInvitationPreview: InvitationPreview?
    @Published private(set) var invitationHasLocalChanges = false
    @Published private(set) var sharingRuntimeReady = false
    @Published private(set) var sharingAvailabilityMessage: String?
    @Published private(set) var isRefreshingSharedData = false
    @Published var sharingRefreshErrorMessage: String?
    @Published var sharingErrorMessage: String?
    @Published var errorMessage: String?

    private var store: LocalStore?
    private var sharingAPI: SharingAPIClient?
    private var identityCoordinator: SharingIdentityCoordinator?
    private var refreshCoordinator: SharingRefreshCoordinator?
    private var pendingInvitationToken: String?
    #if E2E_TESTING
    private var e2eCategoryConflictInjected = false
    #endif

    init() {
        do {
            #if E2E_TESTING
            #if targetEnvironment(simulator)
            let usesSharedOwnerUITestFixture = ProcessInfo.processInfo.arguments.contains("uiTestSharedOwner")
                || UserDefaults.standard.bool(forKey: "uiTestSharedOwner")
            if usesSharedOwnerUITestFixture {
                let fixtureStore = try LocalStore(inMemory: true)
                try fixtureStore.replaceSharedSnapshot(Self.sharedOwnerUITestSnapshot(), replacingLocalData: true)
                store = fixtureStore
            } else {
                store = try LocalStore(storeURL: E2EScenarioFixture.storeURL())
            }
            #else
            store = try LocalStore(storeURL: E2EScenarioFixture.storeURL())
            #endif
            #else
            #if targetEnvironment(simulator)
            // Keep this fixture off physical devices and avoid touching shared API state in UI regression tests.
            let usesSharedOwnerUITestFixture = ProcessInfo.processInfo.arguments.contains("uiTestSharedOwner")
                || UserDefaults.standard.bool(forKey: "uiTestSharedOwner")
            let initializedStore = try LocalStore(inMemory: usesSharedOwnerUITestFixture)
            if usesSharedOwnerUITestFixture {
                try initializedStore.replaceSharedSnapshot(Self.sharedOwnerUITestSnapshot(), replacingLocalData: true)
            }
            #else
            let initializedStore = try LocalStore()
            #endif
            store = initializedStore
            #endif
            reload()
            #if E2E_TESTING
            #if targetEnvironment(simulator)
            if usesSharedOwnerUITestFixture {
                sharingRuntimeReady = true
                return
            }
            #endif
            #endif
            #if !E2E_TESTING
            #if targetEnvironment(simulator)
            if usesSharedOwnerUITestFixture {
                sharingRuntimeReady = true
                return
            }
            #endif
            Task { await configureRemoteServices() }
            #endif
        } catch {
            store = nil
            errorMessage = error.localizedDescription
        }
    }

    func reload() {
        guard let store else { return }
        do {
            subscriptions = try store.subscriptions()
            do {
                #if E2E_TESTING
                if let e2eCategoryLoadError {
                    categoryLoadError = e2eCategoryLoadError
                    if e2eScenarioID != "00074" { categories = [] }
                } else {
                    categories = try store.categories()
                    categoryLoadError = nil
                }
                #else
                categories = try store.categories()
                categoryLoadError = nil
                #endif
            } catch {
                categoryLoadError = "カテゴリを読み込めませんでした"
            }
            presets = try store.presetSnapshot()?.presets ?? []
            exchangeRate = try store.exchangeRate()
            sharingWorkspaceID = try store.sharingWorkspaceID()
            sharingLifecycle = try store.sharingLifecycleState()
            sharingMembers = try store.sharingMembers()
            selfMembershipID = try store.sharingSelfMembershipID()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshSharedData() async {
        guard sharingWorkspaceID != nil else { return }
        guard let refreshCoordinator else {
            sharingRefreshErrorMessage = sharingAvailabilityMessage ?? "共有機能を利用できません"
            return
        }

        isRefreshingSharedData = true
        defer { isRefreshingSharedData = false }

        do {
            switch try await refreshCoordinator.refresh() {
            case .membershipRevoked:
                sharingErrorMessage = "共有から削除されたため、この端末の共有データを初期化しました。"
            case .workspaceDeleted:
                sharingErrorMessage = "共有データが削除されたため、この端末をローカル管理へ戻しました。"
            case .savedWorkspaceUnavailable:
                sharingRefreshErrorMessage = SharingAPIError.notFound.localizedDescription
            case .localOnly, .restored, .replacementRequiresConfirmation, .refreshed:
                sharingRefreshErrorMessage = nil
            }
            reload()
        } catch {
            sharingRefreshErrorMessage = error.localizedDescription
        }
    }

    func updateExchangeRate(_ value: Int64) throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        #if E2E_TESTING
        if e2eScenarioID == "00093" { throw LocalStoreError.corruptedStore }
        #endif
        try store.setExchangeRate(value)
        reload()
    }

    func startSharing() async {
        guard let store, let sharingAPI else {
            sharingErrorMessage = sharingAvailabilityMessage ?? "共有機能を利用できません"
            return
        }
        do {
            let plan = try SharingUploadPlan(categories: store.categories(), subscriptions: store.subscriptions())
            let coordinator = SharingStartCoordinator(store: store, api: sharingAPI)
            _ = try await coordinator.start(plan: plan, consentVersion: "sharing-consent-v1")
            reload()
        } catch {
            sharingErrorMessage = error.localizedDescription
            reload()
        }
    }

    func saveSubscription(_ subscription: Subscription, editingExisting: Bool = false) async throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        #if E2E_TESTING
        if ["00061", "00062"].contains(e2eScenarioID) { throw LocalStoreError.corruptedStore }
        if e2eScenarioID == "00063" { try await Task.sleep(for: .seconds(2)) }
        #endif
        let exists = try store.subscriptions().contains(where: { $0.id == subscription.id })
        if editingExisting && !exists { throw SubscriptionEditConflict.removed }
        if try store.sharingWorkspaceID() != nil {
            let command: SharingMutationCommand
            if exists {
                command = try .updateSubscription(subscription, expectedRevision: store.sharingSubscriptionRevision(id: subscription.id))
            } else {
                command = try .createSubscription(subscription)
            }
            try await performSharedMutation(command)
        } else if exists {
            try store.update(subscription)
        } else {
            try store.add(subscription)
        }
        reload()
    }

    func deleteSubscription(_ subscription: Subscription) async throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        #if E2E_TESTING
        if e2eScenarioID == "00049" { throw LocalStoreError.corruptedStore }
        if ["00048", "00050"].contains(e2eScenarioID) { try await Task.sleep(for: .seconds(2)) }
        #endif
        if try store.sharingWorkspaceID() != nil {
            let revision = try store.sharingSubscriptionRevision(id: subscription.id)
            try await performSharedMutation(.deleteSubscription(id: subscription.id, expectedRevision: revision))
        } else {
            try store.deleteSubscription(id: subscription.id)
        }
        reload()
    }

    func saveCategory(
        id: UUID = UUID(), name: String, color: String,
        original: SubscriptionCore.Category? = nil
    ) async throws -> SubscriptionCore.Category {
        guard let store else { throw LocalStoreError.corruptedStore }
        let category: SubscriptionCore.Category
        if let original {
            #if E2E_TESTING
            if !e2eCategoryConflictInjected && e2eScenarioID == "00029" {
                _ = try store.updateCategory(id: id, name: "最新版", color: original.color)
                e2eCategoryConflictInjected = true
            } else if !e2eCategoryConflictInjected && e2eScenarioID == "00030" {
                try store.deleteCategory(id: id)
                e2eCategoryConflictInjected = true
            }
            #endif
            guard let current = try store.categories().first(where: { $0.id == id }) else {
                reload()
                throw CategoryEditConflict.removed
            }
            guard current.name == original.name && current.color == original.color else {
                reload()
                throw CategoryEditConflict.changed(current)
            }
        }
        if try store.categories().contains(where: { $0.id == id }) {
            category = try SubscriptionCore.Category(id: id, name: ValidatedName(name).value, color: color)
            if let workspaceID = try store.sharingWorkspaceID() {
                do {
                    try await performSharedMutation(.updateCategory(category, expectedRevision: store.sharingCategoryRevision(id: id)))
                } catch SharingAPIError.server(status: 409, code: "ITEM_CONFLICT") {
                    guard let sharingAPI else { throw SharingAPIError.missingIDToken }
                    let snapshot = try await sharingAPI.fetchWorkspace(workspaceHint: workspaceID)
                    try store.replaceSharedSnapshot(snapshot)
                    reload()
                    guard let latest = try store.categories().first(where: { $0.id == id }) else {
                        throw CategoryEditConflict.removed
                    }
                    throw CategoryEditConflict.changed(latest)
                }
            } else {
                _ = try store.updateCategory(id: id, name: name, color: color)
            }
        } else {
            if try store.sharingWorkspaceID() != nil {
                category = try SubscriptionCore.Category(id: id, name: name, color: color)
                try await performSharedMutation(.createCategory(category))
            } else {
                category = try store.addCategory(name: name, color: color)
            }
        }
        reload()
        return category
    }

    func deleteCategory(_ category: SubscriptionCore.Category) async throws {
        guard let store else { throw LocalStoreError.corruptedStore }
        if try store.sharingWorkspaceID() != nil {
            let revision = try store.sharingCategoryRevision(id: category.id)
            try await performSharedMutation(.deleteCategory(id: category.id, expectedRevision: revision))
        } else {
            try store.deleteCategory(id: category.id)
        }
        reload()
    }

    #if E2E_TESTING
    @Published private(set) var e2eScenarioID: String?
    @Published private(set) var e2eDiagnostics: E2EDiagnostics?

    func removeEditingSubscriptionForE2E(id: UUID) {
        guard e2eScenarioID == "00060", let store else { return }
        do {
            guard try store.subscriptions().contains(where: { $0.id == id }) else { return }
            try store.deleteSubscription(id: id)
            reload()
        }
        catch { errorMessage = error.localizedDescription }
    }

    func removeSelectedCategoryForE2E(id: UUID) {
        guard e2eScenarioID == "00025", let store else { return }
        do {
            guard try store.categories().contains(where: { $0.id == id }) else { return }
            try store.deleteCategory(id: id)
            reload()
        }
        catch { errorMessage = error.localizedDescription }
    }

    func loadE2EScenario(_ url: URL) {
        guard url.scheme == "ssm-e2e", url.host == "scenario",
              let id = url.pathComponents.last,
              id.range(of: #"^[0-9]{5}$"#, options: .regularExpression) != nil else { return }
        do {
            // Only the dedicated E2E database is replaced; production data is never opened.
            store = nil
            try E2EScenarioFixture.resetStore()
            let fixtureStore = try LocalStore(storeURL: E2EScenarioFixture.storeURL())
            try E2EScenarioFixture.seed(id: id, into: fixtureStore)
            store = fixtureStore
            e2eScenarioID = id
            e2eCategoryConflictInjected = false
            sharingAPI = nil
            identityCoordinator = nil
            pendingInvitationToken = nil
            sharingRuntimeReady = false
            sharingAvailabilityMessage = nil
            sharingErrorMessage = nil
            e2eCategoryLoadError = nil
            if ["00020", "00024", "00073"].contains(id) {
                e2eCategoryLoadError = id == "00073"
                    ? "カテゴリを読み込めませんでした"
                    : "カテゴリの読み込みに失敗しました"
            }
            reload()
            e2eDiagnostics = id == "00006" ? try E2EScenarioFixture.diagnostics() : nil
            if id == "00136" { Task { await configureRemoteServices() } }
        } catch {
            errorMessage = "E2Eシナリオの準備に失敗しました: \(error.localizedDescription)"
        }
    }

    func simulateE2ECategoryReloadFailure(_ url: URL) {
        guard url.scheme == "ssm-e2e", url.host == "reload-categories",
              url.pathComponents.last == "00074", e2eScenarioID == "00074" else { return }
        e2eCategoryLoadError = "カテゴリを読み込めませんでした"
        reload()
    }

    #endif

    func retryCategoryLoad() {
        #if E2E_TESTING
        e2eCategoryLoadError = nil
        #endif
        reload()
    }

    func createInvitation(label: String) async throws -> IssuedInvitation {
        guard let api = sharingAPI, let workspaceID = try store?.sharingWorkspaceID() else {
            throw SharingAPIError.missingIDToken
        }
        let invitation = try await api.createInvitation(label: label, workspaceID: workspaceID)
        guard let base = Bundle.main.object(forInfoDictionaryKey: "INVITE_BASE_URL") as? String,
              let host = URL(string: base)?.host else { throw SharingAPIError.invalidBaseURL }
        return try IssuedInvitation(url: invitation.url, expectedHost: host, expiresAt: invitation.expiresAt)
    }

    func updateMemberLabel(_ member: SharedMember, label: String) async throws {
        let command = try SharingMutationCommand.updateMemberLabel(membershipID: member.id, label: label)
        try await performSharedMutation(command)
        reload()
    }

    func removeMember(_ member: SharedMember) async throws {
        try await performSharedMutation(.deleteMember(membershipID: member.id))
        reload()
    }

    func leaveWorkspace() async throws {
        guard let store, let workspaceID = try store.sharingWorkspaceID(), let api = sharingAPI else {
            throw SharingAPIError.missingIDToken
        }
        try await SharingExitCoordinator(store: store, api: api).leave(workspaceID: workspaceID)
        reload()
    }

    func prepareWorkspaceDeletion() async throws -> Int64 {
        guard let store, let workspaceID = try store.sharingWorkspaceID(), let api = sharingAPI else {
            throw SharingAPIError.missingIDToken
        }
        let snapshot = try await api.fetchWorkspace(workspaceHint: workspaceID)
        guard snapshot.workspaceID == workspaceID else { throw LocalStoreError.workspaceMismatch }
        try store.replaceSharedSnapshot(snapshot)
        reload()
        return snapshot.workspaceRevision
    }

    func deleteWorkspace(expectedRevision: Int64) async throws {
        guard let store, let workspaceID = try store.sharingWorkspaceID(), let api = sharingAPI else {
            throw SharingAPIError.missingIDToken
        }
        try await SharingExitCoordinator(store: store, api: api).deleteWorkspace(
            workspaceID: workspaceID, expectedRevision: expectedRevision
        )
        reload()
    }

    func receiveInvitationURL(_ url: URL) {
        do {
            guard let base = Bundle.main.object(forInfoDictionaryKey: "INVITE_BASE_URL") as? String,
                  let host = URL(string: base)?.host else { throw InvitationLinkError.invalidURL }
            let invite = try InvitationLink(url: url, expectedHost: host)
            pendingInvitationToken = invite.token
            pendingInvitationPreview = nil
            if sharingAPI != nil { Task { await previewPendingInvitation() } }
        } catch {
            sharingErrorMessage = InvitationLinkError.invalidURL.localizedDescription
        }
    }

    func dismissInvitation() {
        pendingInvitationToken = nil
        pendingInvitationPreview = nil
        invitationHasLocalChanges = false
    }

    func acceptInvitation() async {
        guard let token = pendingInvitationToken, let store, let api = sharingAPI else {
            sharingErrorMessage = sharingAvailabilityMessage ?? "招待を確認できません"
            return
        }
        do {
            _ = try await SharingJoinCoordinator(store: store, api: api).accept(
                token: token, replacingLocalData: invitationHasLocalChanges
            )
            dismissInvitation()
            reload()
        } catch {
            sharingErrorMessage = error.localizedDescription
        }
    }

    func confirmSharingRestore() async {
        guard let identityCoordinator, let workspaceID = pendingSharingRestoreWorkspaceID else { return }
        do {
            try await identityCoordinator.confirmRestore(workspaceID: workspaceID)
            pendingSharingRestoreWorkspaceID = nil
            reload()
        } catch {
            sharingErrorMessage = error.localizedDescription
        }
    }

    func dismissSharingRestore() {
        pendingSharingRestoreWorkspaceID = nil
    }

    private func configureRemoteServices() async {
        guard let store else { return }
        do {
            let provider = try FirebaseRuntime.shared.tokenProvider()
            guard let apiBase = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String,
                  let apiURL = URL(string: apiBase) else {
                throw SharingAPIError.invalidBaseURL
            }
            let api = try SharingAPIClient(baseURL: apiURL, tokenProvider: provider)
            sharingAPI = api
            let refresh = SharingRefreshCoordinator(store: store, api: api)
            refreshCoordinator = refresh
            try await resumePendingSharingWork(store: store, api: api)
            let identity = SharingIdentityCoordinator(store: store, api: api)
            identityCoordinator = identity
            let identityResult = if try store.sharingWorkspaceID() == nil {
                try await identity.checkOnLaunch()
            } else {
                try await refresh.refresh()
            }
            switch identityResult {
            case .replacementRequiresConfirmation(let workspaceID):
                pendingSharingRestoreWorkspaceID = workspaceID
            case .membershipRevoked:
                sharingErrorMessage = "共有から削除されたため、この端末の共有データを初期化しました。"
            case .workspaceDeleted:
                sharingErrorMessage = "共有データが削除されたため、この端末をローカル管理へ戻しました。"
            case .localOnly, .restored, .refreshed, .savedWorkspaceUnavailable:
                break
            }
            sharingRuntimeReady = true
            sharingAvailabilityMessage = nil
            if pendingInvitationToken != nil { await previewPendingInvitation() }
            let presetAPI = try PresetAPIClient(baseURL: apiURL, tokenProvider: provider)
            _ = try await PresetSynchronizer(api: presetAPI, store: store).synchronize()
            reload()
        } catch {
            sharingRuntimeReady = false
            sharingAvailabilityMessage = error.localizedDescription
        }
    }

    private func performSharedMutation(_ command: SharingMutationCommand) async throws {
        guard let store, let api = sharingAPI else { throw SharingAPIError.missingIDToken }
        _ = try await SharingMutationCoordinator(store: store, api: api).perform(command)
    }

    private func previewPendingInvitation() async {
        guard let token = pendingInvitationToken, let store, let api = sharingAPI else {
            sharingErrorMessage = sharingAvailabilityMessage ?? "共有機能を利用できません"
            return
        }
        do {
            invitationHasLocalChanges = try store.hasLocalUserChanges()
            pendingInvitationPreview = try await SharingJoinCoordinator(store: store, api: api).preview(token: token)
        } catch {
            sharingErrorMessage = error.localizedDescription
        }
    }

    private func resumePendingSharingWork(store: LocalStore, api: SharingAPIClient) async throws {
        if try store.sharingUploadRecovery() != nil {
            _ = try await SharingStartCoordinator(store: store, api: api).resumePendingUpload()
            return
        }
        if try store.pendingSharingExitRecovery() != nil {
            try await SharingExitCoordinator(store: store, api: api).resumePendingExit()
            return
        }
        if try store.pendingSharingMutation() != nil {
            _ = try await SharingMutationCoordinator(store: store, api: api).resumePendingMutation()
            return
        }
        if try store.pendingSharingOperationType() == "JOIN" {
            _ = try await SharingJoinCoordinator(store: store, api: api).resumePendingJoin()
        }
    }

    #if targetEnvironment(simulator)
    private static func sharedOwnerUITestSnapshot() throws -> ValidatedSharingSnapshot {
        try ValidatedSharingSnapshot(
            snapshot: SharingSnapshotInput(
                workspaceID: "00000000-0000-4000-8000-000000000001",
                workspaceRevision: 1,
                members: [
                    SharingMemberInput(
                        membershipID: "11111111-1111-4111-8111-111111111111",
                        role: "OWNER",
                        label: "オーナー"
                    ),
                    SharingMemberInput(
                        membershipID: "22222222-2222-4222-8222-222222222222",
                        role: "MEMBER",
                        label: "家族"
                    )
                ],
                categories: [],
                subscriptions: []
            ),
            selfMembership: SharingSelfMembershipInput(
                membershipID: "11111111-1111-4111-8111-111111111111",
                role: "OWNER"
            )
        )
    }

    #endif
}

#if E2E_TESTING
private struct E2EDiagnostics {
    let backupExcluded: Bool
    let logFileCount: Int
}

private enum E2EScenarioFixture {
    static func storeURL() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        return support.appendingPathComponent("SSM-E2E", isDirectory: true)
            .appendingPathComponent("e2e.sqlite")
    }

    static func resetStore() throws {
        let url = try storeURL()
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    static func diagnostics() throws -> E2EDiagnostics {
        let directory = try storeURL().deletingLastPathComponent()
        let backupExcluded = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
            .isExcludedFromBackup == true
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .allObjects.compactMap { $0 as? URL } ?? []
        return E2EDiagnostics(
            backupExcluded: backupExcluded,
            logFileCount: files.filter { $0.pathExtension.lowercased() == "log" }.count
        )
    }

    static func seed(id: String, into store: LocalStore) throws {
        if ["00001", "00002", "00003"].contains(id) {
            for category in try store.categories() { try store.deleteCategory(id: category.id) }
        }
        let defaultCategoryID: UUID?
        if ["00001", "00002", "00003"].contains(id) {
            defaultCategoryID = nil
        } else if let category = try store.categories().first(where: { $0.name == "動画配信" }) {
            defaultCategoryID = category.id
        } else {
            defaultCategoryID = try store.addCategory(name: "動画配信", color: "#29B6F6").id
        }

        if ["00004", "00020", "00137"].contains(id) {
            let preset: Preset
            if id == "00137" {
                preset = try Preset(
                    serviceID: "1password", serviceName: "1password", planID: "families",
                    planName: "Families", category: "クラウドストレージ",
                    monthlyPrice: nil,
                    annualPrice: try SubscriptionAmount(minorUnits: 5_388, currency: .usd),
                    currency: .usd
                )
            } else {
                preset = try Preset(
                    serviceID: "preset-service", serviceName: "プリセットサービス", planID: "basic",
                    planName: "", category: "動画配信",
                    monthlyPrice: try SubscriptionAmount(minorUnits: 980, currency: .jpy),
                    annualPrice: nil, currency: .jpy
                )
            }
            try store.replacePresetSnapshot(PresetSnapshot(version: 1, presets: [preset]))
        }

        if id == "00134" {
            let prefix = "E2E長いカテゴリ"
            let category = try store.addCategory(name: prefix + String(repeating: "長", count: 100 - prefix.count), color: "#29B6F6")
            try add("E2E登録", yen: 1_200, categoryID: category.id, to: store)
            return
        }
        if id == "00117" {
            try add("E2E無料", yen: 0, categoryID: defaultCategoryID, to: store)
            try add("E2E停止", yen: 500, status: .inactive, to: store)
            return
        }
        if id == "00113" {
            try add("E2E動画A", yen: 1_200, categoryID: defaultCategoryID, to: store)
            try add("E2E動画B", yen: 800, categoryID: defaultCategoryID, to: store)
            return
        }
        if id == "00074" {
            _ = try store.addCategory(name: "E2EカテゴリA", color: "#29B6F6")
            return
        }
        if id == "00091" {
            try store.add(Subscription(
                name: "E2Eドル", cycle: .monthly,
                amount: try SubscriptionAmount(minorUnits: 1_000, currency: .usd),
                categoryID: defaultCategoryID
            ))
            return
        }
        if ["00042", "00044", "00075"].contains(id) {
            if id == "00075" {
                _ = try store.addCategory(name: "E2E削除予定カテゴリ", color: "#29B6F6")
            }
            try add("E2E登録", yen: 1_200, categoryID: defaultCategoryID, to: store)
            try add("カテゴリなし登録", yen: 700, to: store)
            try add("無効登録", yen: 500, status: .inactive, to: store)
            if id == "00042" {
                let category: SubscriptionCore.Category
                if let existing = try store.categories().first(where: { $0.name == "AIアシスタント" }) {
                    category = existing
                } else {
                    category = try store.addCategory(name: "AIアシスタント", color: "#29B6F6")
                }
                try add("AI登録", yen: 900, categoryID: category.id, to: store)
                guard let cloud = try store.categories().first(where: { $0.name == "クラウドストレージ" }) else {
                    throw LocalStoreError.corruptedStore
                }
                try add("クラウド登録", yen: 600, categoryID: cloud.id, to: store)
            }
            return
        }
        if id == "00011" {
            try add("既存サービス", yen: 1_200, categoryID: defaultCategoryID, to: store)
            return
        }
        if id == "00025" {
            let oldCategory = try store.addCategory(name: "旧カテゴリ", color: "#29B6F6")
            try add("E2E登録", yen: 1_200, categoryID: oldCategory.id, to: store)
            return
        }
        if ["00047", "00048", "00049", "00050"].contains(id) {
            try add("削除対象", yen: 1_200, categoryID: defaultCategoryID, to: store)
            return
        }
        if id == "00060" {
            try add("削除予定", yen: 1_200, categoryID: defaultCategoryID, to: store)
            return
        }
        if id == "00062" {
            try add("既存サービス", yen: 1_200, categoryID: defaultCategoryID, to: store)
            return
        }
        if id == "00066" {
            try add("有効サービス", yen: 1_200, categoryID: defaultCategoryID, to: store)
            return
        }
        if ["00011", "00025", "00029", "00030", "00047", "00048", "00049", "00050", "00060", "00062", "00066", "00067"].contains(id) {
            try add("E2E登録", yen: 1_200, categoryID: defaultCategoryID, to: store)
        }
    }

    private static func add(
        _ name: String, yen: Int64, categoryID: UUID? = nil,
        status: SubscriptionStatus = .active, to store: LocalStore
    ) throws {
        try store.add(Subscription(
            name: name, cycle: .monthly,
            amount: try SubscriptionAmount(minorUnits: yen, currency: .jpy),
            categoryID: categoryID, status: status
        ))
    }
}
#endif

private enum SSMStyle {
    static let primary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 131 / 255, green: 221 / 255, blue: 224 / 255, alpha: 1) : UIColor(red: 0, green: 122 / 255, blue: 90 / 255, alpha: 1)
    })
    static let onPrimary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0, green: 55 / 255, blue: 59 / 255, alpha: 1) : .white
    })
    static let primaryContainer = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 29 / 255, green: 85 / 255, blue: 89 / 255, alpha: 1) : UIColor(red: 217 / 255, green: 245 / 255, blue: 234 / 255, alpha: 1)
    })
    static let onPrimaryContainer = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 164 / 255, green: 241 / 255, blue: 243 / 255, alpha: 1) : UIColor(red: 0, green: 56 / 255, blue: 42 / 255, alpha: 1)
    })
    static let warning = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 255 / 255, green: 180 / 255, blue: 171 / 255, alpha: 1) : UIColor(red: 179 / 255, green: 38 / 255, blue: 30 / 255, alpha: 1)
    })
    static let ink = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 230 / 255, green: 240 / 255, blue: 236 / 255, alpha: 1) : UIColor(red: 21 / 255, green: 35 / 255, blue: 31 / 255, alpha: 1)
    })
    static let background = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 17 / 255, green: 25 / 255, blue: 24 / 255, alpha: 1) : UIColor(red: 247 / 255, green: 249 / 255, blue: 248 / 255, alpha: 1)
    })
    static let surface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 28 / 255, green: 37 / 255, blue: 35 / 255, alpha: 1) : .white
    })
    static let surfaceContainerLow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 25 / 255, green: 28 / 255, blue: 28 / 255, alpha: 1) : UIColor(red: 243 / 255, green: 245 / 255, blue: 244 / 255, alpha: 1)
    })
    static let selectedTab = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 32 / 255, green: 66 / 255, blue: 65 / 255, alpha: 1) : UIColor(red: 207 / 255, green: 235 / 255, blue: 237 / 255, alpha: 1)
    })

    static func subscriptionCardBackgroundHex(categoryColor: String?) -> String? {
        guard let categoryColor else { return nil }
        let backgrounds: [String: String] = [
            "#EF5350": "#FFCDD2", "#EC407A": "#F8BBD0", "#AB47BC": "#E1BEE7",
            "#5C6BC0": "#C5CAE9", "#42A5F5": "#BBDEFB", "#26C6DA": "#B2EBF2",
            "#26A69A": "#B2DFDB", "#66BB6A": "#C8E6C9", "#9CCC65": "#DDEFCB",
            "#FFCA28": "#FFF9C4", "#FFA726": "#FFE0B2", "#8D6E63": "#D7CCC8",
            "#7E57C2": "#D1C4E9", "#29B6F6": "#B3E5FC", "#43A047": "#A5D6A7",
            "#78909C": "#CFD8DC"
        ]
        return backgrounds[categoryColor.uppercased()]
    }

    static func categoryContentColor(hex: String) -> Color {
        let digits = hex.dropFirst()
        guard let value = UInt64(digits, radix: 16) else { return .black }
        let channels = [Double((value >> 16) & 0xFF), Double((value >> 8) & 0xFF), Double(value & 0xFF)]
            .map { channel -> Double in
                let normalized = channel / 255
                return normalized <= 0.04045 ? normalized / 12.92 : pow((normalized + 0.055) / 1.055, 2.4)
            }
        let luminance = 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        let blackContrast = (luminance + 0.05) / 0.05
        let whiteContrast = 1.05 / (luminance + 0.05)
        return blackContrast >= whiteContrast ? .black : .white
    }
}

private enum AppTab: Hashable {
    case list, summary, categories, sharing, settings
}

private struct RootTabView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selectedTab: AppTab = .list
    @State private var listSearchText = ""
    @State private var listShowInactive = false
    @State private var listFilterByCategory = false
    @State private var listSelectedCategoryIDs: Set<UUID> = []
    @State private var listIncludeUncategorized = false
    @State private var summaryPeriod: SummaryPeriod = .monthly
    @State private var summaryPath: [SummaryCategory] = []
    @State private var summaryIsOtherSelected = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                #if E2E_TESTING
                if let diagnostics = model.e2eDiagnostics {
                    VStack(spacing: 12) {
                        Text("バックアップ除外: \(diagnostics.backupExcluded ? "有効" : "無効")")
                        Text("永続ログファイル: \(diagnostics.logFileCount)件")
                    }
                    .font(.title3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(SSMStyle.background)
                    .zIndex(1)
                }
                #endif
                Group {
                    switch selectedTab {
                    case .list:
                        SubscriptionListView(
                            searchText: $listSearchText,
                            showInactive: $listShowInactive,
                            filterByCategory: $listFilterByCategory,
                            selectedCategoryIDs: $listSelectedCategoryIDs,
                            includeUncategorized: $listIncludeUncategorized
                        )
                    case .summary:
                        SummaryView(
                            period: $summaryPeriod,
                            path: $summaryPath,
                            isOtherSelected: $summaryIsOtherSelected
                        )
                    case .categories:
                        CategoryListView()
                    case .sharing:
                        SharingView()
                    case .settings:
                        SettingsView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomNavigation
        }
        .background(SSMStyle.background.ignoresSafeArea())
        .alert("共有データを復元しますか？", isPresented: Binding(
            get: { model.pendingSharingRestoreWorkspaceID != nil },
            set: { if !$0 { model.dismissSharingRestore() } }
        )) {
            Button("共有データで置き換える", role: .destructive) {
                Task { await model.confirmSharingRestore() }
            }
            Button("今は復元しない", role: .cancel) { model.dismissSharingRestore() }
        } message: {
            Text("このFirebase匿名ユーザーは共有に参加しています。この端末の登録内容とカテゴリを共有データで置き換えます。置き換え前に端末データを確認してください。")
        }
        .alert("共有データを更新できませんでした", isPresented: Binding(
            get: { model.sharingRefreshErrorMessage != nil },
            set: { if !$0 { model.sharingRefreshErrorMessage = nil } }
        )) {
            Button("閉じる", role: .cancel) { model.sharingRefreshErrorMessage = nil }
        } message: {
            Text(model.sharingRefreshErrorMessage ?? "")
        }
        .onOpenURL {
            #if E2E_TESTING
            if $0.scheme == "ssm-e2e" {
                if $0.host == "reload-categories" {
                    model.simulateE2ECategoryReloadFailure($0)
                    return
                }
                selectedTab = ["00029", "00030"].contains($0.pathComponents.last ?? "") ? .categories : .list
                model.loadE2EScenario($0)
                return
            }
            #endif
            selectedTab = .sharing
            model.receiveInvitationURL($0)
        }
        .onChange(of: model.categories) { _, categories in
            guard model.categoryLoadError == nil else { return }
            listSelectedCategoryIDs.formIntersection(Set(categories.map(\.id)))
        }
        .sheet(isPresented: Binding(get: { model.pendingInvitationPreview != nil }, set: { if !$0 { model.dismissInvitation() } })) {
            if let preview = model.pendingInvitationPreview {
                InvitationAcceptanceSheet(preview: preview) {
                    Task { await model.acceptInvitation() }
                } onCancel: { model.dismissInvitation() }
                    .environmentObject(model)
            }
        }
    }

    private var bottomNavigation: some View {
        HStack(spacing: 2) {
            tabButton(.list, title: "一覧", symbol: "list.bullet")
            tabButton(.summary, title: "サマリー", symbol: "chart.pie.fill")
            tabButton(.categories, title: "カテゴリ", symbol: "square.grid.2x2.fill")
            tabButton(.sharing, title: "共有", symbol: "person.2.fill")
            tabButton(.settings, title: "設定", symbol: "gearshape.fill")
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(SSMStyle.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5) }
    }

    private func tabButton(_ tab: AppTab, title: String, symbol: String) -> some View {
        let selected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(selected ? SSMStyle.selectedTab : .clear, in: Capsule())
                Text(title)
                    .font(.footnote.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? SSMStyle.ink : Color(uiColor: .secondaryLabel))
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("e2e_tab_\(String(describing: tab))")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .frame(minHeight: 44)
    }
}

private struct SharedRefreshButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.sharingWorkspaceID != nil {
            Button {
                Task { await model.refreshSharedData() }
            } label: {
                Group {
                    if model.isRefreshingSharedData {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                    }
                }
                .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(model.isRefreshingSharedData)
            .accessibilityLabel(model.isRefreshingSharedData ? "共有データを更新中" : "共有データを更新")
        }
    }
}

private extension View {
    @ViewBuilder
    func sharedRefreshable(enabled: Bool, action: @escaping () async -> Void) -> some View {
        if enabled {
            refreshable { await action() }
        } else {
            self
        }
    }
}

private struct CategoryLoadFailureView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let message = model.categoryLoadError {
            HStack {
                Text(message)
                    .foregroundStyle(.red)
                Spacer()
                Button("再試行") { model.retryCategoryLoad() }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

private struct SubscriptionListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingNewSubscription = false
    @State private var subscriptionToEdit: Subscription?
    @State private var subscriptionToDelete: Subscription?
    @State private var isDeletingSubscription = false
    @Binding var searchText: String
    @Binding var showInactive: Bool
    @Binding var filterByCategory: Bool
    @Binding var selectedCategoryIDs: Set<UUID>
    @Binding var includeUncategorized: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    listHeader
                    if isDeletingSubscription {
                        ProgressView("削除中…")
                            .frame(maxWidth: .infinity)
                    }
                    if model.categoryLoadError != nil { CategoryLoadFailureView() }
                    searchField
                    filterControls
                    listContent
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 92)
                .frame(maxWidth: .infinity, minHeight: 1, alignment: .top)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.always)
            .background(SSMStyle.background)
            .sharedRefreshable(enabled: model.sharingWorkspaceID != nil) {
                await model.refreshSharedData()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .bottomTrailing) {
                Button { showingNewSubscription = true } label: {
                    Image(systemName: "plus")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(SSMStyle.onPrimaryContainer)
                        .frame(width: 60, height: 60)
                        .background(SSMStyle.primaryContainer, in: Circle())
                        .shadow(color: .black.opacity(0.16), radius: 6, y: 3)
                }
                .accessibilityLabel("サブスクリプションを追加")
                .accessibilityIdentifier("e2e_add_subscription")
                .disabled(model.subscriptions.count >= 1_000)
                .padding(.trailing, 20)
                .padding(.bottom, 20)
            }
            .sheet(isPresented: $showingNewSubscription) { NewSubscriptionSheet() }
            .sheet(item: $subscriptionToEdit) { NewSubscriptionSheet(existing: $0) }
            .confirmationDialog(
                "「\(subscriptionToDelete?.name ?? "")」を削除しますか？",
                isPresented: Binding(
                    get: { subscriptionToDelete != nil },
                    set: { if !$0 { subscriptionToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) { deleteSelectedSubscription() }
                Button("キャンセル", role: .cancel) { subscriptionToDelete = nil }
            } message: {
                Text("削除した登録は元に戻せません。")
            }
            .alert("エラー", isPresented: errorPresented) {
                Button("閉じる", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .onAppear { model.reload() }
            #if E2E_TESTING
            .onChange(of: model.e2eScenarioID) { _, id in
                if ["00020", "00024"].contains(id) { showingNewSubscription = true }
                if id == "00025" { subscriptionToEdit = model.subscriptions.first }
            }
            #endif
        }
    }

    private var listHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("一覧").font(.largeTitle.bold()).foregroundStyle(SSMStyle.ink)
                Text("有効なサブスクリプション \(model.subscriptions.filter { $0.status == .active }.count)件")
                    .font(.subheadline).foregroundStyle(SSMStyle.primary)
            }
            Spacer()
            SharedRefreshButton()
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color(uiColor: .secondaryLabel))
            TextField("サービス名を検索", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("サービス名を検索")
                .accessibilityIdentifier("e2e_search")
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .accessibilityLabel("検索を消去")
            }
        }
        .font(.body)
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(SSMStyle.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(uiColor: .systemGray4), lineWidth: 1))
    }

    private var filterControls: some View {
        HStack(spacing: 10) {
            filterChip(showInactive ? "有効のみ" : "無効も表示", selected: showInactive) { showInactive.toggle() }
            Menu {
                Button {
                    toggleCategorySelection(id: nil)
                } label: {
                    HStack {
                        Text("カテゴリなし")
                        if includeUncategorized { Image(systemName: "checkmark") }
                    }
                }
                ForEach(model.categories) { category in
                    Button {
                        toggleCategorySelection(id: category.id)
                    } label: {
                        HStack {
                            Text(category.name)
                            if selectedCategoryIDs.contains(category.id) { Image(systemName: "checkmark") }
                        }
                    }
                }
                if filterByCategory {
                    Divider()
                    Button("カテゴリ絞り込みを解除") {
                        filterByCategory = false
                        selectedCategoryIDs = []
                        includeUncategorized = false
                    }
                }
            } label: {
                Label(selectedCategoryLabel, systemImage: "chevron.down")
                    .accessibilityIdentifier("e2e_category_filter")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(filterByCategory ? SSMStyle.primary : Color(uiColor: .secondaryLabel))
                    .padding(.horizontal, 14).frame(minHeight: 40)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(uiColor: .systemGray3), lineWidth: 1.2))
            }
            .disabled(model.categoryLoadError != nil)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var listContent: some View {
        if model.subscriptions.isEmpty {
            emptyState
                .frame(maxWidth: .infinity, minHeight: 150)
                .padding(.horizontal, 20)
        } else if visibleSubscriptions.isEmpty {
            ContentUnavailableView("該当する登録はありません", systemImage: "magnifyingglass", description: Text("検索語や絞り込み条件を変更してください。"))
                .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            LazyVStack(spacing: 9) {
                ForEach(visibleSubscriptions) { subscription in
                    SubscriptionSwipeRow(
                        onSelect: { subscriptionToEdit = subscription },
                        onDelete: { if !isDeletingSubscription { subscriptionToDelete = subscription } }
                    ) {
                        SubscriptionRow(subscription: subscription)
                    }
                    .accessibilityAction(named: Text("削除")) {
                        if !isDeletingSubscription { subscriptionToDelete = subscription }
                    }
                    .contextMenu {
                        Button("編集", systemImage: "pencil") { subscriptionToEdit = subscription }
                        Button("削除", systemImage: "trash", role: .destructive) { subscriptionToDelete = subscription }
                            .disabled(isDeletingSubscription)
                    }
                    .accessibilityHint("登録内容を編集します。長押しすると削除できます")
                }
            }
        }
    }

    private var emptyState: some View {
        Text("サブスクリプションはありません")
            .font(.title3.weight(.bold))
            .foregroundStyle(SSMStyle.ink)
            .multilineTextAlignment(.center)
    }

    private var selectedCategoryLabel: String {
        guard filterByCategory else { return "カテゴリ" }
        let names = model.categories.filter { selectedCategoryIDs.contains($0.id) }.map(\.name)
        if includeUncategorized { return names.isEmpty ? "カテゴリなし" : "カテゴリ \(names.count + 1)" }
        return names.isEmpty ? "カテゴリを選択" : (names.count == 1 ? names[0] : "カテゴリ \(names.count)")
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? SSMStyle.primary : Color(uiColor: .secondaryLabel))
                .padding(.horizontal, 14).frame(minHeight: 40)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(uiColor: .systemGray3), lineWidth: 1.2))
        }.buttonStyle(.plain)
    }

    private var errorPresented: Binding<Bool> {
        Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var visibleSubscriptions: [Subscription] {
        model.subscriptions.filter { item in
            let matchesSearch = searchText.isEmpty || item.name.localizedCaseInsensitiveContains(searchText)
            let matchesStatus = showInactive || item.status == .active
            let matchesCategory: Bool
            if !filterByCategory {
                matchesCategory = true
            } else if let categoryID = item.categoryID {
                matchesCategory = selectedCategoryIDs.contains(categoryID)
            } else {
                matchesCategory = includeUncategorized
            }
            return matchesSearch && matchesStatus && matchesCategory
        }
    }

    private func toggleCategorySelection(id: UUID?) {
        filterByCategory = true
        if let id {
            if selectedCategoryIDs.contains(id) { selectedCategoryIDs.remove(id) }
            else { selectedCategoryIDs.insert(id) }
        } else {
            includeUncategorized.toggle()
        }
    }

    private func deleteSelectedSubscription() {
        guard let subscriptionToDelete, !isDeletingSubscription else { return }
        isDeletingSubscription = true
        self.subscriptionToDelete = nil
        Task {
            do { try await model.deleteSubscription(subscriptionToDelete) }
            catch { model.errorMessage = "削除できませんでした" }
            isDeletingSubscription = false
        }
    }
}

private struct SubscriptionRow: View {
    @EnvironmentObject private var model: AppModel
    let subscription: Subscription

    var body: some View {
        HStack(spacing: 14) {
            Text(String(subscription.name.prefix(1)))
                .font(.title3.weight(.semibold))
                .foregroundStyle(SSMStyle.categoryContentColor(hex: categoryColor))
                .frame(width: 50, height: 50)
                .background(Color(hex: categoryColor), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(subscription.name)
                    .font(.headline)
                    .foregroundStyle(cardContentColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if let categoryName { Text(categoryName) }
                    if subscription.status == .inactive { Text("無効") }
                }
                .font(.subheadline)
                .foregroundStyle(cardContentColor.opacity(0.66))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(displayAmount)/\(subscription.cycle == .monthly ? "月" : "年")")
                .font(.headline.monospacedDigit())
                .foregroundStyle(cardContentColor)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackgroundColor, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var category: SubscriptionCore.Category? {
        guard let id = subscription.categoryID else { return nil }
        return model.categories.first { $0.id == id }
    }

    private var categoryName: String? { category?.name }
    private var categoryColor: String { category?.color ?? "#78909C" }
    private var cardBackgroundColor: Color {
        SSMStyle.subscriptionCardBackgroundHex(categoryColor: category?.color).map(Color.init(hex:)) ?? SSMStyle.surfaceContainerLow
    }
    private var cardContentColor: Color {
        SSMStyle.subscriptionCardBackgroundHex(categoryColor: category?.color)
            .map { SSMStyle.categoryContentColor(hex: $0) } ?? SSMStyle.ink
    }

    private var displayAmount: String {
        do {
            let yen = subscription.cycle == .monthly
                ? try subscription.monthlyYen(exchangeRate: model.exchangeRate)
                : try subscription.annualYen(exchangeRate: model.exchangeRate)
            return "\(yen.formatted(.number.grouping(.automatic)))円"
        } catch {
            return "—"
        }
    }
}

private struct NewSubscriptionSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var cycle: BillingCycle = .monthly
    @State private var currency: Currency = .jpy
    @State private var categoryID: UUID?
    @State private var isActive = true
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showingNewCategory = false
    @State private var showingPresetPicker = false
    @State private var pendingPresetCategoryName: String?
    @State private var switchedFromUSDToJPY = false
    @State private var originalCategoryName: String?
    @FocusState private var focusedField: SubscriptionField?
    private enum SubscriptionField: Hashable { case name, amount }
    private let existing: Subscription?

    init(existing: Subscription? = nil) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _amount = State(initialValue: existing?.amount.inputString ?? "")
        _cycle = State(initialValue: existing?.cycle ?? .monthly)
        _currency = State(initialValue: existing?.amount.currency ?? .jpy)
        _categoryID = State(initialValue: existing?.categoryID)
        _isActive = State(initialValue: existing?.status != .inactive)
    }

    var body: some View {
        let navigation = NavigationStack {
            Form {
                subscriptionSection
                if existingWasRemoved {
                    Text("対象の登録が見つかりません")
                        .foregroundStyle(.red)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .navigationTitle(existing == nil ? "サブスクを追加" : "登録内容を編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if !existingWasRemoved {
                        Button(isSaving ? "保存中…" : "保存", action: save)
                            .disabled(!canSave || isSaving)
                            .accessibilityIdentifier("e2e_save_subscription")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完了") { focusedField = nil }
                        .accessibilityIdentifier("e2e_done_editing")
                }
            }
        }
        let presented = navigation
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        let currencyObserved = presented.onChange(of: currency) { oldValue, newValue in
            switchedFromUSDToJPY = oldValue == .usd && newValue == .jpy
        }
        let categoriesObserved = currencyObserved.onChange(of: model.categories) { _, categories in
            if let pendingPresetCategoryName,
               let category = categories.first(where: { $0.name == pendingPresetCategoryName }) {
                categoryID = category.id
                self.pendingPresetCategoryName = nil
            }
        }
        let nameObserved = categoriesObserved.onChange(of: name) { _, newName in
            #if E2E_TESTING
            if newName == "更新後", let existing { model.removeEditingSubscriptionForE2E(id: existing.id) }
            #endif
        }
        let categorySheet = nameObserved.sheet(isPresented: $showingNewCategory) {
            NewCategorySheet { category in categoryID = category.id }
        }
        return categorySheet.sheet(isPresented: $showingPresetPicker) { presetPicker }
            .onAppear {
                if let categoryID {
                    originalCategoryName = model.categories.first(where: { $0.id == categoryID })?.name
                    #if E2E_TESTING
                    model.removeSelectedCategoryForE2E(id: categoryID)
                    #endif
                }
            }
    }

    private var subscriptionSection: some View {
        Section("サブスクリプション") {
            if existing == nil {
                Button {
                    showingPresetPicker = true
                } label: {
                    Label("プリセットから選択", systemImage: "square.grid.2x2")
                }
                .accessibilityIdentifier("e2e_preset_picker")
            }
            TextField("サービス名", text: $name)
                .textInputAutocapitalization(.never)
                .focused($focusedField, equals: .name)
                .accessibilityIdentifier("e2e_service_name")
            Picker("通貨", selection: $currency) {
                Text("日本円（JPY）").tag(Currency.jpy)
                Text("米ドル（USD）").tag(Currency.usd)
            }
            Picker("請求サイクル", selection: $cycle) {
                Text("月額").tag(BillingCycle.monthly)
                Text("年額").tag(BillingCycle.annual)
            }
            HStack {
                Text(currency == .jpy ? "課金額（円）" : "課金額（USD）")
                Spacer()
                TextField(currency == .jpy ? "0" : "0.00", text: $amount)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(currency == .jpy ? .numberPad : .decimalPad)
                    .focused($focusedField, equals: .amount)
                    .accessibilityIdentifier("e2e_amount")
            }
            if let amountValidationMessage {
                Text(amountValidationMessage)
                    .foregroundStyle(.red)
                    .accessibilityAddTraits(.isStaticText)
            }
            Menu {
                Button {
                    showingNewCategory = true
                } label: {
                    Label("新規作成", systemImage: "plus")
                }
                Divider()
                Button {
                    categoryID = nil
                } label: {
                    HStack {
                        Text("カテゴリなし")
                        if categoryID == nil { Image(systemName: "checkmark") }
                    }
                }
                ForEach(model.categories) { category in
                    Button {
                        categoryID = category.id
                    } label: {
                        HStack {
                            Label(category.name, systemImage: "circle.fill")
                                .tint(Color(hex: category.color))
                            if categoryID == category.id { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                HStack {
                    Text("カテゴリ")
                        .foregroundStyle(SSMStyle.ink)
                    Spacer()
                    if let selectedCategory = model.categories.first(where: { $0.id == categoryID }) {
                        Circle()
                            .fill(Color(hex: selectedCategory.color))
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        Text(selectedCategory.name)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(categoryID == nil ? "カテゴリなし" : (originalCategoryName ?? "カテゴリなし"))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("e2e_category_picker")
            .disabled(model.categoryLoadError != nil)
            if model.categoryLoadError != nil { CategoryLoadFailureView() }
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ステータス").foregroundStyle(SSMStyle.ink)
                    Text(isActive ? "現在有効" : "現在無効")
                        .font(.subheadline)
                        .foregroundStyle(isActive ? SSMStyle.primary : Color(uiColor: .secondaryLabel))
                }
                Spacer()
                Toggle("ステータス", isOn: $isActive)
                    .labelsHidden()
                    .accessibilityIdentifier("e2e_status_toggle")
            }
        }
    }

    private var presetPicker: some View {
        PresetPickerSheet(presets: model.presets, categories: model.categories) { selection in
            name = selection.name
            amount = selection.amount.inputString
            cycle = selection.cycle
            currency = selection.amount.currency
            categoryID = model.categories.first(where: { $0.name == selection.categoryName })?.id
            pendingPresetCategoryName = categoryID == nil ? selection.categoryName : nil
        }
    }

    private var amountValidationMessage: String? {
        guard !amount.isEmpty else { return nil }
        do {
            _ = try SubscriptionAmount.parse(amount, currency: currency)
            return nil
        } catch DomainValidationError.amountTooLarge {
            return "金額が上限を超えています"
        } catch {
            if currency == .jpy {
                return switchedFromUSDToJPY
                    ? "金額は整数で入力してください"
                    : "金額は円単位の整数で入力してください"
            }
            return "金額の形式が正しくありません"
        }
    }

    private var canSave: Bool {
        guard let validName = try? ValidatedName(name).value,
              let validAmount = try? SubscriptionAmount.parse(amount, currency: currency),
              categoryID == nil || model.categories.contains(where: { $0.id == categoryID }) else { return false }
        guard let existing else { return true }
        guard !existingWasRemoved else { return false }
        return existing.name != validName || existing.cycle != cycle || existing.amount != validAmount
            || existing.categoryID != categoryID || existing.status != (isActive ? .active : .inactive)
    }

    private var existingWasRemoved: Bool {
        guard let existing else { return false }
        return !model.subscriptions.contains(where: { $0.id == existing.id })
    }

    private func save() {
        do {
            let validatedName = try ValidatedName(name).value
            let validatedAmount = try SubscriptionAmount.parse(amount, currency: currency)
            let subscription = Subscription(
                name: validatedName,
                cycle: cycle,
                amount: validatedAmount,
                categoryID: categoryID,
                status: isActive ? .active : .inactive
            )
            let saved = existing.map { Subscription(id: $0.id, name: subscription.name, cycle: subscription.cycle, amount: subscription.amount, categoryID: subscription.categoryID, status: subscription.status) } ?? subscription
            Task {
                isSaving = true
                defer { isSaving = false }
                do { try await model.saveSubscription(saved, editingExisting: existing != nil); dismiss() }
                catch { errorMessage = error is SubscriptionEditConflict ? error.localizedDescription : "保存できませんでした" }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct PresetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let presets: [Preset]
    let categories: [SubscriptionCore.Category]
    let onSelect: (PresetSelection) -> Void

    @State private var searchText = ""
    @State private var selectedCategory = "すべて"
    @State private var pendingCycleChoice: Preset?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if presets.isEmpty {
                    ContentUnavailableView(
                        "プリセットはありません",
                        systemImage: "square.grid.2x2",
                        description: Text("プリセットを取得すると、サービス名やプラン名から選べます。")
                    )
                } else if filteredPresets.isEmpty {
                    ContentUnavailableView("該当するプリセットはありません", systemImage: "magnifyingglass", description: Text("検索語やカテゴリを変更してください。"))
                } else {
                    List {
                        Section {
                            Picker("カテゴリ", selection: $selectedCategory) {
                                Text("すべて").tag("すべて")
                                ForEach(categoryNames, id: \.self) { name in Text(name).tag(name) }
                            }
                        }
                        Section("プリセット") {
                            ForEach(filteredPresets) { preset in
                                Button { choose(preset) } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(preset.serviceName)
                                            .font(.headline)
                                            .foregroundStyle(SSMStyle.ink)
                                        if !preset.planName.isEmpty {
                                            Text(preset.planName)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        HStack {
                                            Text(preset.category)
                                            Spacer()
                                            Text(priceDescription(preset))
                                                .font(.caption.monospacedDigit())
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint(preset.requiresBillingCycleChoice ? "請求サイクルを選択します" : "プリセットの内容を登録フォームへ反映します")
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("プリセットを選択")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "サービス・プラン・カテゴリ")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
            .confirmationDialog(
                "請求サイクルを選択",
                isPresented: Binding(get: { pendingCycleChoice != nil }, set: { if !$0 { pendingCycleChoice = nil } }),
                titleVisibility: .visible
            ) {
                if let preset = pendingCycleChoice {
                    if preset.monthlyPrice != nil { Button("月額") { apply(preset, cycle: .monthly) } }
                    if preset.annualPrice != nil { Button("年額") { apply(preset, cycle: .annual) } }
                }
                Button("キャンセル", role: .cancel) { pendingCycleChoice = nil }
            }
            .alert("プリセット", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("閉じる", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var categoryNames: [String] { Array(Set(presets.map(\.category))).sorted() }

    private var filteredPresets: [Preset] {
        presets.filter { preset in
            let matchesCategory = selectedCategory == "すべて" || preset.category == selectedCategory
            let matchesSearch = searchText.isEmpty || [preset.serviceName, preset.planName, preset.category]
                .contains(where: { $0.localizedCaseInsensitiveContains(searchText) })
            return matchesCategory && matchesSearch
        }
    }

    private func priceDescription(_ preset: Preset) -> String {
        [
            preset.monthlyPrice.map { "月額 \($0.inputString) \($0.currency == .jpy ? "円" : "USD")" },
            preset.annualPrice.map { "年額 \($0.inputString) \($0.currency == .jpy ? "円" : "USD")" }
        ].compactMap { $0 }.joined(separator: "・")
    }

    private func choose(_ preset: Preset) {
        if preset.requiresBillingCycleChoice { pendingCycleChoice = preset }
        else { apply(preset, cycle: nil) }
    }

    private func apply(_ preset: Preset, cycle: BillingCycle?) {
        do {
            onSelect(try preset.selection(for: cycle))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        pendingCycleChoice = nil
    }
}

private struct SubscriptionSwipeRow<Content: View>: View {
    private let actionWidth: CGFloat = 116
    private let onSelect: () -> Void
    private let onDelete: () -> Void
    private let content: Content

    @State private var rowWidth: CGFloat = 0
    @State private var revealedOffset: CGFloat = 0
    @GestureState private var dragTranslation: CGFloat = 0

    init(
        onSelect: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.onSelect = onSelect
        self.onDelete = onDelete
        self.content = content()
    }

    private var currentOffset: CGFloat {
        min(max(0, revealedOffset + dragTranslation), max(actionWidth, rowWidth - 24))
    }

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if currentOffset > 12 {
                    Button {
                        revealedOffset = 0
                        onDelete()
                    } label: {
                        Label("削除", systemImage: "trash")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(SSMStyle.warning)
                            .frame(width: actionWidth)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(SSMStyle.surface)

            content
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .accessibilityAddTraits(.isButton)
            .offset(x: currentOffset)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { rowWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { _, width in rowWidth = width }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .updating($dragTranslation) { value, state, _ in
                    let horizontal = value.translation.width
                    guard horizontal > 0, horizontal > abs(value.translation.height) * 1.2 else { return }
                    state = horizontal
                }
                .onEnded { value in
                    let horizontal = value.translation.width
                    guard horizontal > 0, horizontal > abs(value.translation.height) * 1.2 else {
                        if horizontal < -24 { revealedOffset = 0 }
                        return
                    }

                    if horizontal >= max(180, rowWidth * 0.55) {
                        revealedOffset = 0
                        onDelete()
                    } else if revealedOffset + horizontal >= actionWidth * 0.65 {
                        revealedOffset = actionWidth
                    } else {
                        revealedOffset = 0
                    }
                }
        )
        .animation(.easeOut(duration: 0.18), value: revealedOffset)
    }
}

private struct SummaryView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var period: SummaryPeriod
    @State private var showingNewSubscription = false
    @Binding var path: [SummaryCategory]
    @Binding var isOtherSelected: Bool
    @State private var e2eIsLoading = false

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                summaryHeader
                    .padding(.horizontal, 18)
                    .padding(.top, 8)

                Group {
                    if e2eIsLoading {
                        ProgressView("読み込み中")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if model.subscriptions.isEmpty {
                        ScrollView {
                            VStack(spacing: 20) {
                                Text("サブスクリプションはありません")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(SSMStyle.ink)
                                Button("サブスクリプションを追加") { showingNewSubscription = true }
                                    .buttonStyle(.borderedProminent)
                            }
                            .frame(maxWidth: .infinity, minHeight: 300)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .sharedRefreshable(enabled: model.sharingWorkspaceID != nil) {
                            await model.refreshSharedData()
                        }
                    } else if let snapshot {
                        ScrollView {
                            VStack(spacing: 18) {
                                SummaryDonutChart(
                                    segments: rootChartSegments(snapshot),
                                    selectedSegmentID: isOtherSelected ? "other" : nil,
                                    centerTitle: isOtherSelected ? "その他" : nil,
                                    centerAmount: formattedAmount(isOtherSelected ? otherTotal(snapshot) : snapshot.totalYen, period: period),
                                    centerAccessibilityLabel: "\(period.title)合計、\(formattedAmount(isOtherSelected ? otherTotal(snapshot) : snapshot.totalYen, period: period))",
                                    centerActionHint: "タップで月/年を切り替え",
                                    onCenterTap: togglePeriod,
                                    onSegmentTap: { segment in
                                        if segment.id == "other" {
                                            isOtherSelected.toggle()
                                        } else if let category = snapshot.categories.first(where: { $0.id == segment.id }) {
                                            isOtherSelected = false
                                            path.append(category)
                                        }
                                    }
                                )
                                Button("タップで月/年を切り替え", action: togglePeriod)
                                    .font(.subheadline)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .accessibilityIdentifier("e2e_toggle_summary_period")
                                if snapshot.exceedsDisplayLimit {
                                    Text("合計が表示上限を超えています")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                VStack(spacing: 8) {
                                    ForEach(snapshot.categories) { row in
                                        NavigationLink(value: row) {
                                            HStack(spacing: 12) {
                                                Circle().fill(categoryColor(row)).frame(width: 14, height: 14).accessibilityHidden(true)
                                                Text(row.name).font(.body).foregroundStyle(SSMStyle.ink)
                                                Spacer(minLength: 8)
                                                Text("\(row.amountYen.formatted(.number.grouping(.automatic)))円/\(period == .monthly ? "月" : "年")")
                                                    .font(.headline.monospacedDigit()).foregroundStyle(SSMStyle.ink)
                                            }
                                            .padding(.horizontal, 16).padding(.vertical, 17)
                                            .background(isOtherSelected && otherCategoryIDs(snapshot).contains(row.id) ? SSMStyle.selectedTab : SSMStyle.surface, in: RoundedRectangle(cornerRadius: 18))
                                            .overlay {
                                                if isOtherSelected && otherCategoryIDs(snapshot).contains(row.id) {
                                                    RoundedRectangle(cornerRadius: 18).stroke(SSMStyle.primary, lineWidth: 2)
                                                }
                                            }
                                            .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.horizontal, 18)
                            .padding(.top, 8)
                            .padding(.bottom, 96)
                        }
                        .sharedRefreshable(enabled: model.sharingWorkspaceID != nil) {
                            await model.refreshSharedData()
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Button { showingNewSubscription = true } label: {
                                Image(systemName: "plus")
                                    .font(.title2.weight(.medium))
                                    .foregroundStyle(SSMStyle.onPrimaryContainer)
                                    .frame(width: 60, height: 60)
                                    .background(SSMStyle.primaryContainer, in: Circle())
                                    .shadow(color: .black.opacity(0.16), radius: 6, y: 3)
                            }
                            .accessibilityLabel("サブスクリプションを追加")
                            .disabled(model.subscriptions.count >= 1_000)
                            .padding(.trailing, 20)
                            .padding(.bottom, 20)
                        }
                    } else {
                        ScrollView {
                            ContentUnavailableView("集計を計算できません", systemImage: "exclamationmark.triangle", description: Text("保存データを確認して再試行してください。"))
                                .frame(maxWidth: .infinity, minHeight: 300)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .sharedRefreshable(enabled: model.sharingWorkspaceID != nil) {
                            await model.refreshSharedData()
                        }
                    }
                }
            }
            .background(SSMStyle.background)
            .overlay {
                if model.isRefreshingSharedData {
                    ProgressView("読み込み中")
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                model.reload()
                reconcileSummaryPath()
                #if E2E_TESTING
                if model.e2eScenarioID == "00121" {
                    e2eIsLoading = true
                    Task {
                        try? await Task.sleep(for: .seconds(8))
                        e2eIsLoading = false
                    }
                }
                #endif
            }
            .onChange(of: model.subscriptions) { _, _ in reconcileSummaryPath() }
            .onChange(of: model.categories) { _, _ in reconcileSummaryPath() }
            .sheet(isPresented: $showingNewSubscription) { NewSubscriptionSheet() }
            .navigationDestination(for: SummaryCategory.self) { row in
                SummaryCategoryDetailView(row: row, period: $period)
            }
        }
    }

    private var summaryHeader: some View {
        HStack {
            Text("サマリー").font(.largeTitle.bold()).foregroundStyle(SSMStyle.ink)
            Spacer()
            SharedRefreshButton()
        }
    }

    private var snapshot: SummarySnapshot? {
        try? SummaryCalculator.calculate(
            subscriptions: model.subscriptions,
            categories: model.categories,
            period: period,
            exchangeRate: model.exchangeRate
        )
    }

    private func togglePeriod() {
        period = period == .monthly ? .annual : .monthly
    }

    private func reconcileSummaryPath() {
        guard let selected = path.last else { return }
        guard let current = snapshot?.categories.first(where: { $0.id == selected.id }) else {
            path.removeAll()
            return
        }
        if current != selected {
            path = [current]
        }
    }

    private func rootChartSegments(_ snapshot: SummarySnapshot) -> [SummaryDonutSegment] {
        snapshot.chartCategories.map { row in
            SummaryDonutSegment(
                id: row.id,
                title: row.name,
                amountYen: row.amountYen,
                color: chartColor(row),
                accessibilityLabel: "\(row.name)、\(formattedAmount(row.amountYen, period: period))、カテゴリ詳細を表示"
            )
        }
    }

    private func otherTotal(_ snapshot: SummarySnapshot) -> Decimal {
        snapshot.chartCategories.first(where: { $0.id == "other" })?.amountYen ?? .zero
    }

    private func otherCategoryIDs(_ snapshot: SummarySnapshot) -> Set<String> {
        guard let subscriptionIDs = snapshot.chartCategories.first(where: { $0.id == "other" })?.subscriptionIDs else { return [] }
        return Set(subscriptionIDs.compactMap { subscriptionID in
            guard let subscription = model.subscriptions.first(where: { $0.id == subscriptionID }) else { return nil }
            return subscription.categoryID?.uuidString ?? "uncategorized"
        })
    }

    private func formattedAmount(_ amount: Decimal, period: SummaryPeriod) -> String {
        let cap = Decimal(1_000_000_000_000)
        let text = min(amount, cap).formatted(.number.grouping(.automatic))
        let suffix = period == .monthly ? "/月" : "/年"
        return "\(text)円\(amount > cap ? "以上" : "")\(suffix)"
    }

    private func chartColor(_ row: SummaryCategory) -> Color {
        guard let categoryID = row.categoryID,
              let category = model.categories.first(where: { $0.id == categoryID }) else {
            return Color(hex: "#78909C")
        }
        return Color(hex: category.color)
    }

    private func categoryColor(_ row: SummaryCategory) -> Color {
        guard let categoryID = row.categoryID,
              let category = model.categories.first(where: { $0.id == categoryID }) else {
            return Color(hex: "#78909C")
        }
        return Color(hex: category.color)
    }
}

private struct SummaryCategoryDetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let row: SummaryCategory
    @Binding var period: SummaryPeriod
    @State private var selectedItemID: String?
    private let otherID = "other"

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                HStack(spacing: 8) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("サマリーに戻る")
                    Text(row.name)
                        .font(.title2.bold())
                        .foregroundStyle(SSMStyle.ink)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                SummaryDonutChart(
                    segments: chartSegments,
                    selectedSegmentID: chartSelectedItemID,
                    centerTitle: selectedCenterTitle,
                    centerAmount: formattedAmount(centerAmount, period: period),
                    centerAccessibilityLabel: centerAccessibilityLabel,
                    centerActionHint: "タップで月/年を切り替え",
                    onCenterTap: togglePeriod,
                    onSegmentTap: toggleSelection
                )
                Text("タップで月/年を切り替え")
                    .font(.subheadline)
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                VStack(spacing: 8) {
                    ForEach(items) { item in
                        let selectionKey = selectionKey(for: item)
                        Button {
                            selectedItemID = selectedItemID == selectionKey ? nil : selectionKey
                        } label: {
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(selectedCategoryColor)
                                    .frame(width: 14, height: 14)
                                    .accessibilityHidden(true)
                                Text(item.subscription.name)
                                    .font(.body)
                                    .foregroundStyle(SSMStyle.ink)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                Text(formattedAmount(item.amountYen, period: period))
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(SSMStyle.ink)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selectedItemID == selectionKey ? SSMStyle.selectedTab : SSMStyle.surface, in: RoundedRectangle(cornerRadius: 18))
                            .overlay {
                                if selectedItemID == selectionKey {
                                    RoundedRectangle(cornerRadius: 18).stroke(SSMStyle.primary, lineWidth: 2)
                                }
                            }
                            .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(item.subscription.name)、\(formattedAmount(item.amountYen, period: period))")
                        .accessibilityValue(selectedItemID == selectionKey ? "選択中" : "未選択")
                        .accessibilityIdentifier("e2e_summary_item_\(selectedItemID == selectionKey ? "selected" : "unselected")_\(item.subscription.name)")
                        .accessibilityHint(selectedItemID == selectionKey ? "タップすると選択を解除します" : "タップすると内訳を選択します")
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(SSMStyle.background)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: period) { _, _ in
            if let selectedID = selectedItemID, selectedID != otherID,
               otherSubscriptionIDs.contains(where: { $0.uuidString == selectedID }) {
                selectedItemID = otherID
            } else if selectedItemID == otherID && chartSegments.first(where: { $0.id == otherID }) == nil {
                selectedItemID = nil
            }
        }
        .onChange(of: items.map(\.id)) { _, itemIDs in
            if let selectedID = selectedItemID, selectedID != otherID,
               !itemIDs.contains(where: { $0.uuidString == selectedID }) {
                selectedItemID = nil
            }
        }
        .onDisappear { selectedItemID = nil }
    }

    private var items: [SummaryDetailSubscription] {
        model.subscriptions
            .filter { row.subscriptionIDs.contains($0.id) && $0.status == .active }
            .map { subscription in
                let amount = (try? (period == .monthly
                    ? subscription.monthlyYen(exchangeRate: model.exchangeRate)
                    : subscription.annualYen(exchangeRate: model.exchangeRate))) ?? .zero
                return SummaryDetailSubscription(subscription: subscription, amountYen: amount)
            }
            .sorted {
                if $0.amountYen != $1.amountYen { return $0.amountYen > $1.amountYen }
                let comparison = $0.subscription.name.localizedCaseInsensitiveCompare($1.subscription.name)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                return $0.subscription.id.uuidString < $1.subscription.id.uuidString
            }
    }

    private var positiveItems: [SummaryDetailSubscription] { items.filter { $0.amountYen > 0 } }

    private var otherItems: [SummaryDetailSubscription] { Array(positiveItems.dropFirst(7)) }

    private var otherSubscriptionIDs: Set<UUID> { Set(otherItems.map { $0.subscription.id }) }

    private var chartSegments: [SummaryDonutSegment] {
        let individual = positiveItems.prefix(7).map { item in
            SummaryDonutSegment(
                id: item.subscription.id.uuidString,
                title: item.subscription.name,
                amountYen: item.amountYen,
                color: selectedCategoryColor,
                accessibilityLabel: "\(item.subscription.name)、\(formattedAmount(item.amountYen, period: period))"
            )
        }
        guard !otherItems.isEmpty else { return Array(individual) }
        let amount = otherItems.reduce(Decimal.zero) { $0 + $1.amountYen }
        return Array(individual) + [SummaryDonutSegment(
            id: otherID,
            title: "その他",
            amountYen: amount,
            color: Color(uiColor: .tertiaryLabel),
            accessibilityLabel: "その他、\(formattedAmount(amount, period: period))"
        )]
    }

    private var chartSelectedItemID: String? {
        guard let selectedItemID else { return nil }
        if selectedItemID == otherID { return otherID }
        return chartSegments.contains(where: { $0.id == selectedItemID }) ? selectedItemID : nil
    }

    private var selectedCenterTitle: String? {
        if selectedItemID == otherID { return "その他" }
        guard let selectedItemID else { return nil }
        return items.first(where: { $0.subscription.id.uuidString == selectedItemID })?.subscription.name
    }

    private var centerAmount: Decimal {
        if selectedItemID == otherID {
            return chartSegments.first(where: { $0.id == otherID })?.amountYen ?? row.amountYen
        }
        if let selectedItemID,
           let item = items.first(where: { $0.subscription.id.uuidString == selectedItemID }) {
            return item.amountYen
        }
        return row.amountYen
    }

    private var centerAccessibilityLabel: String {
        "\(selectedCenterTitle ?? row.name)、\(formattedAmount(centerAmount, period: period))"
    }

    private var selectedCategoryColor: Color {
        guard let categoryID = row.categoryID,
              let category = model.categories.first(where: { $0.id == categoryID }) else {
            return Color(hex: "#78909C")
        }
        return Color(hex: category.color)
    }

    private func selectionKey(for item: SummaryDetailSubscription) -> String {
        otherSubscriptionIDs.contains(item.subscription.id) ? otherID : item.subscription.id.uuidString
    }

    private func toggleSelection(_ segment: SummaryDonutSegment) {
        selectedItemID = selectedItemID == segment.id ? nil : segment.id
    }

    private func togglePeriod() {
        period = period == .monthly ? .annual : .monthly
    }

    private func formattedAmount(_ amount: Decimal, period: SummaryPeriod) -> String {
        let cap = Decimal(1_000_000_000_000)
        let text = min(amount, cap).formatted(.number.grouping(.automatic))
        let suffix = period == .monthly ? "/月" : "/年"
        return "\(text)円\(amount > cap ? "以上" : "")\(suffix)"
    }
}

private struct SummaryDetailSubscription: Identifiable {
    let subscription: Subscription
    let amountYen: Decimal

    var id: UUID { subscription.id }
}

private struct SummaryDonutSegment: Identifiable {
    let id: String
    let title: String
    let amountYen: Decimal
    let color: Color
    let accessibilityLabel: String
}

private struct SummaryDonutRange: Identifiable {
    let segment: SummaryDonutSegment
    let startDegrees: Double
    let endDegrees: Double

    var id: String { segment.id }
}

private struct DonutSegmentShape: Shape {
    let startDegrees: Double
    let endDegrees: Double
    let innerRadiusFraction: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let innerRadius = radius * innerRadiusFraction
        let start = Angle.degrees(startDegrees)
        let end = Angle.degrees(endDegrees)
        func point(_ radius: CGFloat, _ angle: Angle) -> CGPoint {
            CGPoint(
                x: center.x + cos(angle.radians) * radius,
                y: center.y + sin(angle.radians) * radius
            )
        }

        var path = Path()
        path.move(to: point(radius, start))
        path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        path.addLine(to: point(innerRadius, end))
        path.addArc(center: center, radius: innerRadius, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

private struct SummaryDonutChart: View {
    let segments: [SummaryDonutSegment]
    let selectedSegmentID: String?
    let centerTitle: String?
    let centerAmount: String
    let centerAccessibilityLabel: String
    let centerActionHint: String
    let onCenterTap: () -> Void
    let onSegmentTap: (SummaryDonutSegment) -> Void
    private let diameter: CGFloat = 260
    private let innerRadiusFraction: CGFloat = 0.58

    var body: some View {
        ZStack {
            if ranges.isEmpty {
                Circle()
                    .stroke(Color(uiColor: .secondaryLabel).opacity(0.22), lineWidth: diameter * (1 - innerRadiusFraction))
                    .frame(width: diameter, height: diameter)
            }

            ForEach(ranges) { range in
                let sweep = range.endDegrees - range.startDegrees
                let separatorAngle = 2 / (diameter / 2 * (1 + innerRadiusFraction) / 2) * 180 / .pi
                let inset = sweep > separatorAngle ? separatorAngle / 2 : 0
                let shape = DonutSegmentShape(
                    startDegrees: range.startDegrees + inset,
                    endDegrees: range.endDegrees - inset,
                    innerRadiusFraction: innerRadiusFraction
                )
                let alpha = selectedSegmentID == nil || selectedSegmentID == range.segment.id ? 1.0 : 0.28
                shape
                    .fill(range.segment.color.opacity(alpha))
                    .frame(width: diameter, height: diameter)
                    .accessibilityHidden(true)
            }

            if !ranges.isEmpty {
                Rectangle()
                    .fill(Color.black.opacity(0.001))
                    .frame(width: diameter, height: diameter)
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { value in
                        guard let segment = tappedSegment(at: value.location) else { return }
                        onSegmentTap(segment)
                    }, including: .all)
                    .accessibilityHidden(true)
            }

            Button(action: onCenterTap) {
                VStack(spacing: 3) {
                    if let centerTitle {
                        Text(centerTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.75)
                    }
                    Text(centerAmount)
                        .font(.title2.weight(.bold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                }
                .foregroundStyle(SSMStyle.ink)
                .padding(4)
                .frame(width: diameter * innerRadiusFraction, height: diameter * innerRadiusFraction)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(centerAccessibilityLabel)
            .accessibilityHint(centerActionHint)
        }
        .frame(width: diameter, height: diameter)
        .frame(maxWidth: .infinity)
        .accessibilityRepresentation {
            VStack {
                Button(centerAccessibilityLabel, action: onCenterTap)
                    .accessibilityHint(centerActionHint)
                ForEach(ranges) { range in
                    Button(range.segment.accessibilityLabel) { onSegmentTap(range.segment) }
                        .accessibilityValue(selectedSegmentID == range.segment.id ? "選択中" : "未選択")
                }
            }
        }
    }

    private func tappedSegment(at location: CGPoint) -> SummaryDonutSegment? {
        let center = CGPoint(x: diameter / 2, y: diameter / 2)
        let dx = location.x - center.x
        let dy = location.y - center.y
        let radiusFraction = hypot(dx, dy) / (diameter / 2)
        guard radiusFraction >= innerRadiusFraction, radiusFraction <= 1 else { return nil }
        let angleFromTop = (atan2(dy, dx) * 180 / .pi + 90 + 360).truncatingRemainder(dividingBy: 360)
        return ranges.first { range in
            let start = range.startDegrees + 90
            let end = range.endDegrees + 90
            return angleFromTop >= start && angleFromTop < end
        }?.segment
    }

    private var ranges: [SummaryDonutRange] {
        let positiveSegments = segments.filter { $0.amountYen > 0 }
        let total = positiveSegments.reduce(Decimal.zero) { $0 + $1.amountYen }
        guard total > 0 else { return [] }
        let totalAmount = NSDecimalNumber(decimal: total).doubleValue
        var startDegrees = -90.0
        return positiveSegments.map { segment in
            let sweep = NSDecimalNumber(decimal: segment.amountYen).doubleValue / totalAmount * 360
            defer { startDegrees += sweep }
            return SummaryDonutRange(segment: segment, startDegrees: startDegrees, endDegrees: startDegrees + sweep)
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var rate = "160"
    @State private var confirmationMessage: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("1 USDあたり")
                        Spacer()
                        TextField("円", text: $rate)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 110)
                            .accessibilityIdentifier("e2e_rate")
                        if !rate.isEmpty {
                            Button {
                                rate = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("換算レートを消去")
                            .accessibilityIdentifier("e2e_clear_rate")
                        }
                        Text("円")
                    }
                    Button(isSaving ? "保存中…" : "保存") { saveRate() }
                        .disabled(rate == String(model.exchangeRate) || isSaving)
                } header: {
                    Text("為替設定")
                        .foregroundStyle(SSMStyle.primary)
                }
                Section {
                    if let termsURL { Link("利用規約", destination: termsURL) }
                    if let privacyURL { Link("プライバシーポリシー", destination: privacyURL) }
                    NavigationLink {
                        LicenseListView()
                            .navigationTitle("オープンソースライセンス")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Text("オープンソースライセンス")
                            .foregroundStyle(SSMStyle.primary)
                    }
                }
            }
            .navigationTitle("設定")
            .onAppear {
                model.reload()
                rate = String(model.exchangeRate)
            }
            .alert("設定", isPresented: Binding(get: { confirmationMessage != nil }, set: { if !$0 { confirmationMessage = nil } })) {
                Button("閉じる", role: .cancel) { confirmationMessage = nil }
            } message: {
                Text(confirmationMessage ?? "")
            }
        }
    }

    private var termsURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "TERMS_URL") as? String).flatMap { URL(string: $0) }
    }

    private var privacyURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "PRIVACY_URL") as? String).flatMap { URL(string: $0) }
    }

    private func saveRate() {
        guard let value = Int64(rate), value > 0 else {
            confirmationMessage = "換算レートは1以上の整数を入力してください"
            return
        }
        isSaving = true
        Task {
            defer { isSaving = false }
            #if E2E_TESTING
            if model.e2eScenarioID == "00096" { try? await Task.sleep(for: .seconds(2)) }
            #endif
            do {
                try model.updateExchangeRate(value)
                rate = String(model.exchangeRate)
                confirmationMessage = "保存しました。"
            } catch {
                confirmationMessage = error.localizedDescription
            }
        }
    }
}

private struct CategoryListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingAdd = false
    @State private var categoryToDelete: SubscriptionCore.Category?
    @State private var categoryToEdit: SubscriptionCore.Category?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.categories) { category in
                    Button {
                        categoryToEdit = category
                    } label: {
                        HStack(spacing: 12) {
                            Circle().fill(Color(hex: category.color)).frame(width: 18, height: 18)
                            Text(category.name)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("e2e_category_row_\(category.name)")
                    .swipeActions {
                        Button("削除", systemImage: "trash", role: .destructive) { categoryToDelete = category }
                    }
                }
            }
            .navigationTitle("カテゴリ")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Label("追加", systemImage: "plus") }
                        .disabled(model.categories.count >= 100)
                }
            }
            .sheet(isPresented: $showingAdd) { NewCategorySheet() }
            .sheet(item: $categoryToEdit) { NewCategorySheet(existing: $0) }
            .confirmationDialog(
                "「\(categoryToDelete?.name ?? "")」を削除しますか？",
                isPresented: Binding(get: { categoryToDelete != nil }, set: { if !$0 { categoryToDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) { deleteSelectedCategory() }
                Button("キャンセル", role: .cancel) { categoryToDelete = nil }
            } message: {
                Text("このカテゴリを使っている登録はカテゴリなしになります。")
            }
            .alert("エラー", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("閉じる", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .onAppear {
                model.reload()
                #if E2E_TESTING
                openConflictScenarioIfNeeded()
                #endif
            }
            #if E2E_TESTING
            .onChange(of: model.e2eScenarioID) { _, id in
                if ["00029", "00030"].contains(id) { openConflictScenarioIfNeeded() }
            }
            #endif
        }
    }

    #if E2E_TESTING
    private func openConflictScenarioIfNeeded() {
        guard ["00029", "00030"].contains(model.e2eScenarioID) else { return }
        categoryToEdit = model.categories.first(where: { $0.name == "動画配信" })
    }
    #endif

    private func deleteSelectedCategory() {
        guard let categoryToDelete else { return }
        Task {
            do { try await model.deleteCategory(categoryToDelete) }
            catch { model.errorMessage = error.localizedDescription }
        }
        self.categoryToDelete = nil
    }
}

private struct NewCategorySheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = SubscriptionCore.Category.colors[0]
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var latestCategory: SubscriptionCore.Category?
    @State private var showingLatestCategory = false
    @State private var wasDeleted = false
    @State private var editingOriginal: SubscriptionCore.Category?
    @FocusState private var isNameFocused: Bool
    private let existing: SubscriptionCore.Category?
    private let onCreated: ((SubscriptionCore.Category) -> Void)?

    init(existing: SubscriptionCore.Category? = nil, onCreated: ((SubscriptionCore.Category) -> Void)? = nil) {
        self.existing = existing
        self.onCreated = onCreated
        _name = State(initialValue: existing?.name ?? "")
        _color = State(initialValue: existing?.color ?? SubscriptionCore.Category.colors[0])
        _editingOriginal = State(initialValue: existing)
    }

    private let columns = [GridItem(.adaptive(minimum: 38))]

    var body: some View {
        NavigationStack {
            Form {
                TextField("カテゴリ名", text: $name)
                    .focused($isNameFocused)
                    .accessibilityIdentifier("e2e_category_name")
                Section("色") {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(SubscriptionCore.Category.colors, id: \.self) { choice in
                            CategoryColorButton(color: choice, isSelected: color == choice) { color = choice }
                        }
                    }
                    .padding(.vertical, 8)
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                if let latestCategory {
                    Button("最新版を確認") {
                        editingOriginal = latestCategory
                        name = latestCategory.name
                        color = latestCategory.color
                        errorMessage = nil
                        showingLatestCategory = true
                    }
                    if showingLatestCategory {
                        Text("最新版")
                        Text(latestCategory.name)
                    }
                }
            }
            .navigationTitle(existing == nil ? "カテゴリを追加" : "カテゴリを編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存", action: save).disabled(name.isEmpty || isSaving || wasDeleted)
                        .accessibilityIdentifier("e2e_save_category")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完了") { isNameFocused = false }
                        .accessibilityIdentifier("e2e_done_editing")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        Task {
            isSaving = true
            defer { isSaving = false }
            do {
                let category = try await model.saveCategory(id: editingOriginal?.id ?? UUID(), name: name, color: color, original: editingOriginal)
                if existing == nil { onCreated?(category) }
                dismiss()
            } catch CategoryEditConflict.changed(let latest) {
                latestCategory = latest
                errorMessage = "競合"
            } catch CategoryEditConflict.removed {
                wasDeleted = true
                errorMessage = "削除済み"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct CategoryColorButton: View {
    let color: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(Color(hex: color))
                .frame(width: 30, height: 30)
                .overlay(selectionOutline)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(color)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var selectionOutline: some View {
        Circle()
            .strokeBorder(isSelected ? Color.primary : Color.clear, lineWidth: 2)
            .padding(-4)
    }
}

private struct SharingView: View {
    @EnvironmentObject private var model: AppModel
    @State private var agreedToSharing = false
    @State private var showingLeaveConfirmation = false
    @State private var showingInvitationSheet = false
    @State private var memberToEdit: SharedMember?
    @State private var memberToRemove: SharedMember?
    @State private var deletionRevision: Int64?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Text("共有")
                        .font(.largeTitle.bold())
                        .foregroundStyle(SSMStyle.ink)
                    Spacer()
                    SharedRefreshButton()
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)

                Group {
                    if model.sharingWorkspaceID == nil {
                        localOnlyContent
                    } else {
                        List {
                            sharedWorkspaceSection
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .background(SSMStyle.background)
                        .sharedRefreshable(enabled: true) {
                            await model.refreshSharedData()
                        }
                    }
                }
            }
            .background(SSMStyle.background)
            .toolbar(.hidden, for: .navigationBar)
            .onAppear { model.reload() }
            .sheet(isPresented: $showingInvitationSheet) { InvitationIssuanceSheet() }
            .sheet(item: $memberToEdit) { MemberLabelSheet(member: $0) }
            .confirmationDialog("共有を解除しますか？", isPresented: $showingLeaveConfirmation, titleVisibility: .visible) {
                Button("共有を解除", role: .destructive) {
                    isWorking = true
                    Task { defer { isWorking = false }; do { try await model.leaveWorkspace() } catch { model.sharingErrorMessage = error.localizedDescription } }
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("共有データがこの端末から削除され、初期カテゴリに戻ります。サーバーの解除が確認されるまで端末データは保持されます。")
            }
            .sheet(isPresented: Binding(get: { deletionRevision != nil }, set: { if !$0 { deletionRevision = nil } })) {
                if let deletionRevision { WorkspaceDeletionSheet(revision: deletionRevision, memberCount: model.sharingMembers.count) }
            }
            .alert("共有できませんでした", isPresented: Binding(
                get: { model.sharingErrorMessage != nil },
                set: { if !$0 { model.sharingErrorMessage = nil } }
            )) {
                Button("閉じる", role: .cancel) { model.sharingErrorMessage = nil }
            } message: {
                Text(model.sharingErrorMessage ?? "")
            }
            .confirmationDialog("参加者を削除しますか？", isPresented: Binding(get: { memberToRemove != nil }, set: { if !$0 { memberToRemove = nil } }), titleVisibility: .visible) {
                Button("参加者を削除", role: .destructive) {
                    guard let member = memberToRemove else { return }
                    isWorking = true
                    Task { defer { isWorking = false }; do { try await model.removeMember(member) } catch { model.sharingErrorMessage = error.localizedDescription } }
                    memberToRemove = nil
                }
                Button("キャンセル", role: .cancel) { memberToRemove = nil }
            } message: {
                Text("\(memberToRemove?.label ?? "この参加者")は共有データへアクセスできなくなります。")
            }
            .overlay { if isWorking { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        }
    }

    private var localOnlyContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("ほかのユーザーとサブスクリプションとカテゴリを共有できます。")
                    .font(.body)
                    .foregroundStyle(SSMStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 20)

                VStack(alignment: .leading, spacing: 36) {
                    if let termsURL {
                        Link("利用規約", destination: termsURL)
                            .font(.body.weight(.semibold))
                    }
                    if let privacyURL {
                        Link("プライバシーポリシー", destination: privacyURL)
                            .font(.body.weight(.semibold))
                    }
                }
                .tint(SSMStyle.primary)
                .padding(.top, 32)

                Button {
                    agreedToSharing.toggle()
                } label: {
                    HStack(alignment: .center, spacing: 14) {
                        Image(systemName: agreedToSharing ? "checkmark.square.fill" : "square")
                            .font(.title2)
                            .foregroundStyle(agreedToSharing ? SSMStyle.primary : Color(uiColor: .secondaryLabel))
                        Text("共有データの扱いを理解し、同意します")
                            .font(.body)
                            .foregroundStyle(SSMStyle.ink)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("共有データの扱いを理解し、同意します")
                .accessibilityAddTraits(agreedToSharing ? .isSelected : [])
                .padding(.top, 38)

                Button {
                    Task { await model.startSharing() }
                } label: {
                    Text("共有を開始")
                        .foregroundStyle(SSMStyle.onPrimary)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(SSMStyle.primary)
                .disabled(!agreedToSharing || !model.sharingRuntimeReady)
                .padding(.top, 30)

                if !model.sharingRuntimeReady, let availability = model.sharingAvailabilityMessage {
                    Text(availability)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 16)
                }
                Spacer(minLength: 24)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(SSMStyle.background)
    }

    private var termsURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TERMS_URL") as? String else { return nil }
        return URL(string: value)
    }

    private var privacyURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "PRIVACY_URL") as? String else { return nil }
        return URL(string: value)
    }

    private var sharedWorkspaceSection: some View {
        Group {
            Section {
                Text("\(model.sharingMembers.count)人のユーザー")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(SSMStyle.primary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(orderedMembers) { member in
                    memberRow(member)
                        .listRowBackground(SSMStyle.surface)
                }
            }
            if model.sharingLifecycle == .sharedOwner {
                Section {
                    Button { showingInvitationSheet = true } label: {
                        sharingActionLabel("新規招待", symbol: "person.badge.plus", color: SSMStyle.primary)
                    }
                    .buttonStyle(.plain)
                    Button(role: .destructive) { prepareDeletion() } label: {
                        sharingActionLabel("すべての共有を削除", symbol: "trash", color: SSMStyle.warning)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Section {
                    Button("共有を解除", systemImage: "person.crop.circle.badge.xmark", role: .destructive) { showingLeaveConfirmation = true }
                }
            }
        }
    }

    private func sharingActionLabel(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.body)
                .frame(width: 24, height: 24)
                .foregroundStyle(color)
            Text(title)
                .font(.body)
                .foregroundStyle(color)
        }
    }

    private var orderedMembers: [SharedMember] {
        model.sharingMembers.sorted {
            if $0.role != $1.role { return $0.role == .owner }
            return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
        }
    }

    private func memberRow(_ member: SharedMember) -> some View {
        HStack(spacing: 12) {
            Text(String(member.label.prefix(1)))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(memberColor(for: member), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(member.label + (member.id == model.selfMembershipID ? "（あなた）" : ""))
                    .font(.headline)
                    .foregroundStyle(SSMStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(member.role == .owner ? "オーナー" : "メンバー")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(member.role == .owner ? Color(hex: "#C66B1A") : Color(uiColor: .secondaryLabel))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(member.role == .owner ? Color(hex: "#FFF9C4") : Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(member.role == .owner ? Color(hex: "#FFCA28") : Color(uiColor: .systemGray3), lineWidth: 1))
            }
            Spacer(minLength: 8)
            if model.sharingLifecycle == .sharedOwner {
                HStack(spacing: 0) {
                    Button { memberToEdit = member } label: {
                        Image(systemName: "pencil")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                            .frame(width: 36, height: 36)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("\(member.label)の名前を編集")
                    if member.role == .member {
                        Button { memberToRemove = member } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.medium))
                                .foregroundStyle(Color(hex: "#B3261E"))
                                .frame(width: 36, height: 36)
                                .background(Color(hex: "#FCE2DF"), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel("\(member.label)を共有から削除")
                    } else {
                        Color.clear
                            .frame(width: 44, height: 44)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func memberColor(for member: SharedMember) -> Color {
        let colors = [Color(hex: "#007A5A"), Color(hex: "#3D6370"), Color(hex: "#7E57C2")]
        return colors[orderedMembers.firstIndex(where: { $0.id == member.id }) ?? 0]
    }

    private func prepareDeletion() {
        isWorking = true
        Task { defer { isWorking = false }; do { deletionRevision = try await model.prepareWorkspaceDeletion() } catch { model.sharingErrorMessage = error.localizedDescription } }
    }
}

private struct InvitationIssuanceSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var invitation: IssuedInvitation?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                if let invitation {
                    Section("招待リンク") {
                        HStack {
                            Text(invitation.url.absoluteString).lineLimit(2).textSelection(.enabled)
                            ShareLink(item: invitation.url) { Image(systemName: "square.and.arrow.up") }
                                .accessibilityLabel("招待リンクを共有")
                        }
                        Button(copied ? "コピーしました" : "招待URLをコピー", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            UIPasteboard.general.url = invitation.url
                            copied = true
                        }
                        if let qrImage = makeQRCode(invitation.url.absoluteString) {
                            HStack { Spacer(); Image(uiImage: qrImage).interpolation(.none).resizable().scaledToFit().frame(width: 220, height: 220).accessibilityLabel("招待用QRコード"); Spacer() }
                        }
                        Text("このリンクを招待する人へ共有してください。リンクを開いた人が確認してから参加します。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Text("招待の有効期限: \(Date(timeIntervalSince1970: TimeInterval(invitation.expiresAt / 1000)).formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Section("参加者名") {
                        TextField("例: 家族", text: $label).textInputAutocapitalization(.never)
                        Text("招待する人に表示される名前です。").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                    Button(isWorking ? "作成中…" : "招待URLを作成") { issue() }
                        .disabled(isWorking || !validLabel)
                }
            }
            .navigationTitle("新規招待")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var validLabel: Bool {
        let scalars = Array(label.unicodeScalars)
        return (1...30).contains(scalars.count)
            && !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            && scalars.first.map({ !CharacterSet.whitespacesAndNewlines.contains($0) }) == true
            && scalars.last.map({ !CharacterSet.whitespacesAndNewlines.contains($0) }) == true
    }

    private func issue() {
        isWorking = true
        Task { defer { isWorking = false }; do { invitation = try await model.createInvitation(label: label) } catch { errorMessage = error.localizedDescription } }
    }

    private func makeQRCode(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

private struct InvitationAcceptanceSheet: View {
    @EnvironmentObject private var model: AppModel
    let preview: InvitationPreview
    let onAccept: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("参加者名", value: preview.label)
                    Text("この共有に参加すると、共有データがこの端末に保存されます。")
                } header: {
                    Text("招待")
                } footer: {
                    Text("この端末の登録サブスクリプションとカテゴリは、参加先の共有データに置き換わります。")
                        .foregroundStyle(.red)
                }
                if !preview.canAccept {
                    Text("この招待は利用できません")
                        .foregroundStyle(.red)
                }
                if let message = model.sharingErrorMessage { Text(message).foregroundStyle(.red) }
                Section {
                    Button("共有に参加", action: onAccept)
                    .buttonStyle(.borderedProminent)
                    .disabled(!preview.canAccept)
                    Button("キャンセル", role: .cancel, action: onCancel)
                }
            }
            .navigationTitle("共有に参加")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct MemberLabelSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let member: SharedMember
    @State private var label: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(member: SharedMember) { self.member = member; _label = State(initialValue: member.label) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("参加者名", text: $label)
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .navigationTitle("参加者名を編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") {
                        isSaving = true
                        Task { defer { isSaving = false }; do { try await model.updateMemberLabel(member, label: label); dismiss() } catch { errorMessage = error.localizedDescription } }
                    }
                    .disabled(isSaving)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct WorkspaceDeletionSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let revision: Int64
    let memberCount: Int
    @State private var confirmation = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("削除される参加者", value: "\(memberCount)人")
                Text("共有データと招待を削除します。登録サブスクリプション、カテゴリはクラウドから削除され、端末上のローカルデータとして保持されます。")
                TextField("削除と入力", text: $confirmation)
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                Button("すべての共有を削除", role: .destructive) {
                    Task { do { try await model.deleteWorkspace(expectedRevision: revision); dismiss() } catch { errorMessage = error.localizedDescription } }
                }
                .disabled(confirmation != "削除")
            }
            .navigationTitle("共有を削除")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } } }
        }
    }
}

private extension Color {
    init(hex: String) {
        let digits = hex.dropFirst()
        let value = UInt64(digits, radix: 16) ?? 0x78909C
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
