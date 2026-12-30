import Foundation
@testable import TickCore

/// In-memory server that enforces solidtime's rules for time entries.
final class MockAPIClient: APIClient, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RemoteEntry] = []
    private var counter = 0

    var online = true
    /// The next create is stored, but the client never hears back.
    var loseNextCreateResponse = false
    var preventOverlap = false
    var refusedProjects: Set<String> = []
    private(set) var log: [String] = []

    var entries: [RemoteEntry] { lock.withLock { stored.sorted { $0.start < $1.start } } }
    var running: [RemoteEntry] { entries.filter { $0.end == nil } }

    func add(_ entry: RemoteEntry) { lock.withLock { stored.append(entry) } }
    func remove(_ id: String) { lock.withLock { stored.removeAll { $0.id == id } } }

    private func reach() throws {
        if !online { throw APIError.unreachable("offline") }
    }

    private static func refused(_ key: String) -> APIError { .rejected(status: 400, key: key, message: key) }

    func me() async throws -> String { try reach(); return "user" }
    func memberships() async throws -> [Membership] { try reach(); return [] }
    func clients(organization: String) async throws -> [Client] { try reach(); return [Client(id: "c1", name: "Acme")] }
    func projects(organization: String) async throws -> [Project] {
        try reach()
        return [Project(id: "p1", name: "Alpha", clientId: "c1", isBillable: true), Project(id: "p2", name: "Beta")]
    }

    func activeEntry() async throws -> RemoteEntry? { try reach(); return running.last }

    func entries(organization: String, member: String, from: Date, to: Date) async throws -> [RemoteEntry] {
        try reach()
        return entries.filter { $0.start >= from && $0.start < to }
    }

    func createEntry(organization: String, _ e: NewEntry) async throws -> RemoteEntry {
        try reach()
        let created = try lock.withLock { () throws -> RemoteEntry in
            if let p = e.projectId, refusedProjects.contains(p) {
                throw APIError.rejected(status: 422, key: nil, message: "The project is invalid.")
            }
            if e.end == nil && stored.contains(where: { $0.end == nil }) { throw Self.refused(APIError.stillRunningKey) }
            try checkOverlap(start: e.start, end: e.end, except: nil)
            counter += 1
            let entry = RemoteEntry(id: "s\(counter)", organizationId: organization, projectId: e.projectId,
                                    note: e.note, start: e.start, end: e.end, billable: e.billable)
            stored.append(entry)
            log.append("create \(entry.projectId ?? "-")")
            return entry
        }
        if loseNextCreateResponse {
            loseNextCreateResponse = false
            throw APIError.unreachable("connection lost")
        }
        return created
    }

    func updateEntry(organization: String, id: String, _ patch: EntryPatch) async throws {
        try reach()
        try lock.withLock {
            guard let i = stored.firstIndex(where: { $0.id == id }) else { throw APIError.notFound }
            var e = stored[i]
            if let start = patch.start { e.start = start }
            if let end = patch.end { e.end = end }
            if let note = patch.note { e.note = note }
            if patch.end != nil { try checkOverlap(start: e.start, end: e.end, except: id) }
            stored[i] = e
            log.append("update \(id)" + (patch.end != nil ? " end" : "") + (patch.note != nil ? " note" : ""))
        }
    }

    func deleteEntry(organization: String, id: String) async throws {
        try reach()
        try lock.withLock {
            guard stored.contains(where: { $0.id == id }) else { throw APIError.notFound }
            stored.removeAll { $0.id == id }
            log.append("delete \(id)")
        }
    }

    /// Mirrors TimeEntryController::assertNoOverlap.
    private func checkOverlap(start: Date, end: Date?, except: String?) throws {
        guard preventOverlap else { return }
        for o in stored where o.id != except {
            let coversStart = o.end.map { $0 > start && o.start < start } ?? false
            let coversEnd = end.map { end in o.end.map { o.start < end && $0 > end } ?? false } ?? false
            let inside = end.map { end in o.end.map { o.start >= start && $0 <= end } ?? false } ?? false
            if coversStart || coversEnd || inside { throw Self.refused("overlapping_time_entry") }
        }
    }
}

/// 09:00 UTC on a fixed day, plus minutes.
func at(_ minutes: Int) -> Date {
    Date(timeIntervalSince1970: 1_798_448_400 + Double(minutes) * 60)
}

let testAccount = Account(organizationId: "org", memberId: "member")

/// One computer: its own database, sharing the server with the others.
@MainActor
struct Mac {
    let store: Store
    let timer: TimerController
    let engine: SyncEngine

    init(_ server: APIClient, path: String? = nil, account: Account = testAccount,
         now: @escaping @Sendable () -> Date = { at(600) }) throws {
        store = try Store(path: path)
        timer = TimerController(store: store)
        engine = SyncEngine(store: store, api: server, account: account, now: now)
    }

    @discardableResult
    func sync() async -> SyncReport {
        let report = await engine.sync(refreshCatalog: true)
        timer.reload()
        return report
    }

    func pending() throws -> Int { try store.pendingOps().count }
}
