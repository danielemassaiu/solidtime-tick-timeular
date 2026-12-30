import Foundation
import Testing
@testable import TickCore

/// Runs against a real solidtime. Creates and deletes entries, so point it only at a throwaway install:
/// TICK_LIVE_URL=http://localhost:18080 TICK_LIVE_TOKEN=… scripts/test.sh
private let environment = ProcessInfo.processInfo.environment

@MainActor
@Suite(.enabled(if: environment["TICK_LIVE_URL"] != nil), .serialized)
struct LiveServerTests {
    @Test func fullRoundTrip() async throws {
        let url = try #require(URL(string: environment["TICK_LIVE_URL"] ?? ""))
        let token = try #require(environment["TICK_LIVE_TOKEN"])
        let api = SolidtimeAPIClient(serverURL: url, token: token)
        _ = try await api.me()
        let membership = try #require(try await api.memberships().first)
        let org = membership.organizationId
        let account = Account(organizationId: org, memberId: membership.id)
        let projects = try await api.projects(organization: org)
        let clients = try await api.clients(organization: org)
        #expect(projects.count > 15, "seed more than one page of projects")
        #expect(!clients.isEmpty)
        let billable = try #require(projects.first { $0.isBillable })
        let plain = try #require(projects.first { !$0.isBillable && !$0.isArchived })

        let now = Date().wholeSeconds
        func ago(_ minutes: Int) -> Date { now.addingTimeInterval(Double(-minutes) * 60) }
        let from = ago(600), to = now.addingTimeInterval(3600)
        func onServer() async throws -> [RemoteEntry] {
            try await api.entries(organization: org, member: membership.id, from: from, to: to).sorted { $0.start < $1.start }
        }
        for old in try await onServer() { try await api.deleteEntry(organization: org, id: old.id) }
        if let active = try await api.activeEntry() { try await api.deleteEntry(organization: org, id: active.id) }
        #expect(try await api.activeEntry() == nil)

        let a = try Mac(api, account: account, now: { Date() })
        let b = try Mac(api, account: account, now: { Date() })

        // A starts online; B sees it.
        let first = try #require(a.timer.start(projectId: nil, at: ago(120)))
        #expect(await a.sync().result == .synced)
        await b.sync()
        #expect(b.timer.running?.start == ago(120))
        a.timer.delete(entryId: first.id)
        #expect(await a.sync().result == .synced)
        await b.sync()
        #expect(b.timer.running == nil)

        // Catalog arrived with the first sync, so billable follows the project.
        let entry = try #require(a.timer.start(projectId: billable.id, description: "alpha", at: ago(100)))
        a.timer.start(projectId: plain.id, at: ago(80))
        a.timer.updateDescription(entryId: entry.id, text: "alpha, edited")
        #expect(await a.sync().result == .synced)
        var server = try await onServer()
        #expect(server.map(\.start) == [ago(100), ago(80)])
        #expect(server.map(\.end) == [ago(80), nil])
        #expect(server.first?.note == "alpha, edited")

        // Both Macs offline-style: B starts later, syncs first, then A's later switch.
        await b.sync()
        b.timer.start(projectId: billable.id, description: "from B", at: ago(50))
        a.timer.start(projectId: billable.id, description: "from A", at: ago(20))
        #expect(await b.sync().result == .synced)
        #expect(await a.sync().result == .synced)
        #expect(await b.sync().result == .synced)
        server = try await onServer()
        #expect(server.map(\.end) == [ago(80), ago(50), ago(20), nil])
        #expect(b.timer.running?.note == "from A")

        a.timer.stop(at: ago(5))
        a.timer.updateDescription(entryId: try #require(try a.store.lastStoppedEntry()).id, text: "")
        #expect(await a.sync().result == .synced)
        server = try await onServer()
        #expect(server.last?.end == ago(5))
        #expect(server.last?.note == "")
        #expect(try a.pending() == 0)
    }
}
