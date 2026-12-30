import Foundation
import GRDB

public struct Account: Equatable, Sendable, Codable {
    public var organizationId: String
    public var memberId: String

    public init(organizationId: String, memberId: String) {
        (self.organizationId, self.memberId) = (organizationId, memberId)
    }
}

public enum SyncResult: Equatable, Sendable {
    case synced
    case offline
    case failed(String)
}

public struct SyncReport: Equatable, Sendable {
    public var result: SyncResult
    /// Human-readable notes about entries shortened to remove an overlap.
    public var notices: [String] = []
}

/// Owns the outbox and the API client. One sync runs at a time.
public actor SyncEngine {
    public static let historyWindow: TimeInterval = 30 * 24 * 3600

    private let store: Store
    private let api: APIClient
    private let account: Account
    private let now: @Sendable () -> Date
    private var current: Task<SyncReport, Never>?

    public init(store: Store, api: APIClient, account: Account, now: @escaping @Sendable () -> Date = { Date() }) {
        (self.store, self.api, self.account, self.now) = (store, api, account, now)
    }

    /// Ping, refresh the catalog if asked, pull, resolve conflicts, then replay the outbox.
    public func sync(refreshCatalog: Bool = false) async -> SyncReport {
        while let running = current { _ = await running.value }
        // The task clears `current` itself, so a waiter never sees a finished one and spins.
        let task = Task {
            let report = await run(refreshCatalog: refreshCatalog)
            current = nil
            return report
        }
        current = task
        return await task.value
    }

    private func run(refreshCatalog: Bool) async -> SyncReport {
        var notices: [String] = []
        do {
            _ = try await api.me()
            if refreshCatalog { try await refresh() }
            // A second round covers the other Mac starting a timer between our pull and push.
            for attempt in 1...2 {
                notices += try await pull()
                do {
                    try await push()
                    break
                } catch APIError.rejected(_, APIError.stillRunningKey, _) where attempt == 1 {
                    continue
                }
            }
            let failures = try store.failedOps()
            if let failure = failures.first?.failure { return SyncReport(result: .failed(failure), notices: notices) }
            return SyncReport(result: .synced, notices: notices)
        } catch APIError.unreachable {
            return SyncReport(result: .offline, notices: notices)
        } catch {
            return SyncReport(result: .failed(error.localizedDescription), notices: notices)
        }
    }

    private func refresh() async throws {
        let clients = try await api.clients(organization: account.organizationId)
        let projects = try await api.projects(organization: account.organizationId)
        try store.replaceCatalog(clients: clients, projects: projects)
    }

    private func pull() async throws -> [String] {
        // Reach back far enough to cover everything still unsent or running.
        var from = now().addingTimeInterval(-Self.historyWindow).wholeSeconds
        let unsent = Set(try store.pendingOps().map(\.entryId))
        if let oldest = try store.entries().first(where: { $0.end == nil || unsent.contains($0.id) })?.start {
            from = min(from, oldest.addingTimeInterval(-24 * 3600))
        }
        let to = now().addingTimeInterval(2 * 24 * 3600).wholeSeconds

        let remote = try await api.entries(organization: account.organizationId, member: account.memberId,
                                           from: from, to: to)
        var active = try await api.activeEntry()
        if let other = active, other.organizationId != account.organizationId { active = nil }

        let adjusted = try store.write { db in
            try Reconciler.merge(db, remote: remote, active: active, from: from, to: to)
            return try Reconciler.resolveOverlaps(db, from: from)
        }
        return try adjusted.map { e in
            let name = try store.project(e.projectId)?.name ?? "No project"
            let time = e.end!.formatted(date: .omitted, time: .shortened)
            return "“\(name)” now ends at \(time) (overlap with a later timer)"
        }
    }

    private func push() async throws {
        for op in try store.pendingOps() {
            // Re-read: an earlier step may have removed this op.
            guard let seq = op.seq, try store.read({ try OutboxOp.exists($0, key: seq) }),
                  var entry = try store.entry(op.entryId) else {
                _ = try store.write { try OutboxOp.deleteOne($0, key: op.id) }
                continue
            }
            do {
                switch op.kind {
                case .create: try await create(&entry)
                case .stop:
                    guard let id = try serverId(of: entry, for: op), let end = entry.end else { continue }
                    try await api.updateEntry(organization: account.organizationId, id: id,
                                              EntryPatch(start: entry.start, end: end))
                case .describe:
                    guard let id = try serverId(of: entry, for: op) else { continue }
                    try await api.updateEntry(organization: account.organizationId, id: id, EntryPatch(note: entry.note))
                case .delete:
                    try await delete(entry)
                    try store.write { try Store.purge($0, entryId: entry.id) }
                    continue
                }
                _ = try store.write { try OutboxOp.deleteOne($0, key: seq) }
            } catch let error as APIError {
                switch error {
                case .rejected(_, let key, _) where key != APIError.stillRunningKey:
                    try fail(op, error.localizedDescription)
                case .notFound:
                    try fail(op, "The entry no longer exists on the server")
                default:
                    throw error // Temporary: keep the queue and its order.
                }
            }
        }
    }

    /// nil means the op was dealt with here (its create failed or is gone).
    private func serverId(of entry: TimeEntry, for op: OutboxOp) throws -> String? {
        if let id = entry.serverId { return id }
        let createFailed = try store.failedOps().contains { $0.entryId == entry.id && $0.kind == .create }
        if createFailed {
            try fail(op, "Depends on an entry the server refused")
        } else {
            _ = try store.write { try OutboxOp.deleteOne($0, key: op.id) }
        }
        return nil
    }

    private func create(_ entry: inout TimeEntry) async throws {
        if entry.serverId == nil && entry.createAttempted {
            entry.serverId = try await lookUp(entry)
            if let id = entry.serverId { try setServerId(id, entry.id) }
        }
        if let id = entry.serverId {
            // Already there: bring it up to date instead of posting again.
            try await api.updateEntry(organization: account.organizationId, id: id, EntryPatch(
                start: entry.end == nil ? nil : entry.start, end: entry.end, note: entry.note))
            return
        }
        try setCreateAttempted(true, entry.id)
        do {
            let created = try await api.createEntry(organization: account.organizationId, NewEntry(
                memberId: account.memberId, projectId: entry.projectId, note: entry.note,
                start: entry.start, end: entry.end, billable: entry.billable))
            try setServerId(created.id, entry.id)
        } catch let error as APIError {
            // A clear refusal means nothing was created.
            if case .rejected = error { try setCreateAttempted(false, entry.id) }
            throw error
        }
    }

    private func delete(_ entry: TimeEntry) async throws {
        var id = entry.serverId
        if id == nil && entry.createAttempted { id = try await lookUp(entry) }
        guard let id else { return }
        do {
            try await api.deleteEntry(organization: account.organizationId, id: id)
        } catch APIError.notFound {
            // Already gone.
        }
    }

    /// Find an entry we may already have created, by member and start time.
    private func lookUp(_ entry: TimeEntry) async throws -> String? {
        let candidates = try await api.entries(organization: account.organizationId, member: account.memberId,
                                               from: entry.start, to: entry.start.addingTimeInterval(1))
        let taken = Set(try store.read { try TimeEntry.fetchAll($0) }.compactMap(\.serverId))
        return candidates.first {
            $0.start == entry.start && $0.projectId == entry.projectId && !taken.contains($0.id)
        }?.id
    }

    // Column-only updates: the user may edit the entry while a request is in flight.
    private func setServerId(_ serverId: String, _ entryId: String) throws {
        _ = try store.write { try TimeEntry.filter(key: entryId).updateAll($0, Column("serverId").set(to: serverId)) }
    }

    private func setCreateAttempted(_ value: Bool, _ entryId: String) throws {
        _ = try store.write { try TimeEntry.filter(key: entryId).updateAll($0, Column("createAttempted").set(to: value)) }
    }

    private func fail(_ op: OutboxOp, _ reason: String) throws {
        _ = try store.write { try OutboxOp.filter(key: op.id).updateAll($0, Column("failure").set(to: reason)) }
    }
}

/// 5 s, 10 s, 20 s … capped at 5 minutes.
public struct Backoff: Sendable {
    private var failures = 0
    public init() {}

    public mutating func next() -> TimeInterval {
        defer { failures += 1 }
        return min(300, 5 * pow(2, Double(min(failures, 10))))
    }

    public mutating func reset() { failures = 0 }
}
