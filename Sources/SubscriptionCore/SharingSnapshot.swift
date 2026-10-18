import Foundation

public enum SharingRole: String, Equatable, Sendable {
    case owner = "OWNER"
    case member = "MEMBER"
}

public enum SharingLifecycleState: String, Equatable, Sendable {
    case sharedOwner = "SHARED_OWNER"
    case sharedMember = "SHARED_MEMBER"
    case revocationPending = "REVOCATION_PENDING"
}

public enum SharingSnapshotError: Error, Equatable, LocalizedError {
    case invalidSnapshot

    public var errorDescription: String? { "共有データを検証できませんでした。保存済みデータを維持します" }
}

public struct SharingMemberInput: Equatable, Sendable {
    public let membershipID: String
    public let role: String
    public let label: String

    public init(membershipID: String, role: String, label: String) {
        self.membershipID = membershipID
        self.role = role
        self.label = label
    }
}

public struct SharingSelfMembershipInput: Equatable, Sendable {
    public let membershipID: String
    public let role: String

    public init(membershipID: String, role: String) {
        self.membershipID = membershipID
        self.role = role
    }
}

public struct SharingCategoryInput: Equatable, Sendable {
    public let id: String
    public let name: String
    public let color: String
    public let revision: Int64
    public let createdAt: Int64
    public let updatedAt: Int64

    public init(id: String, name: String, color: String, revision: Int64, createdAt: Int64, updatedAt: Int64) {
        self.id = id
        self.name = name
        self.color = color
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct SharingSubscriptionInput: Equatable, Sendable {
    public let id: String
    public let serviceName: String
    public let billingCycle: String
    public let amount: Int64
    public let currency: String
    public let categoryID: String?
    public let status: String
    public let revision: Int64
    public let createdAt: Int64
    public let updatedAt: Int64

    public init(
        id: String,
        serviceName: String,
        billingCycle: String,
        amount: Int64,
        currency: String,
        categoryID: String?,
        status: String,
        revision: Int64,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.serviceName = serviceName
        self.billingCycle = billingCycle
        self.amount = amount
        self.currency = currency
        self.categoryID = categoryID
        self.status = status
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct SharingSnapshotInput: Equatable, Sendable {
    public let workspaceID: String
    public let workspaceRevision: Int64
    public let members: [SharingMemberInput]
    public let categories: [SharingCategoryInput]
    public let subscriptions: [SharingSubscriptionInput]

    public init(
        workspaceID: String,
        workspaceRevision: Int64,
        members: [SharingMemberInput],
        categories: [SharingCategoryInput],
        subscriptions: [SharingSubscriptionInput]
    ) {
        self.workspaceID = workspaceID
        self.workspaceRevision = workspaceRevision
        self.members = members
        self.categories = categories
        self.subscriptions = subscriptions
    }
}

public struct SharedMember: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let role: SharingRole
    public let label: String
}

public struct SharedCategory: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let color: String
    public let revision: Int64
    public let createdAt: Int64
    public let updatedAt: Int64
}

public struct SharedSubscription: Equatable, Identifiable, Sendable {
    public let item: Subscription
    public let revision: Int64
    public let createdAt: Int64
    public let updatedAt: Int64

    public var id: UUID { item.id }
}

public struct ValidatedSharingSnapshot: Equatable, Sendable {
    public let workspaceID: UUID
    public let workspaceRevision: Int64
    public let members: [SharedMember]
    public let categories: [SharedCategory]
    public let subscriptions: [SharedSubscription]
    public let selfMembershipID: UUID
    public let selfRole: SharingRole
    public let lifecycleState: SharingLifecycleState

    public init(snapshot: SharingSnapshotInput, selfMembership: SharingSelfMembershipInput) throws {
        let workspaceID = try Self.uuid(snapshot.workspaceID)
        guard Self.revision(snapshot.workspaceRevision),
              snapshot.categories.count <= 100,
              snapshot.subscriptions.count <= 1_000,
              (1...3).contains(snapshot.members.count) else {
            throw SharingSnapshotError.invalidSnapshot
        }

        let members = try snapshot.members.map { member -> SharedMember in
            guard let role = SharingRole(rawValue: member.role), Self.validText(member.label, min: 1, max: 30) else {
                throw SharingSnapshotError.invalidSnapshot
            }
            return SharedMember(id: try Self.uuid(member.membershipID), role: role, label: member.label)
        }
        let categories = try snapshot.categories.map { category -> SharedCategory in
            let name = try Self.validatedName(category.name, maximum: 100)
            let normalizedColor = category.color.uppercased()
            guard Category.colors.contains(normalizedColor), Self.revision(category.revision),
                  Self.timestamp(category.createdAt), Self.timestamp(category.updatedAt),
                  category.createdAt <= category.updatedAt else {
                throw SharingSnapshotError.invalidSnapshot
            }
            return SharedCategory(
                id: try Self.uuid(category.id), name: name, color: normalizedColor, revision: category.revision,
                createdAt: category.createdAt, updatedAt: category.updatedAt
            )
        }
        let categoryIDs = Set(categories.map(\.id))
        let subscriptions = try snapshot.subscriptions.map { value -> SharedSubscription in
            guard let cycle = BillingCycle(rawValue: value.billingCycle),
                  let currency = Currency(rawValue: value.currency),
                  let status = SubscriptionStatus(rawValue: value.status),
                  Self.revision(value.revision), Self.timestamp(value.createdAt), Self.timestamp(value.updatedAt),
                  value.createdAt <= value.updatedAt else {
                throw SharingSnapshotError.invalidSnapshot
            }
            let id = try Self.uuid(value.id)
            let categoryID = try value.categoryID.map(Self.uuid)
            guard categoryID == nil || categoryIDs.contains(categoryID!) else {
                throw SharingSnapshotError.invalidSnapshot
            }
            let item = Subscription(
                id: id,
                name: try Self.validatedName(value.serviceName, maximum: 100),
                cycle: cycle,
                amount: try SubscriptionAmount(minorUnits: value.amount, currency: currency),
                categoryID: categoryID,
                status: status
            )
            return SharedSubscription(item: item, revision: value.revision, createdAt: value.createdAt, updatedAt: value.updatedAt)
        }

        let selfID = try Self.uuid(selfMembership.membershipID)
        guard let selfRole = SharingRole(rawValue: selfMembership.role),
              members.filter({ $0.role == .owner }).count == 1,
              members.filter({ $0.id == selfID && $0.role == selfRole }).count == 1,
              Set(members.map(\.id)).count == members.count,
              Set(categories.map(\.id)).count == categories.count,
              Set(categories.map(\.name)).count == categories.count,
              Set(subscriptions.map(\.id)).count == subscriptions.count,
              Self.uniqueAcrossObjects(workspaceID: workspaceID, members: members, categories: categories, subscriptions: subscriptions) else {
            throw SharingSnapshotError.invalidSnapshot
        }
        guard members.map({ $0.id.uuidString.lowercased() }) == members.map({ $0.id.uuidString.lowercased() }).sorted(),
              categories.map({ $0.id.uuidString.lowercased() }) == categories.map({ $0.id.uuidString.lowercased() }).sorted(),
              subscriptions.map({ $0.id.uuidString.lowercased() }) == subscriptions.map({ $0.id.uuidString.lowercased() }).sorted() else {
            throw SharingSnapshotError.invalidSnapshot
        }

        self.workspaceID = workspaceID
        self.workspaceRevision = snapshot.workspaceRevision
        self.members = members
        self.categories = categories
        self.subscriptions = subscriptions
        self.selfMembershipID = selfID
        self.selfRole = selfRole
        lifecycleState = selfRole == .owner ? .sharedOwner : .sharedMember
    }

    private static func uniqueAcrossObjects(
        workspaceID: UUID,
        members: [SharedMember],
        categories: [SharedCategory],
        subscriptions: [SharedSubscription]
    ) -> Bool {
        let identifiers = [workspaceID] + members.map(\.id) + categories.map(\.id) + subscriptions.map(\.id)
        return Set(identifiers).count == identifiers.count
    }

    private static func uuid(_ value: String) throws -> UUID {
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else {
            throw SharingSnapshotError.invalidSnapshot
        }
        return id
    }

    private static func revision(_ value: Int64) -> Bool { (1...9_007_199_254_740_991).contains(value) }
    private static func timestamp(_ value: Int64) -> Bool { (0...9_007_199_254_740_991).contains(value) }

    private static func validText(_ value: String, min: Int, max: Int) -> Bool {
        guard (min...max).contains(value.unicodeScalars.count),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        let scalars = Array(value.unicodeScalars)
        return !CharacterSet.whitespacesAndNewlines.contains(scalars[0])
            && !CharacterSet.whitespacesAndNewlines.contains(scalars[scalars.count - 1])
    }

    private static func validatedName(_ value: String, maximum: Int) throws -> String {
        guard validText(value, min: 1, max: maximum) else { throw SharingSnapshotError.invalidSnapshot }
        return value
    }
}
