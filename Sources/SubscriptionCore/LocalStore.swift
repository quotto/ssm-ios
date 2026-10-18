import CoreData
import Foundation

public enum LocalStoreError: Error, Equatable, LocalizedError {
    case duplicateCategoryName
    case categoryLimitReached
    case subscriptionLimitReached
    case missingCategory
    case corruptedStore
    case invalidExchangeRate

    public var errorDescription: String? {
        switch self {
        case .duplicateCategoryName: "同じカテゴリ名が登録されています"
        case .categoryLimitReached: "カテゴリは100件まで登録できます"
        case .subscriptionLimitReached: "サブスクリプションは1,000件まで登録できます"
        case .missingCategory: "選択したカテゴリが見つかりません。再読み込みしてください"
        case .corruptedStore: "保存データを読み込めませんでした"
        case .invalidExchangeRate: "為替レートは1以上の整数を入力してください"
        }
    }
}

public final class LocalStore {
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
        context.mergePolicy = NSErrorMergePolicy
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

    @discardableResult
    public func addCategory(name: String, color: String) throws -> Category {
        let category = try Category(name: name, color: color)
        try context.performAndWait {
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
