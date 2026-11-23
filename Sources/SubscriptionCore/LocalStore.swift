import CoreData
import Foundation

public enum LocalStoreError: Error, Equatable, LocalizedError {
    case duplicateCategoryName
    case categoryLimitReached
    case subscriptionLimitReached
    case missingCategory
    case corruptedStore
    case invalidExchangeRate
    case localDataReplacementRequiresConfirmation
    case workspaceMismatch
    case staleSharingSnapshot
    case sharingAlreadyActive
    case sharingOperationInProgress
    case sharedDataReadOnly
    case sharingUploadExpired

    public var errorDescription: String? {
        switch self {
        case .duplicateCategoryName: "同じカテゴリ名が登録されています"
        case .categoryLimitReached: "カテゴリは100件まで登録できます"
        case .subscriptionLimitReached: "サブスクリプションは1,000件まで登録できます"
        case .missingCategory: "選択したカテゴリが見つかりません。再読み込みしてください"
        case .corruptedStore: "保存データを読み込めませんでした"
        case .invalidExchangeRate: "為替レートは1以上の整数を入力してください"
        case .localDataReplacementRequiresConfirmation: "端末内の登録を置き換える前に確認が必要です"
        case .workspaceMismatch: "別の共有データが保存されています。確認が必要です"
        case .staleSharingSnapshot: "古い共有データを適用できません"
        case .sharingAlreadyActive: "すでに共有中です"
        case .sharingOperationInProgress: "共有処理が完了していません"
        case .sharedDataReadOnly: "共有中の変更にはサーバー同期が必要です"
        case .sharingUploadExpired: "共有開始の有効期限が切れました。端末内のデータは残っています"
        }
    }
}

public struct SharingMutationRecovery: Equatable, Sendable {
    public let operationType: String
    public let workspaceID: UUID
    public let targetID: UUID
    public let mutationID: UUID
    public let expectedRevision: Int64?
    public let requestBody: Data?
}

public struct SharingExitRecovery: Equatable, Sendable {
    public let operationType: String
    public let workspaceID: UUID
    public let mutationID: UUID
    public let expectedWorkspaceRevision: Int64?
}

// Every managed object access is confined to `context.performAndWait`; the
// context serializes those closures on its private queue. The remaining stored
// values are initialized before the store is shared and are not mutated later.
public final class LocalStore: @unchecked Sendable {
    private let container: NSPersistentContainer
    private let context: NSManagedObjectContext
    private let subscriptionLimit: Int
    private let categoryLimit: Int
    private let fileManager: FileManager
    private var persistentStoreURL: URL?

    public init(
        inMemory: Bool = false,
        storeURL: URL? = nil,
        subscriptionLimit: Int = 1_000,
        categoryLimit: Int = 100,
        fileManager: FileManager = .default
    ) throws {
        self.subscriptionLimit = subscriptionLimit
        self.categoryLimit = categoryLimit
        self.fileManager = fileManager
        let model = try Self.loadModel()
        container = NSPersistentContainer(name: "SubscriptionStore", managedObjectModel: model)
        if inMemory {
            let description = NSPersistentStoreDescription()
            description.type = NSInMemoryStoreType
            container.persistentStoreDescriptions = [description]
        } else if let storeURL {
            try fileManager.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.excludeFromBackup(storeURL.deletingLastPathComponent())
            persistentStoreURL = storeURL
            let description = NSPersistentStoreDescription(url: storeURL)
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
            description.setOption(
                FileProtectionType.completeUntilFirstUserAuthentication as NSObject,
                forKey: NSPersistentStoreFileProtectionKey
            )
            container.persistentStoreDescriptions = [description]
        } else {
            let supportDirectory = try fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let directory = supportDirectory.appendingPathComponent("SSM", isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.excludeFromBackup(directory)
            let url = directory.appendingPathComponent("subscription-manager.sqlite")
            persistentStoreURL = url
            let description = NSPersistentStoreDescription(url: url)
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
            description.setOption(
                FileProtectionType.completeUntilFirstUserAuthentication as NSObject,
                forKey: NSPersistentStoreFileProtectionKey
            )
            container.persistentStoreDescriptions = [description]
        }

        var storeLoadError: Error?
        let semaphore = DispatchSemaphore(value: 0)
        container.loadPersistentStores { _, error in
            storeLoadError = error
            semaphore.signal()
        }
        semaphore.wait()
        if let storeLoadError { throw storeLoadError }
        if let persistentStoreURL { try Self.excludeStoreFilesFromBackup(at: persistentStoreURL, fileManager: fileManager) }

        context = container.newBackgroundContext()
        context.mergePolicy = NSMergePolicy(merge: .errorMergePolicyType)
        context.undoManager = nil
        try initializeIfNeeded()
    }

    public func initializeIfNeeded() throws {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            if try context.count(for: request) > 0 { return }

            let settings = NSEntityDescription.insertNewObject(forEntityName: "AppSettings", into: context)
            settings.setValue(Int64(1), forKey: "settings_id")
            settings.setValue(Int64(160), forKey: "exchange_rate_jpy_per_usd")
            settings.setValue(false, forKey: "has_local_user_changes")

            for entry in DefaultCategories.all {
                let category = NSEntityDescription.insertNewObject(forEntityName: "Category", into: context)
                category.setValue(UUID(), forKey: "id")
                category.setValue(entry.name, forKey: "name")
                category.setValue(entry.color, forKey: "color")
            }
            try saveTransaction()
        }
    }

    public func categories() throws -> [Category] {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Category")
            request.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
            return try context.fetch(request).map { object in
                guard let id = object.value(forKey: "id") as? UUID,
                      let name = object.value(forKey: "name") as? String,
                      let color = object.value(forKey: "color") as? String else {
                    throw LocalStoreError.corruptedStore
                }
                return try Category(id: id, name: name, color: color)
            }
        }
    }

    public func subscriptions() throws -> [Subscription] {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Subscription")
            request.sortDescriptors = [NSSortDescriptor(key: "service_name", ascending: true)]
            return try context.fetch(request).map { object in
                guard let id = object.value(forKey: "id") as? UUID,
                      let name = object.value(forKey: "service_name") as? String,
                      let cycleValue = object.value(forKey: "billing_cycle") as? String,
                      let cycle = BillingCycle(rawValue: cycleValue),
                      let currencyValue = object.value(forKey: "currency") as? String,
                      let currency = Currency(rawValue: currencyValue),
                      let statusValue = object.value(forKey: "status") as? String,
                      let status = SubscriptionStatus(rawValue: statusValue) else {
                    throw LocalStoreError.corruptedStore
                }
                let amount = try SubscriptionAmount(
                    minorUnits: object.value(forKey: "amount") as? Int64 ?? -1,
                    currency: currency
                )
                let categoryObject = object.value(forKey: "category") as? NSManagedObject
                let categoryID = categoryObject?.value(forKey: "id") as? UUID
                return Subscription(
                    id: id,
                    name: name,
                    cycle: cycle,
                    amount: amount,
                    categoryID: categoryID,
                    status: status
                )
            }
        }
    }

    public func exchangeRate() throws -> Int64 {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first,
                  let rate = settings.value(forKey: "exchange_rate_jpy_per_usd") as? Int64,
                  rate > 0 else { throw LocalStoreError.corruptedStore }
            return rate
        }
    }

    public func setExchangeRate(_ value: Int64) throws {
        guard value > 0 else { throw LocalStoreError.invalidExchangeRate }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(value, forKey: "exchange_rate_jpy_per_usd")
            try saveTransaction()
        }
    }

    public func presetSnapshot() throws -> PresetSnapshot? {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "PresetSyncState")
            stateRequest.fetchLimit = 2
            let states = try context.fetch(stateRequest)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }

            let presetRequest = NSFetchRequest<NSManagedObject>(entityName: "Preset")
            presetRequest.sortDescriptors = [
                NSSortDescriptor(key: "service_id", ascending: true),
                NSSortDescriptor(key: "plan_id", ascending: true)
            ]
            let objects = try context.fetch(presetRequest)
            guard let state = states.first else {
                guard objects.isEmpty else { throw LocalStoreError.corruptedStore }
                return nil
            }
            guard let version = state.value(forKey: "preset_version") as? Int64, version > 0 else {
                throw LocalStoreError.corruptedStore
            }

            do {
                let presets = try objects.map { object -> Preset in
                    guard let serviceID = object.value(forKey: "service_id") as? String,
                          let serviceName = object.value(forKey: "service_name") as? String,
                          let planID = object.value(forKey: "plan_id") as? String,
                          let planName = object.value(forKey: "plan_name") as? String,
                          let category = object.value(forKey: "category") as? String,
                          let currencyValue = object.value(forKey: "currency") as? String,
                          let currency = Currency(rawValue: currencyValue) else {
                        throw LocalStoreError.corruptedStore
                    }
                    let monthlyUnits = object.value(forKey: "monthly_price") as? Int64
                    let annualUnits = object.value(forKey: "annual_price") as? Int64
                    let monthly = try monthlyUnits.map { try SubscriptionAmount(minorUnits: $0, currency: currency) }
                    let annual = try annualUnits.map { try SubscriptionAmount(minorUnits: $0, currency: currency) }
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
                return try PresetSnapshot(version: version, presets: presets)
            } catch {
                throw LocalStoreError.corruptedStore
            }
        }
    }

    public func replacePresetSnapshot(_ snapshot: PresetSnapshot) throws {
        let validated = try PresetSnapshot(version: snapshot.version, presets: snapshot.presets)
        try context.performAndWait {
            let presetsRequest = NSFetchRequest<NSManagedObject>(entityName: "Preset")
            for object in try context.fetch(presetsRequest) { context.delete(object) }

            for preset in validated.presets {
                let object = NSEntityDescription.insertNewObject(forEntityName: "Preset", into: context)
                object.setValue(preset.serviceID, forKey: "service_id")
                object.setValue(preset.serviceName, forKey: "service_name")
                object.setValue(preset.planID, forKey: "plan_id")
                object.setValue(preset.planName, forKey: "plan_name")
                object.setValue(preset.category, forKey: "category")
                object.setValue(preset.currency.rawValue, forKey: "currency")
                object.setValue(preset.monthlyPrice?.minorUnits, forKey: "monthly_price")
                object.setValue(preset.annualPrice?.minorUnits, forKey: "annual_price")
            }

            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "PresetSyncState")
            stateRequest.fetchLimit = 2
            let states = try context.fetch(stateRequest)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }
            let state = states.first ?? NSEntityDescription.insertNewObject(forEntityName: "PresetSyncState", into: context)
            state.setValue(Int64(1), forKey: "state_id")
            state.setValue(validated.version, forKey: "preset_version")
            try saveTransaction()
        }
    }

    public func lastPresetCheckLocalDate() throws -> String? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
            return settings.value(forKey: "last_preset_version_check_local_date") as? String
        }
    }

    public func setLastPresetCheckLocalDate(_ value: String) throws {
        guard Self.isLocalDate(value) else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(value, forKey: "last_preset_version_check_local_date")
            try saveTransaction()
        }
    }

    public func hasLocalUserChanges() throws -> Bool {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first,
                  let changed = settings.value(forKey: "has_local_user_changes") as? Bool else {
                throw LocalStoreError.corruptedStore
            }
            return changed
        }
    }

    public func recordSharingConsent(version: String, consentedAt: Int64) throws {
        guard !version.isEmpty, version.utf8.count <= 64, consentedAt > 0 else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            request.fetchLimit = 1
            guard let settings = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(version, forKey: "sharing_consent_version")
            settings.setValue(consentedAt, forKey: "sharing_consent_at_epoch_millis")
            try saveTransaction()
        }
    }

    public func sharingWorkspaceID() throws -> UUID? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            request.fetchLimit = 2
            let states = try context.fetch(request)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let value = states.first?.value(forKey: "workspace_id") as? String else { return nil }
            guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else {
                throw LocalStoreError.corruptedStore
            }
            return id
        }
    }

    public func sharingLifecycleState() throws -> SharingLifecycleState? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            request.fetchLimit = 2
            let states = try context.fetch(request)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let raw = states.first?.value(forKey: "lifecycle_state") as? String else { return nil }
            guard let state = SharingLifecycleState(rawValue: raw) else { throw LocalStoreError.corruptedStore }
            return state
        }
    }

    public func sharingSelfMembershipID() throws -> UUID? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            request.fetchLimit = 2
            let states = try context.fetch(request)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let value = states.first?.value(forKey: "self_membership_id") as? String else { return nil }
            guard let id = Self.canonicalUUID(value) else { throw LocalStoreError.corruptedStore }
            return id
        }
    }

    public func sharingCategoryRevision(id: UUID) throws -> Int64 {
        try sharedRevision(entityName: "Category", idKey: "id", id: id)
    }

    public func sharingSubscriptionRevision(id: UUID) throws -> Int64 {
        try sharedRevision(entityName: "Subscription", idKey: "id", id: id)
    }

    private func sharedRevision(entityName: String, idKey: String, id: UUID) throws -> Int64 {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
            request.predicate = NSPredicate(format: "%K == %@", idKey, id as NSUUID)
            request.fetchLimit = 2
            let objects = try context.fetch(request)
            guard objects.count == 1,
                  let revision = objects.first?.value(forKey: "server_revision") as? Int64,
                  (1...9_007_199_254_740_991).contains(revision) else {
                throw LocalStoreError.corruptedStore
            }
            return revision
        }
    }

    public func sharingMembers() throws -> [SharedMember] {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingMember")
            request.sortDescriptors = [NSSortDescriptor(key: "membership_id", ascending: true)]
            return try context.fetch(request).map { object in
                guard let membershipID = object.value(forKey: "membership_id") as? String,
                      let id = UUID(uuidString: membershipID), id.uuidString.lowercased() == membershipID,
                      let roleValue = object.value(forKey: "role") as? String,
                      let role = SharingRole(rawValue: roleValue),
                      let label = object.value(forKey: "label") as? String else {
                    throw LocalStoreError.corruptedStore
                }
                return SharedMember(id: id, role: role, label: label)
            }
        }
    }

    public func beginSharingUpload(
        plan: SharingUploadPlan,
        createMutationID: UUID,
        activateMutationID: UUID,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws {
        let allMutationIDs = [createMutationID, activateMutationID] + plan.categoryChunks.map(\.mutationID) + plan.subscriptionChunks.map(\.mutationID)
        guard Set(allMutationIDs).count == allMutationIDs.count else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 1
            guard try context.fetch(stateRequest).isEmpty else { throw LocalStoreError.sharingAlreadyActive }
            let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            operationRequest.fetchLimit = 1
            guard try context.fetch(operationRequest).isEmpty else { throw LocalStoreError.sharingOperationInProgress }

            let localCategories = try readCategoriesInContext()
            let localSubscriptions = try readSubscriptionsInContext()
            guard localCategories == plan.categories, localSubscriptions == plan.subscriptions else {
                throw LocalStoreError.corruptedStore
            }

            for category in plan.categories {
                let row = NSEntityDescription.insertNewObject(forEntityName: "SharingUploadCategory", into: context)
                row.setValue(category.id.uuidString.lowercased(), forKey: "id")
                row.setValue(category.name, forKey: "name")
                row.setValue(category.color, forKey: "color")
            }
            for item in plan.subscriptions {
                let row = NSEntityDescription.insertNewObject(forEntityName: "SharingUploadSubscription", into: context)
                row.setValue(item.id.uuidString.lowercased(), forKey: "id")
                row.setValue(item.name, forKey: "service_name")
                row.setValue(item.cycle.rawValue, forKey: "billing_cycle")
                row.setValue(item.amount.minorUnits, forKey: "amount")
                row.setValue(item.amount.currency.rawValue, forKey: "currency")
                row.setValue(item.status.rawValue, forKey: "status")
                if let categoryID = item.categoryID {
                    guard plan.categories.contains(where: { $0.id == categoryID }) else { throw LocalStoreError.corruptedStore }
                    row.setValue(categoryID.uuidString.lowercased(), forKey: "category_id")
                }
            }
            let operation = NSEntityDescription.insertNewObject(forEntityName: "SharingOperation", into: context)
            operation.setValue(Int64(1), forKey: "operation_id")
            operation.setValue("START_UPLOAD", forKey: "operation_type")
            operation.setValue(createMutationID.uuidString.lowercased(), forKey: "create_mutation_id")
            operation.setValue(plan.checksum, forKey: "checksum")
            operation.setValue(Int64(plan.categoryChunks.count), forKey: "category_chunk_count")
            operation.setValue(Int64(plan.subscriptionChunks.count), forKey: "subscription_chunk_count")
            operation.setValue(activateMutationID.uuidString.lowercased(), forKey: "activate_mutation_id")
            operation.setValue(createdAt, forKey: "created_at")
            for chunk in plan.categoryChunks + plan.subscriptionChunks {
                let row = NSEntityDescription.insertNewObject(forEntityName: "SharingUploadChunk", into: context)
                row.setValue(chunk.kind.rawValue, forKey: "kind")
                row.setValue(Int64(chunk.index), forKey: "chunk_index")
                row.setValue(chunk.mutationID.uuidString.lowercased(), forKey: "mutation_id")
                row.setValue("PENDING", forKey: "state")
            }
            try saveTransaction()
        }
    }

    public func sharingUploadRecovery() throws -> SharingUploadRecovery? {
        try context.performAndWait {
            let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            operationRequest.fetchLimit = 2
            let operations = try context.fetch(operationRequest)
            guard operations.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let operation = operations.first else { return nil }
            guard operation.value(forKey: "operation_type") as? String == "START_UPLOAD",
                  let createValue = operation.value(forKey: "create_mutation_id") as? String,
                  let createMutationID = Self.canonicalUUID(createValue),
                  let activateValue = operation.value(forKey: "activate_mutation_id") as? String,
                  let activateMutationID = Self.canonicalUUID(activateValue) else { throw LocalStoreError.corruptedStore }
            let workspaceID = try Self.optionalCanonicalUUID(operation.value(forKey: "workspace_id") as? String)
            let uploadID = try Self.optionalCanonicalUUID(operation.value(forKey: "upload_id") as? String)
            let expiresAt = operation.value(forKey: "expires_at") as? Int64

            let categoryRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingUploadCategory")
            categoryRequest.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
            let categories = try context.fetch(categoryRequest).map { row -> Category in
                guard let idString = row.value(forKey: "id") as? String,
                      let id = Self.canonicalUUID(idString),
                      let name = row.value(forKey: "name") as? String,
                      let color = row.value(forKey: "color") as? String else { throw LocalStoreError.corruptedStore }
                return try Category(id: id, name: name, color: color)
            }
            let subscriptionRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingUploadSubscription")
            subscriptionRequest.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
            let subscriptions = try context.fetch(subscriptionRequest).map { row -> Subscription in
                guard let idString = row.value(forKey: "id") as? String,
                      let id = Self.canonicalUUID(idString),
                      let name = row.value(forKey: "service_name") as? String,
                      let cycleValue = row.value(forKey: "billing_cycle") as? String,
                      let cycle = BillingCycle(rawValue: cycleValue),
                      let amount = row.value(forKey: "amount") as? Int64,
                      let currencyValue = row.value(forKey: "currency") as? String,
                      let currency = Currency(rawValue: currencyValue),
                      let statusValue = row.value(forKey: "status") as? String,
                      let status = SubscriptionStatus(rawValue: statusValue) else { throw LocalStoreError.corruptedStore }
                let categoryID = try Self.optionalCanonicalUUID(row.value(forKey: "category_id") as? String)
                return Subscription(id: id, name: name, cycle: cycle, amount: try SubscriptionAmount(minorUnits: amount, currency: currency), categoryID: categoryID, status: status)
            }
            let chunkRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingUploadChunk")
            let rows = try context.fetch(chunkRequest)
            let chunks = try rows.map { row -> PersistedSharingUploadChunk in
                guard let kindValue = row.value(forKey: "kind") as? String,
                      let kind = SharingUploadKind(rawValue: kindValue),
                      let indexValue = row.value(forKey: "chunk_index") as? Int64,
                      indexValue >= 0, indexValue <= Int64(Int.max),
                      let mutationValue = row.value(forKey: "mutation_id") as? String,
                      let mutationID = Self.canonicalUUID(mutationValue),
                      let state = row.value(forKey: "state") as? String,
                      state == "PENDING" || state == "SENDING" || state == "ACCEPTED" else { throw LocalStoreError.corruptedStore }
                return PersistedSharingUploadChunk(kind: kind, index: Int(indexValue), mutationID: mutationID, accepted: state == "ACCEPTED")
            }.sorted {
                if $0.kind != $1.kind { return $0.kind == .category }
                return $0.index < $1.index
            }
            let categoryChunkCount = operation.value(forKey: "category_chunk_count") as? Int64
            let subscriptionChunkCount = operation.value(forKey: "subscription_chunk_count") as? Int64
            guard let categoryChunkCount, categoryChunkCount >= 0,
                  let subscriptionChunkCount, subscriptionChunkCount >= 0,
                  categoryChunkCount + subscriptionChunkCount == Int64(chunks.count),
                  chunks.filter({ $0.kind == .category }).map(\.index) == Array(0..<Int(categoryChunkCount)),
                  chunks.filter({ $0.kind == .subscription }).map(\.index) == Array(0..<Int(subscriptionChunkCount)) else {
                throw LocalStoreError.corruptedStore
            }
            let mutationIDs = chunks.map(\.mutationID)
            guard Set([createMutationID, activateMutationID] + mutationIDs).count == 2 + mutationIDs.count else {
                throw LocalStoreError.corruptedStore
            }
            var mutationIndex = 0
            let plan = try SharingUploadPlan(categories: categories, subscriptions: subscriptions) {
                defer { mutationIndex += 1 }
                return mutationIndex < mutationIDs.count ? mutationIDs[mutationIndex] : UUID()
            }
            guard mutationIndex == mutationIDs.count,
                  plan.checksum == (operation.value(forKey: "checksum") as? String),
                  Int64(plan.categoryChunks.count) == categoryChunkCount,
                  Int64(plan.subscriptionChunks.count) == subscriptionChunkCount else {
                throw LocalStoreError.corruptedStore
            }
            return SharingUploadRecovery(
                plan: plan,
                createMutationID: createMutationID,
                workspaceID: workspaceID,
                uploadID: uploadID,
                expiresAt: expiresAt,
                activateMutationID: activateMutationID,
                acceptedChunks: Set(chunks.filter(\.accepted).map { SharingUploadRecovery.chunkKey(kind: $0.kind, index: $0.index) })
            )
        }
    }

    public func recordSharingUploadStart(workspaceID: UUID, uploadID: UUID, expiresAt: Int64, createMutationID: UUID) throws {
        guard expiresAt > 0 else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 1
            guard let operation = try context.fetch(request).first,
                  operation.value(forKey: "create_mutation_id") as? String == createMutationID.uuidString.lowercased(),
                  operation.value(forKey: "workspace_id") == nil,
                  operation.value(forKey: "upload_id") == nil else { throw LocalStoreError.corruptedStore }
            operation.setValue(workspaceID.uuidString.lowercased(), forKey: "workspace_id")
            operation.setValue(uploadID.uuidString.lowercased(), forKey: "upload_id")
            operation.setValue(expiresAt, forKey: "expires_at")
            try saveTransaction()
        }
    }

    public func setSharingUploadChunkState(kind: SharingUploadKind, index: Int, state: String) throws {
        guard index >= 0, ["PENDING", "SENDING", "ACCEPTED"].contains(state) else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingUploadChunk")
            request.predicate = NSPredicate(format: "kind == %@ AND chunk_index == %lld", kind.rawValue, Int64(index))
            request.fetchLimit = 2
            guard let chunk = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
            chunk.setValue(state, forKey: "state")
            try saveTransaction()
        }
    }

    public func clearExpiredSharingUpload(createMutationID: UUID, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count == 1,
                  let operation = operations.first,
                  operation.value(forKey: "operation_type") as? String == "START_UPLOAD",
                  operation.value(forKey: "create_mutation_id") as? String == createMutationID.uuidString.lowercased(),
                  let expiresAt = operation.value(forKey: "expires_at") as? Int64,
                  expiresAt <= now - 10 * 60 * 1_000 else { throw LocalStoreError.corruptedStore }
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 1
            guard try context.fetch(stateRequest).isEmpty else { throw LocalStoreError.sharingAlreadyActive }
            try deleteSharingUploadRowsInContext()
            try saveTransaction()
        }
    }

    public func beginSharingJoin(createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 1
            guard try context.fetch(stateRequest).isEmpty else { throw LocalStoreError.sharingAlreadyActive }
            let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            operationRequest.fetchLimit = 1
            guard try context.fetch(operationRequest).isEmpty else { throw LocalStoreError.sharingOperationInProgress }
            let operation = NSEntityDescription.insertNewObject(forEntityName: "SharingOperation", into: context)
            operation.setValue(Int64(1), forKey: "operation_id")
            operation.setValue("JOIN", forKey: "operation_type")
            operation.setValue(createdAt, forKey: "created_at")
            try saveTransaction()
        }
    }

    public func beginSharingMutation(
        operationType: String,
        targetID: UUID,
        mutationID: UUID,
        expectedRevision: Int64? = nil,
        requestBody: Data?,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws {
        let validTypes: Set<String> = ["CATEGORY_CREATE", "CATEGORY_UPDATE", "CATEGORY_DELETE", "SUBSCRIPTION_CREATE", "SUBSCRIPTION_UPDATE", "SUBSCRIPTION_DELETE", "MEMBER_UPDATE", "MEMBER_DELETE"]
        guard validTypes.contains(operationType),
              expectedRevision.map({ (1...9_007_199_254_740_991).contains($0) }) ?? true,
              Self.validMutationBody(requestBody, operationType: operationType) else { throw LocalStoreError.corruptedStore }
        let bodyString = requestBody.flatMap { String(data: $0, encoding: .utf8) }
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 2
            guard try context.fetch(stateRequest).count == 1,
                  let state = try context.fetch(stateRequest).first,
                  let workspaceValue = state.value(forKey: "workspace_id") as? String,
                  Self.canonicalUUID(workspaceValue) != nil else { throw LocalStoreError.sharingAlreadyActive }
            if operationType.hasPrefix("MEMBER_"), state.value(forKey: "role") as? String != SharingRole.owner.rawValue {
                throw LocalStoreError.sharedDataReadOnly
            }
            let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            operationRequest.fetchLimit = 1
            guard try context.fetch(operationRequest).isEmpty else { throw LocalStoreError.sharingOperationInProgress }
            let operation = NSEntityDescription.insertNewObject(forEntityName: "SharingOperation", into: context)
            operation.setValue(Int64(1), forKey: "operation_id")
            operation.setValue(operationType, forKey: "operation_type")
            operation.setValue(workspaceValue, forKey: "workspace_id")
            operation.setValue(targetID.uuidString.lowercased(), forKey: "target_item_id")
            operation.setValue(mutationID.uuidString.lowercased(), forKey: "item_mutation_id")
            operation.setValue(expectedRevision, forKey: "expected_item_revision")
            operation.setValue(bodyString, forKey: "request_body")
            operation.setValue(createdAt, forKey: "created_at")
            try saveTransaction()
        }
    }

    public func pendingSharingMutation() throws -> SharingMutationRecovery? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let operation = operations.first else { return nil }
            let operationType = operation.value(forKey: "operation_type") as? String ?? ""
            guard ["CATEGORY_CREATE", "CATEGORY_UPDATE", "CATEGORY_DELETE", "SUBSCRIPTION_CREATE", "SUBSCRIPTION_UPDATE", "SUBSCRIPTION_DELETE", "MEMBER_UPDATE", "MEMBER_DELETE"].contains(operationType),
                  let workspaceValue = operation.value(forKey: "workspace_id") as? String,
                  let workspaceID = Self.canonicalUUID(workspaceValue),
                  let targetValue = operation.value(forKey: "target_item_id") as? String,
                  let targetID = Self.canonicalUUID(targetValue),
                  let mutationValue = operation.value(forKey: "item_mutation_id") as? String,
                  let mutationID = Self.canonicalUUID(mutationValue),
                  Self.validMutationBody(
                    (operation.value(forKey: "request_body") as? String).flatMap { $0.data(using: .utf8) },
                    operationType: operationType
                  ) else { throw LocalStoreError.corruptedStore }
            let body = (operation.value(forKey: "request_body") as? String).flatMap { $0.data(using: .utf8) }
            let revision = operation.value(forKey: "expected_item_revision") as? Int64
            guard revision.map({ (1...9_007_199_254_740_991).contains($0) }) ?? true else { throw LocalStoreError.corruptedStore }
            return SharingMutationRecovery(operationType: operationType, workspaceID: workspaceID, targetID: targetID, mutationID: mutationID, expectedRevision: revision, requestBody: body)
        }
    }

    public func isLegacyCreateMutation(_ recovery: SharingMutationRecovery) throws -> Bool {
        guard let body = recovery.requestBody,
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        let keys = Set(object.keys)
        switch recovery.operationType {
        case "CATEGORY_CREATE": return keys == ["name", "color"]
        case "SUBSCRIPTION_CREATE":
            return keys == ["serviceName", "billingCycle", "amount", "currency", "categoryId", "status"]
        default: return false
        }
    }

    // Older iOS builds saved create requests without the API-required id. The server
    // rejects those bodies before creating a receipt, so they need a new mutation ID.
    public func repairLegacyCreateMutation(_ recovery: SharingMutationRecovery, mutationID: UUID) throws {
        guard try isLegacyCreateMutation(recovery), mutationID != recovery.mutationID,
              let body = recovery.requestBody,
              var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw LocalStoreError.corruptedStore
        }
        object["id"] = recovery.targetID.uuidString.lowercased()
        let repairedBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard Self.validMutationBody(repairedBody, operationType: recovery.operationType),
              let bodyString = String(data: repairedBody, encoding: .utf8) else { throw LocalStoreError.corruptedStore }
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count == 1,
                  let operation = operations.first,
                  operation.value(forKey: "operation_type") as? String == recovery.operationType,
                  operation.value(forKey: "workspace_id") as? String == recovery.workspaceID.uuidString.lowercased(),
                  operation.value(forKey: "target_item_id") as? String == recovery.targetID.uuidString.lowercased(),
                  operation.value(forKey: "item_mutation_id") as? String == recovery.mutationID.uuidString.lowercased(),
                  operation.value(forKey: "request_body") as? String == String(data: body, encoding: .utf8) else {
                throw LocalStoreError.corruptedStore
            }
            operation.setValue(mutationID.uuidString.lowercased(), forKey: "item_mutation_id")
            operation.setValue(bodyString, forKey: "request_body")
            try saveTransaction()
        }
    }

    public func completeSharingLeave(workspaceID: UUID) throws {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 2
            guard let state = try context.fetch(stateRequest).first,
                  state.value(forKey: "workspace_id") as? String == workspaceID.uuidString.lowercased(),
                  state.value(forKey: "role") as? String == SharingRole.member.rawValue else {
                throw LocalStoreError.workspaceMismatch
            }
            try deleteAllObjects(entityName: "Subscription")
            try deleteAllObjects(entityName: "Category")
            try deleteAllObjects(entityName: "SharingMember")
            context.delete(state)
            try deleteSharingUploadRowsInContext()
            insertDefaultCategoriesInContext()
            let settingsRequest = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            settingsRequest.fetchLimit = 1
            guard let settings = try context.fetch(settingsRequest).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(false, forKey: "has_local_user_changes")
            try saveTransaction()
        }
    }

    public func completeSharingWorkspaceDeletion(workspaceID: UUID) throws {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 2
            guard let state = try context.fetch(stateRequest).first,
                  state.value(forKey: "workspace_id") as? String == workspaceID.uuidString.lowercased(),
                  state.value(forKey: "role") as? String == SharingRole.owner.rawValue else {
                throw LocalStoreError.workspaceMismatch
            }
            for entityName in ["Subscription", "Category"] {
                try deleteSharingRevisions(entityName: entityName)
            }
            try deleteAllObjects(entityName: "SharingMember")
            context.delete(state)
            try deleteSharingUploadRowsInContext()
            let settingsRequest = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            settingsRequest.fetchLimit = 1
            guard let settings = try context.fetch(settingsRequest).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(true, forKey: "has_local_user_changes")
            try saveTransaction()
            context.reset()
        }
    }

    public func beginSharingLeave(workspaceID: UUID, mutationID: UUID, createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        try beginSharingExitOperation(type: "LEAVE", workspaceID: workspaceID, mutationID: mutationID, expectedWorkspaceRevision: nil, createdAt: createdAt)
    }

    public func beginSharingWorkspaceDeletion(workspaceID: UUID, expectedRevision: Int64, mutationID: UUID, createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard (1...9_007_199_254_740_991).contains(expectedRevision) else { throw LocalStoreError.corruptedStore }
        try beginSharingExitOperation(type: "CLOUD_DELETE", workspaceID: workspaceID, mutationID: mutationID, expectedWorkspaceRevision: expectedRevision, createdAt: createdAt)
    }

    public func pendingSharingExitRecovery() throws -> SharingExitRecovery? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let operation = operations.first else { return nil }
            guard let type = operation.value(forKey: "operation_type") as? String,
                  type == "LEAVE" || type == "CLOUD_DELETE",
                  let workspaceValue = operation.value(forKey: "workspace_id") as? String,
                  let workspaceID = Self.canonicalUUID(workspaceValue) else { throw LocalStoreError.corruptedStore }
            let mutationValue: String?
            if type == "LEAVE" { mutationValue = operation.value(forKey: "item_mutation_id") as? String }
            else { mutationValue = operation.value(forKey: "delete_mutation_id") as? String }
            guard let mutationValue, let mutationID = Self.canonicalUUID(mutationValue) else { throw LocalStoreError.corruptedStore }
            let expectedRevision = operation.value(forKey: "expected_workspace_revision") as? Int64
            guard (type == "LEAVE" && expectedRevision == nil)
                    || (type == "CLOUD_DELETE" && expectedRevision.map({ (1...9_007_199_254_740_991).contains($0) }) == true) else {
                throw LocalStoreError.corruptedStore
            }
            return SharingExitRecovery(operationType: type, workspaceID: workspaceID, mutationID: mutationID, expectedWorkspaceRevision: expectedRevision)
        }
    }

    private func beginSharingExitOperation(type: String, workspaceID: UUID, mutationID: UUID, expectedWorkspaceRevision: Int64?, createdAt: Int64) throws {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 2
            guard let state = try context.fetch(stateRequest).first,
                  state.value(forKey: "workspace_id") as? String == workspaceID.uuidString.lowercased(),
                  (type == "LEAVE" ? state.value(forKey: "role") as? String == SharingRole.member.rawValue : state.value(forKey: "role") as? String == SharingRole.owner.rawValue) else {
                throw LocalStoreError.workspaceMismatch
            }
            let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            operationRequest.fetchLimit = 1
            guard try context.fetch(operationRequest).isEmpty else { throw LocalStoreError.sharingOperationInProgress }
            let operation = NSEntityDescription.insertNewObject(forEntityName: "SharingOperation", into: context)
            operation.setValue(Int64(1), forKey: "operation_id")
            operation.setValue(type, forKey: "operation_type")
            operation.setValue(workspaceID.uuidString.lowercased(), forKey: "workspace_id")
            operation.setValue(createdAt, forKey: "created_at")
            if type == "LEAVE" { operation.setValue(mutationID.uuidString.lowercased(), forKey: "item_mutation_id") }
            else {
                operation.setValue(mutationID.uuidString.lowercased(), forKey: "delete_mutation_id")
                operation.setValue(expectedWorkspaceRevision, forKey: "expected_workspace_revision")
            }
            try saveTransaction()
        }
    }

    private static func validMutationBody(_ body: Data?, operationType: String) -> Bool {
        guard let body else { return operationType == "MEMBER_DELETE" }
        guard body.count <= 16_384,
              let object = try? JSONSerialization.jsonObject(with: body), object is [String: Any] else { return false }
        return operationType != "MEMBER_DELETE"
    }

    public func pendingSharingOperationType() throws -> String? {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count <= 1 else { throw LocalStoreError.corruptedStore }
            guard let type = operations.first?.value(forKey: "operation_type") as? String else { return nil }
            guard ["START_UPLOAD", "JOIN", "CATEGORY_CREATE", "CATEGORY_UPDATE", "CATEGORY_DELETE", "SUBSCRIPTION_CREATE", "SUBSCRIPTION_UPDATE", "SUBSCRIPTION_DELETE", "MEMBER_UPDATE", "MEMBER_DELETE", "LEAVE", "CLOUD_DELETE"].contains(type) else {
                throw LocalStoreError.corruptedStore
            }
            return type
        }
    }

    public func clearSharingJoinRecovery() throws {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
            request.fetchLimit = 2
            let operations = try context.fetch(request)
            guard operations.count == 1,
                  let operation = operations.first,
                  operation.value(forKey: "operation_type") as? String == "JOIN" else { throw LocalStoreError.corruptedStore }
            context.delete(operation)
            try saveTransaction()
        }
    }

    public func replaceSharedSnapshot(_ snapshot: ValidatedSharingSnapshot, replacingLocalData: Bool = false) throws {
        try context.performAndWait {
            let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
            stateRequest.fetchLimit = 2
            let states = try context.fetch(stateRequest)
            guard states.count <= 1 else { throw LocalStoreError.corruptedStore }
            if let existingState = states.first {
                guard let workspaceID = existingState.value(forKey: "workspace_id") as? String else {
                    throw LocalStoreError.corruptedStore
                }
                guard workspaceID == snapshot.workspaceID.uuidString.lowercased() || replacingLocalData else {
                    throw LocalStoreError.workspaceMismatch
                }
                if workspaceID == snapshot.workspaceID.uuidString.lowercased(),
                   let revision = existingState.value(forKey: "workspace_revision") as? Int64,
                   snapshot.workspaceRevision < revision {
                    throw LocalStoreError.staleSharingSnapshot
                }
            } else {
                let settingsRequest = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
                settingsRequest.fetchLimit = 1
                guard let settings = try context.fetch(settingsRequest).first else { throw LocalStoreError.corruptedStore }
                let hasChanges = settings.value(forKey: "has_local_user_changes") as? Bool ?? true
                guard !hasChanges || replacingLocalData else {
                    throw LocalStoreError.localDataReplacementRequiresConfirmation
                }
            }

            let subscriptionRequest = NSFetchRequest<NSManagedObject>(entityName: "Subscription")
            for object in try context.fetch(subscriptionRequest) { context.delete(object) }
            let categoryRequest = NSFetchRequest<NSManagedObject>(entityName: "Category")
            for object in try context.fetch(categoryRequest) { context.delete(object) }
            let memberRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingMember")
            for object in try context.fetch(memberRequest) { context.delete(object) }

            var categoryObjects: [UUID: NSManagedObject] = [:]
            for category in snapshot.categories {
                let object = NSEntityDescription.insertNewObject(forEntityName: "Category", into: context)
                object.setValue(category.id, forKey: "id")
                object.setValue(category.name, forKey: "name")
                object.setValue(category.color, forKey: "color")
                object.setValue(category.revision, forKey: "server_revision")
                object.setValue(category.createdAt, forKey: "created_at")
                object.setValue(category.updatedAt, forKey: "updated_at")
                categoryObjects[category.id] = object
            }
            for shared in snapshot.subscriptions {
                let item = shared.item
                let object = NSEntityDescription.insertNewObject(forEntityName: "Subscription", into: context)
                object.setValue(item.id, forKey: "id")
                object.setValue(item.name, forKey: "service_name")
                object.setValue(item.cycle.rawValue, forKey: "billing_cycle")
                object.setValue(item.amount.minorUnits, forKey: "amount")
                object.setValue(item.amount.currency.rawValue, forKey: "currency")
                object.setValue(item.status.rawValue, forKey: "status")
                object.setValue(shared.revision, forKey: "server_revision")
                object.setValue(shared.createdAt, forKey: "created_at")
                object.setValue(shared.updatedAt, forKey: "updated_at")
                if let categoryID = item.categoryID {
                    guard let category = categoryObjects[categoryID] else { throw LocalStoreError.corruptedStore }
                    object.setValue(category, forKey: "category")
                }
            }
            for member in snapshot.members {
                let object = NSEntityDescription.insertNewObject(forEntityName: "SharingMember", into: context)
                object.setValue(member.id.uuidString.lowercased(), forKey: "membership_id")
                object.setValue(member.role.rawValue, forKey: "role")
                object.setValue(member.label, forKey: "label")
            }

            let state = states.first ?? NSEntityDescription.insertNewObject(forEntityName: "SharingState", into: context)
            state.setValue(Int64(1), forKey: "state_id")
            state.setValue(snapshot.workspaceID.uuidString.lowercased(), forKey: "workspace_id")
            state.setValue(snapshot.selfMembershipID.uuidString.lowercased(), forKey: "self_membership_id")
            state.setValue(snapshot.selfRole.rawValue, forKey: "role")
            state.setValue(snapshot.workspaceRevision, forKey: "workspace_revision")
            state.setValue(snapshot.lifecycleState.rawValue, forKey: "lifecycle_state")
            state.setValue(Int64(Date().timeIntervalSince1970 * 1_000), forKey: "last_sync_succeeded_at")
            let settingsRequest = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
            settingsRequest.fetchLimit = 1
            guard let settings = try context.fetch(settingsRequest).first else { throw LocalStoreError.corruptedStore }
            settings.setValue(false, forKey: "has_local_user_changes")
            try deleteSharingUploadRowsInContext()
            try saveTransaction()
        }
    }

    @discardableResult
    public func addCategory(name: String, color: String) throws -> Category {
        let category = try Category(name: name, color: color)
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let countRequest = NSFetchRequest<NSManagedObject>(entityName: "Category")
            guard try context.count(for: countRequest) < categoryLimit else {
                throw LocalStoreError.categoryLimitReached
            }
            let duplicateRequest = NSFetchRequest<NSManagedObject>(entityName: "Category")
            duplicateRequest.predicate = NSPredicate(format: "name == %@", category.name)
            duplicateRequest.fetchLimit = 1
            guard try context.count(for: duplicateRequest) == 0 else {
                throw LocalStoreError.duplicateCategoryName
            }
            let object = NSEntityDescription.insertNewObject(forEntityName: "Category", into: context)
            object.setValue(category.id, forKey: "id")
            object.setValue(category.name, forKey: "name")
            object.setValue(category.color, forKey: "color")
            markLocalChange()
            try saveTransaction()
        }
        return category
    }

    public func add(_ subscription: Subscription) throws {
        let name = try ValidatedName(subscription.name).value
        _ = try SubscriptionAmount(minorUnits: subscription.amount.minorUnits, currency: subscription.amount.currency)
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let request = NSFetchRequest<NSManagedObject>(entityName: "Subscription")
            guard try context.count(for: request) < subscriptionLimit else {
                throw LocalStoreError.subscriptionLimitReached
            }
            var categoryObject: NSManagedObject?
            if let categoryID = subscription.categoryID {
                let categoryRequest = NSFetchRequest<NSManagedObject>(entityName: "Category")
                categoryRequest.predicate = NSPredicate(format: "id == %@", categoryID as CVarArg)
                categoryRequest.fetchLimit = 1
                guard let resolved = try context.fetch(categoryRequest).first else {
                    throw LocalStoreError.missingCategory
                }
                categoryObject = resolved
            }
            let object = NSEntityDescription.insertNewObject(forEntityName: "Subscription", into: context)
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            object.setValue(subscription.id, forKey: "id")
            object.setValue(name, forKey: "service_name")
            object.setValue(subscription.cycle.rawValue, forKey: "billing_cycle")
            object.setValue(subscription.amount.minorUnits, forKey: "amount")
            object.setValue(subscription.amount.currency.rawValue, forKey: "currency")
            object.setValue(subscription.status.rawValue, forKey: "status")
            object.setValue(now, forKey: "created_at")
            object.setValue(now, forKey: "updated_at")
            object.setValue(categoryObject, forKey: "category")
            markLocalChange()
            try saveTransaction()
        }
    }

    public func deleteSubscription(id: UUID) throws {
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let object = try object(entity: "Subscription", id: id)
            context.delete(object)
            markLocalChange()
            try saveTransaction()
        }
    }

    public func update(_ subscription: Subscription) throws {
        let name = try ValidatedName(subscription.name).value
        _ = try SubscriptionAmount(minorUnits: subscription.amount.minorUnits, currency: subscription.amount.currency)
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let object = try object(entity: "Subscription", id: subscription.id)
            var categoryObject: NSManagedObject?
            if let categoryID = subscription.categoryID {
                let request = NSFetchRequest<NSManagedObject>(entityName: "Category")
                request.predicate = NSPredicate(format: "id == %@", categoryID as CVarArg)
                request.fetchLimit = 1
                guard let resolved = try context.fetch(request).first else { throw LocalStoreError.missingCategory }
                categoryObject = resolved
            }
            object.setValue(name, forKey: "service_name")
            object.setValue(subscription.cycle.rawValue, forKey: "billing_cycle")
            object.setValue(subscription.amount.minorUnits, forKey: "amount")
            object.setValue(subscription.amount.currency.rawValue, forKey: "currency")
            object.setValue(subscription.status.rawValue, forKey: "status")
            object.setValue(categoryObject, forKey: "category")
            object.setValue(Int64(Date().timeIntervalSince1970 * 1_000), forKey: "updated_at")
            markLocalChange()
            try saveTransaction()
        }
    }

    public func updateCategory(id: UUID, name: String, color: String) throws -> Category {
        let updated = try Category(id: id, name: name, color: color)
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let object = try object(entity: "Category", id: id)
            let request = NSFetchRequest<NSManagedObject>(entityName: "Category")
            request.predicate = NSPredicate(format: "name == %@ AND id != %@", updated.name, id as CVarArg)
            request.fetchLimit = 1
            guard try context.count(for: request) == 0 else { throw LocalStoreError.duplicateCategoryName }
            object.setValue(updated.name, forKey: "name")
            object.setValue(updated.color, forKey: "color")
            markLocalChange()
            try saveTransaction()
        }
        return updated
    }

    public func deleteCategory(id: UUID) throws {
        try context.performAndWait {
            try ensureLocalEditingAllowed()
            let object = try object(entity: "Category", id: id)
            context.delete(object)
            markLocalChange()
            try saveTransaction()
        }
    }

    private func object(entity: String, id: UUID) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: entity)
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        guard let object = try context.fetch(request).first else { throw LocalStoreError.corruptedStore }
        return object
    }

    private func ensureLocalEditingAllowed() throws {
        let operationRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingOperation")
        operationRequest.fetchLimit = 1
        if try context.count(for: operationRequest) > 0 { throw LocalStoreError.sharingOperationInProgress }
        let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "SharingState")
        stateRequest.fetchLimit = 1
        if try context.count(for: stateRequest) > 0 { throw LocalStoreError.sharedDataReadOnly }
    }

    private func readCategoriesInContext() throws -> [Category] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Category")
        request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
        return try context.fetch(request).map { row in
            guard let id = row.value(forKey: "id") as? UUID,
                  let name = row.value(forKey: "name") as? String,
                  let color = row.value(forKey: "color") as? String else { throw LocalStoreError.corruptedStore }
            return try Category(id: id, name: name, color: color)
        }
    }

    private func readSubscriptionsInContext() throws -> [Subscription] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Subscription")
        request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
        return try context.fetch(request).map { row in
            guard let id = row.value(forKey: "id") as? UUID,
                  let name = row.value(forKey: "service_name") as? String,
                  let cycleRaw = row.value(forKey: "billing_cycle") as? String,
                  let cycle = BillingCycle(rawValue: cycleRaw),
                  let currencyRaw = row.value(forKey: "currency") as? String,
                  let currency = Currency(rawValue: currencyRaw),
                  let statusRaw = row.value(forKey: "status") as? String,
                  let status = SubscriptionStatus(rawValue: statusRaw) else { throw LocalStoreError.corruptedStore }
            let amount = try SubscriptionAmount(minorUnits: row.value(forKey: "amount") as? Int64 ?? -1, currency: currency)
            let category = row.value(forKey: "category") as? NSManagedObject
            let categoryID = category?.value(forKey: "id") as? UUID
            return Subscription(id: id, name: name, cycle: cycle, amount: amount, categoryID: categoryID, status: status)
        }
    }

    private func deleteSharingUploadRowsInContext() throws {
        for entityName in ["SharingOperation", "SharingUploadCategory", "SharingUploadSubscription", "SharingUploadChunk"] {
            let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
            for row in try context.fetch(request) { context.delete(row) }
        }
    }

    private func deleteAllObjects(entityName: String) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
        for object in try context.fetch(request) { context.delete(object) }
    }

    private func deleteSharingRevisions(entityName: String) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
        for object in try context.fetch(request) {
            object.setValue(nil, forKey: "server_revision")
        }
    }

    private func insertDefaultCategoriesInContext() {
        for entry in DefaultCategories.all {
            let category = NSEntityDescription.insertNewObject(forEntityName: "Category", into: context)
            category.setValue(UUID(), forKey: "id")
            category.setValue(entry.name, forKey: "name")
            category.setValue(entry.color, forKey: "color")
        }
    }

    private static func canonicalUUID(_ value: String) -> UUID? {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return nil }
        return uuid
    }

    private static func optionalCanonicalUUID(_ value: String?) throws -> UUID? {
        guard let value else { return nil }
        guard let uuid = canonicalUUID(value) else { throw LocalStoreError.corruptedStore }
        return uuid
    }

    private func markLocalChange() {
        let request = NSFetchRequest<NSManagedObject>(entityName: "AppSettings")
        request.fetchLimit = 1
        if let settings = try? context.fetch(request).first {
            settings.setValue(true, forKey: "has_local_user_changes")
        }
    }

    private func saveTransaction() throws {
        do {
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func isLocalDate(_ value: String) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value) else { return false }
        return formatter.string(from: date) == value
    }

    private static func loadModel() throws -> NSManagedObjectModel {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: LocalStore.self)
        #endif
        guard let url = bundle.url(forResource: "SubscriptionStore", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: url) else {
            throw LocalStoreError.corruptedStore
        }
        return model
    }

    private static func excludeStoreFilesFromBackup(at storeURL: URL, fileManager: FileManager) throws {
        for url in [storeURL, URL(fileURLWithPath: storeURL.path + "-wal"), URL(fileURLWithPath: storeURL.path + "-shm")] {
            if fileManager.fileExists(atPath: url.path) { try excludeFromBackup(url) }
        }
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }
}
