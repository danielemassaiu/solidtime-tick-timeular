import Foundation
import GRDB

/// Merges server state into the local database and applies the two-Mac rules.
enum Reconciler {
    /// `remote` must be every entry of the member with `from <= start < to`.
    static func merge(_ db: Database, remote: [RemoteEntry], active: RemoteEntry?, from: Date, to: Date) throws {
        var all = remote
        if let active, !all.contains(where: { $0.id == active.id }) { all.append(active) }

        for r in all {
            var local = try TimeEntry.filter(Column("serverId") == r.id).fetchOne(db)
            if local == nil {
                // A create whose response never arrived.
                local = try TimeEntry
                    .filter(Column("serverId") == nil && Column("createAttempted") == true && Column("start") == r.start)
                    .fetchAll(db)
                    .first { $0.projectId == r.projectId }
                local?.serverId = r.id
            }
            guard var e = local else {
                try TimeEntry(serverId: r.id, projectId: r.projectId, note: r.note, start: r.start,
                              end: r.end, billable: r.billable, startedHere: false).insert(db)
                continue
            }
            let dirty = Set(try OutboxOp.filter(Column("entryId") == e.id).fetchAll(db).map(\.kind))
            if dirty.contains(.delete) { try e.update(db); continue }

            if !dirty.contains(.create) && !dirty.contains(.describe) { e.note = r.note }
            if dirty.contains(.create) || dirty.contains(.stop) {
                // Both sides may have stopped it: the earlier stop can never cause an overlap.
                e.end = [e.end, r.end].compactMap { $0 }.min()
            } else {
                e.end = r.end
            }
            if !dirty.contains(.create) {
                (e.start, e.projectId, e.billable) = (r.start, r.projectId, r.billable)
            }
            try e.update(db)
        }

        // Synced entries that vanished from the server were deleted elsewhere.
        let seen = Set(all.map(\.id))
        let inWindow = try TimeEntry
            .filter(Column("serverId") != nil && Column("start") >= from && Column("start") < to)
            .fetchAll(db)
        for e in inWindow where !seen.contains(e.serverId!) {
            let ops = try OutboxOp.filter(Column("entryId") == e.id).fetchAll(db)
            if ops.isEmpty || ops.contains(where: { $0.kind == .delete }) {
                try Store.purge(db, entryId: e.id)
            }
        }
    }

    /// Later start wins: an earlier entry is stopped where the next one begins.
    /// Only touches pairs involving an unsent local change (or two running entries), so overlaps
    /// someone made on purpose in the web UI are left alone. Returns what was adjusted.
    static func resolveOverlaps(_ db: Database, from: Date) throws -> [TimeEntry] {
        let ops = try OutboxOp.filter(Column("failure") == nil).fetchAll(db)
        let unsentTimes = Set(ops.filter { $0.kind == .create || $0.kind == .stop }.map(\.entryId))
        let unsentCreates = Set(ops.filter { $0.kind == .create }.map(\.entryId))

        var entries = try TimeEntry
            .filter(Column("isDeleted") == false && (Column("start") >= from || Column("end") == nil))
            .fetchAll(db)
        // On identical starts the entry already on the server counts as the earlier one.
        entries.sort {
            ($0.start, unsentCreates.contains($0.id) ? 1 : 0, $0.id) < ($1.start, unsentCreates.contains($1.id) ? 1 : 0, $1.id)
        }

        var adjusted: [TimeEntry] = []
        for i in entries.indices {
            var e = entries[i]
            for next in entries[(i + 1)...] {
                if let end = e.end, end <= next.start { continue }
                if next.end == next.start { continue }
                let involvesLocalChange = unsentTimes.contains(e.id) || unsentTimes.contains(next.id)
                guard involvesLocalChange || (e.end == nil && next.end == nil) else { continue }

                e.end = next.start
                try e.update(db)
                // Without a serverId the pending create sends the corrected end itself.
                if e.serverId != nil { try Store.enqueue(db, .stop, e.id, urgent: true) }
                adjusted.append(e)
                break
            }
        }
        return adjusted
    }
}
