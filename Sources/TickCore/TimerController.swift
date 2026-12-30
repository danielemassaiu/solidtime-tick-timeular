import Foundation
import GRDB
import Observation

/// The only thing that starts or stops timers. The menu uses it now, the Timeular later.
/// Every action is written locally first, then queued for the server; nothing waits on the network.
@MainActor @Observable
public final class TimerController {
    public private(set) var running: TimeEntry?
    public private(set) var lastError: String?

    /// Called after every change, to refresh the UI and kick a sync.
    @ObservationIgnored public var onChange: () -> Void = {}
    @ObservationIgnored private let store: Store

    public init(store: Store) {
        self.store = store
        reload()
    }

    /// Re-read the running timer (after a restart or a sync).
    public func reload() {
        do { running = try store.runningEntry() } catch { lastError = error.localizedDescription }
    }

    /// Stops whatever is running at the same instant and starts a new entry: no gap, no overlap.
    @discardableResult
    public func start(projectId: String?, description: String = "", at date: Date = Date()) -> TimeEntry? {
        let at = date.wholeSeconds
        var entry = TimeEntry(projectId: projectId, note: description, start: at)
        perform { db in
            try Self.stopRunning(db, at: at)
            entry.billable = try projectId.flatMap { try Project.fetchOne(db, key: $0) }?.isBillable ?? false
            try entry.insert(db)
            try Store.enqueue(db, .create, entry.id)
        }
        return running?.id == entry.id ? entry : nil
    }

    public func stop(at date: Date = Date()) {
        perform { try Self.stopRunning($0, at: date.wholeSeconds) }
    }

    public func updateDescription(entryId: String, text: String) {
        perform { db in
            guard var e = try TimeEntry.fetchOne(db, key: entryId), !e.isDeleted else { return }
            try db.execute(sql: "DELETE FROM hiddenNote WHERE projectId = ? AND note = ?",
                           arguments: [e.projectId ?? "", text])
            guard e.note != text else { return }
            e.note = text
            try e.update(db)
            try Store.enqueue(db, .describe, e.id)
        }
    }

    public func delete(entryId: String) {
        perform { db in
            guard var e = try TimeEntry.fetchOne(db, key: entryId) else { return }
            if e.serverId == nil && !e.createAttempted {
                // The server has never heard of it.
                try Store.purge(db, entryId: e.id)
            } else {
                e.isDeleted = true
                try e.update(db)
                try OutboxOp.filter(Column("entryId") == e.id).deleteAll(db)
                try Store.enqueue(db, .delete, e.id)
            }
        }
    }

    private static func stopRunning(_ db: Database, at: Date) throws {
        let open = try TimeEntry.filter(Column("isDeleted") == false && Column("end") == nil).fetchAll(db)
        for var e in open {
            e.end = max(at, e.start)
            try e.update(db)
            try Store.enqueue(db, .stop, e.id)
        }
    }

    private func perform(_ block: (Database) throws -> Void) {
        do {
            try store.write(block)
            lastError = nil
        } catch {
            lastError = "Could not save: \(error.localizedDescription)"
        }
        reload()
        onChange()
    }
}
