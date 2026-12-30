import Foundation
import GRDB

public struct Client: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord {
    public var id: String
    public var name: String
    public var isArchived: Bool

    public init(id: String, name: String, isArchived: Bool = false) {
        (self.id, self.name, self.isArchived) = (id, name, isArchived)
    }
}

public struct Project: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord {
    public var id: String
    public var name: String
    public var color: String
    public var clientId: String?
    public var isArchived: Bool
    public var isBillable: Bool

    public init(id: String, name: String, color: String = "#888888", clientId: String? = nil,
                isArchived: Bool = false, isBillable: Bool = false) {
        (self.id, self.name, self.color, self.clientId) = (id, name, color, clientId)
        (self.isArchived, self.isBillable) = (isArchived, isBillable)
    }
}

/// A time entry as this Mac knows it. `id` is local and never changes; `serverId` is
/// assigned by solidtime, which does not accept client-supplied ids.
public struct TimeEntry: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "entry"

    public var id: String
    public var serverId: String?
    public var projectId: String?
    public var note: String
    public var start: Date
    /// nil while the timer is running.
    public var end: Date?
    public var billable: Bool
    public var isDeleted: Bool
    /// Set before the first POST, so a retry looks the entry up instead of posting twice.
    public var createAttempted: Bool
    /// False for entries pulled from the server (started on the other Mac or in the web UI).
    public var startedHere: Bool

    public init(id: String = UUID().uuidString, serverId: String? = nil, projectId: String?, note: String = "",
                start: Date, end: Date? = nil, billable: Bool = false, startedHere: Bool = true) {
        (self.id, self.serverId, self.projectId, self.note) = (id, serverId, projectId, note)
        (self.start, self.end, self.billable, self.startedHere) = (start, end, billable, startedHere)
        (isDeleted, createAttempted) = (false, false)
    }

    public var isRunning: Bool { end == nil && !isDeleted }
}

public struct OutboxOp: Codable, Equatable, Identifiable, Sendable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "outbox"

    public enum Kind: String, Codable, Sendable { case create, stop, describe, delete }

    public var seq: Int64?
    public var entryId: String
    public var kind: Kind
    /// Conflict resolution stops go first: the server rejects a second running entry.
    public var urgent: Bool
    /// Set when the server refused the change for good. Never retried automatically.
    public var failure: String?

    public var id: Int64 { seq ?? 0 }

    public mutating func didInsert(_ inserted: InsertionSuccess) { seq = inserted.rowID }
}

extension Date {
    /// solidtime stores whole seconds.
    public var wholeSeconds: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}
