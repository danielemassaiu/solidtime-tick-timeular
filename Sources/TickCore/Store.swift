import Foundation
import GRDB

/// The local SQLite database: the source of truth for the UI.
public final class Store: Sendable {
    private let queue: DatabaseQueue

    /// Pass nil for an in-memory database.
    public init(path: String?) throws {
        queue = try path.map { try DatabaseQueue(path: $0) } ?? DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "client") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("isArchived", .boolean).notNull()
            }
            try db.create(table: "project") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("color", .text).notNull()
                t.column("clientId", .text)
                t.column("isArchived", .boolean).notNull()
                t.column("isBillable", .boolean).notNull()
            }
            try db.create(table: "entry") { t in
                t.primaryKey("id", .text)
                t.column("serverId", .text).unique()
                t.column("projectId", .text)
                t.column("note", .text).notNull()
                t.column("start", .datetime).notNull().indexed()
                t.column("end", .datetime)
                t.column("billable", .boolean).notNull()
                t.column("isDeleted", .boolean).notNull()
                t.column("createAttempted", .boolean).notNull()
                t.column("startedHere", .boolean).notNull()
            }
            try db.create(table: "outbox") { t in
                t.autoIncrementedPrimaryKey("seq")
                t.column("entryId", .text).notNull().indexed()
                t.column("kind", .text).notNull()
                t.column("urgent", .boolean).notNull()
                t.column("failure", .text)
            }
            try db.create(table: "meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }
        migrator.registerMigration("v2") { db in
            // Suggestions removed by the user. Entries keep their notes.
            try db.create(table: "hiddenNote") { t in
                t.column("projectId", .text).notNull()
                t.column("note", .text).notNull()
                t.primaryKey(["projectId", "note"])
            }
        }
        try migrator.migrate(queue)
    }

    public func read<T>(_ block: (Database) throws -> T) throws -> T { try queue.read(block) }
    public func write<T>(_ block: (Database) throws -> T) throws -> T { try queue.write(block) }

    // MARK: - Entries

    public func entry(_ id: String) throws -> TimeEntry? {
        try read { try TimeEntry.fetchOne($0, key: id) }
    }

    /// All entries that are not deleted, oldest first.
    public func entries() throws -> [TimeEntry] {
        try read { try TimeEntry.filter(Column("isDeleted") == false).order(Column("start")).fetchAll($0) }
    }

    public func runningEntry() throws -> TimeEntry? {
        try read {
            try TimeEntry.filter(Column("isDeleted") == false && Column("end") == nil)
                .order(Column("start").desc).fetchOne($0)
        }
    }

    public func lastStoppedEntry() throws -> TimeEntry? {
        try read {
            try TimeEntry.filter(Column("isDeleted") == false && Column("end") != nil)
                .order(Column("start").desc).fetchOne($0)
        }
    }

    public func total(from: Date, to: Date, now: Date) throws -> TimeInterval {
        let overlapping = try read {
            try TimeEntry.filter(Column("isDeleted") == false && Column("start") < to
                && (Column("end") == nil || Column("end") > from)).fetchAll($0)
        }
        return overlapping.reduce(0) { sum, e in
            sum + max(0, min(e.end ?? now, to).timeIntervalSince(max(e.start, from)))
        }
    }

    /// Distinct earlier notes for a project, newest first, without the hidden ones.
    public func recentNotes(projectId: String?, limit: Int = 50) throws -> [String] {
        var seen = Set(try read {
            try String.fetchAll($0, sql: "SELECT note FROM hiddenNote WHERE projectId = ?", arguments: [projectId ?? ""])
        })
        return try entries().reversed()
            .filter { $0.projectId == projectId && !$0.note.isEmpty && seen.insert($0.note).inserted }
            .prefix(limit).map(\.note)
    }

    /// Stop suggesting a note for this project (on this Mac). Typing and saving it again brings it back.
    public func hideNote(_ note: String, projectId: String?) throws {
        try write {
            try $0.execute(sql: "INSERT OR IGNORE INTO hiddenNote (projectId, note) VALUES (?, ?)",
                           arguments: [projectId ?? "", note])
        }
    }

    // MARK: - Catalog

    public func clients() throws -> [Client] { try read { try Client.fetchAll($0) } }
    public func projects() throws -> [Project] { try read { try Project.fetchAll($0) } }
    public func project(_ id: String?) throws -> Project? {
        guard let id else { return nil }
        return try read { try Project.fetchOne($0, key: id) }
    }

    public func replaceCatalog(clients: [Client], projects: [Project]) throws {
        try write { db in
            try Client.deleteAll(db)
            try Project.deleteAll(db)
            for c in clients { try c.insert(db) }
            for p in projects { try p.insert(db) }
        }
    }

    // MARK: - Outbox

    /// Replay order: urgent first, then the order in which the changes were made.
    public func pendingOps() throws -> [OutboxOp] {
        try read {
            try OutboxOp.filter(Column("failure") == nil)
                .order(Column("urgent").desc, Column("seq")).fetchAll($0)
        }
    }

    public func failedOps() throws -> [OutboxOp] {
        try read { try OutboxOp.filter(Column("failure") != nil).order(Column("seq")).fetchAll($0) }
    }

    public func retryFailed() throws {
        _ = try write { try OutboxOp.updateAll($0, Column("failure").set(to: nil)) }
    }

    /// Give up on refused changes. Entries the server never accepted are removed here too.
    public func discardFailed() throws {
        try write { db in
            for op in try OutboxOp.filter(Column("failure") != nil).fetchAll(db) {
                if let e = try TimeEntry.fetchOne(db, key: op.entryId), e.serverId == nil {
                    try Self.purge(db, entryId: e.id)
                } else {
                    try op.delete(db)
                }
            }
        }
    }

    static func enqueue(_ db: Database, _ kind: OutboxOp.Kind, _ entryId: String, urgent: Bool = false) throws {
        var op = OutboxOp(entryId: entryId, kind: kind, urgent: urgent)
        try op.insert(db)
    }

    static func purge(_ db: Database, entryId: String) throws {
        try OutboxOp.filter(Column("entryId") == entryId).deleteAll(db)
        try TimeEntry.deleteOne(db, key: entryId)
    }

    // MARK: - Meta

    public func meta(_ key: String) throws -> String? {
        try read { try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]) }
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        try write { db in
            if let value {
                try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, value])
            } else {
                try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
            }
        }
    }

    /// Used when switching to a different server or account.
    public func wipe() throws {
        try write { db in
            for table in ["client", "project", "entry", "outbox", "meta", "hiddenNote"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
    }
}
