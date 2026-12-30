import Foundation
import Testing
@testable import TickCore

@MainActor
@Suite struct OutboxTests {
    @Test func replaysInTheOrderThingsHappened() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        server.online = false
        mac.timer.start(projectId: "p1", at: at(0))
        mac.timer.start(projectId: "p2", at: at(30))
        mac.timer.stop(at: at(45))
        #expect(await mac.sync().result == .offline)
        #expect(try mac.store.pendingOps().map(\.kind) == [.create, .stop, .create, .stop])

        server.online = true
        #expect(await mac.sync().result == .synced)
        #expect(server.log == ["create p1", "update s1 end", "create p2", "update s2 end"])
        #expect(server.entries.map(\.end) == [at(30), at(45)])
        #expect(try mac.pending() == 0)
    }

    @Test func switchingLeavesNoGapAndNoOverlap() throws {
        let mac = try Mac(MockAPIClient())
        mac.timer.start(projectId: "p1", at: at(0).addingTimeInterval(0.7))
        mac.timer.start(projectId: "p2", at: at(10).addingTimeInterval(0.2))
        let entries = try mac.store.entries()
        #expect(entries[0].end == entries[1].start)
        #expect(entries[0].start == at(0))
    }

    @Test func offlineStartThenOnlineStop() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        server.online = false
        mac.timer.start(projectId: "p1", description: "train", at: at(0))
        await mac.sync()
        server.online = true
        await mac.sync()
        #expect(server.running.count == 1)
        mac.timer.stop(at: at(60))
        await mac.sync()
        #expect(server.entries.map(\.start) == [at(0)])
        #expect(server.entries.map(\.end) == [at(60)])
        #expect(server.entries.map(\.note) == ["train"])
    }

    @Test func retriedCreateNeverDuplicates() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        mac.timer.start(projectId: "p1", at: at(0))
        mac.timer.stop(at: at(5))
        server.loseNextCreateResponse = true
        #expect(await mac.sync().result == .offline)
        await mac.sync()
        #expect(server.entries.count == 1)
        #expect(try mac.store.entries().count == 1)
        #expect(try mac.pending() == 0)
    }

    @Test func retriedRunningCreateNeverDuplicates() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        let entry = try #require(mac.timer.start(projectId: "p1", at: at(0)))
        server.loseNextCreateResponse = true
        await mac.sync()
        mac.timer.updateDescription(entryId: entry.id, text: "after the loss")
        mac.timer.stop(at: at(5))
        await mac.sync()
        #expect(server.entries.count == 1)
        #expect(server.entries[0].note == "after the loss")
        #expect(server.entries[0].end == at(5))
        #expect(try mac.store.entries().count == 1)
    }

    @Test func retryLooksUpEvenWhenThePullMissedIt() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        mac.timer.start(projectId: "p1", at: at(0))
        mac.timer.stop(at: at(5))
        server.loseNextCreateResponse = true
        await mac.sync()
        // A crash after the POST leaves exactly this state: attempted, no server id.
        #expect(try mac.store.entries()[0].createAttempted)
        #expect(try mac.store.entries()[0].serverId == nil)
        await mac.sync()
        #expect(server.entries.count == 1)
    }

    @Test func refusedChangeIsSurfacedNotRetried() async throws {
        let server = MockAPIClient()
        server.refusedProjects = ["p1"]
        let mac = try Mac(server)
        mac.timer.start(projectId: "p1", at: at(0))
        mac.timer.start(projectId: "p2", at: at(10))
        #expect(await mac.sync().result == .failed("The project is invalid."))
        #expect(server.entries.map(\.projectId) == ["p2"], "later changes still go through")
        #expect(try mac.pending() == 0)
        #expect(try mac.store.failedOps().count == 2, "the create, and the stop that depends on it")
        #expect(try mac.store.entries().count == 2, "the local entry is kept")

        server.refusedProjects = []
        try mac.store.retryFailed()
        #expect(await mac.sync().result == .synced)
        #expect(server.entries.map(\.end) == [at(10), nil])
    }

    @Test func discardingARefusedEntryRemovesIt() async throws {
        let server = MockAPIClient()
        server.refusedProjects = ["p1"]
        let mac = try Mac(server)
        mac.timer.start(projectId: "p1", at: at(0))
        await mac.sync()
        try mac.store.discardFailed()
        #expect(try mac.store.entries().isEmpty)
        #expect(await mac.sync().result == .synced)
    }

    @Test func deletingBeforeAndAfterSync() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        let unsent = try #require(mac.timer.start(projectId: "p1", at: at(0)))
        mac.timer.delete(entryId: unsent.id)
        #expect(try mac.pending() == 0)

        let sent = try #require(mac.timer.start(projectId: "p2", at: at(1)))
        await mac.sync()
        mac.timer.delete(entryId: sent.id)
        #expect(mac.timer.running == nil)
        await mac.sync()
        #expect(server.entries.isEmpty)
        #expect(try mac.store.entries().isEmpty)
    }

    @Test func runningTimerSurvivesARestart() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "tick-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let server = MockAPIClient()
        server.online = false
        do {
            let before = try Mac(server, path: path)
            before.timer.start(projectId: "p1", description: "survivor", at: at(0))
        }
        let after = try Mac(server, path: path)
        #expect(after.timer.running?.note == "survivor")
        #expect(after.timer.running?.start == at(0))
        #expect(try after.pending() == 1)
        server.online = true
        after.timer.stop(at: at(20))
        await after.sync()
        #expect(server.entries.map(\.end) == [at(20)])
    }

    @Test(.timeLimit(.minutes(1))) func overlappingSyncRequestsAllFinish() async throws {
        let server = MockAPIClient()
        let mac = try Mac(server)
        mac.timer.start(projectId: "p1", at: at(0))
        let engine = mac.engine
        await withTaskGroup(of: SyncResult.self) { group in
            for _ in 0..<20 { group.addTask { await engine.sync().result } }
            for await result in group { #expect(result == .synced) }
        }
        #expect(server.entries.count == 1)
    }

    @Test func removedSuggestionsStayHiddenUntilTypedAgain() throws {
        let mac = try Mac(MockAPIClient())
        mac.timer.start(projectId: "p1", description: "typo", at: at(0))
        let entry = try #require(mac.timer.start(projectId: "p1", description: "review", at: at(10)))
        try mac.store.hideNote("typo", projectId: "p1")
        #expect(try mac.store.recentNotes(projectId: "p1") == ["review"])
        #expect(try mac.store.entries().map(\.note) == ["typo", "review"], "entries keep their notes")
        mac.timer.updateDescription(entryId: entry.id, text: "typo")
        #expect(try mac.store.recentNotes(projectId: "p1") == ["typo"])
    }

    @Test func totalsClipToTheDay() throws {
        let mac = try Mac(MockAPIClient())
        mac.timer.start(projectId: "p1", at: at(0))
        mac.timer.stop(at: at(60))
        #expect(try mac.store.total(from: at(30), to: at(1000), now: at(90)) == 30 * 60)
    }

    @Test func backoffGrowsAndCaps() {
        var backoff = Backoff()
        #expect([backoff.next(), backoff.next(), backoff.next()] == [5, 10, 20])
        for _ in 0..<20 { _ = backoff.next() }
        #expect(backoff.next() == 300)
        backoff.reset()
        #expect(backoff.next() == 5)
    }
}

@MainActor
@Suite struct TwoMacTests {
    let server = MockAPIClient()

    @Test func timerFromTheOtherMacShowsUpHere() async throws {
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", description: "from A", at: at(0))
        await a.sync()
        await b.sync()
        #expect(b.timer.running?.note == "from A")
        #expect(b.timer.running?.startedHere == false)

        b.timer.stop(at: at(15))
        await b.sync()
        await a.sync()
        #expect(a.timer.running == nil)
        #expect(try a.store.entries().map(\.end) == [at(15)])
    }

    /// Both start while offline. Whoever syncs first, the later start keeps running.
    @Test(arguments: [true, false])
    func laterStartWins(earlierSyncsFirst: Bool) async throws {
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        b.timer.start(projectId: "p2", at: at(30))
        for mac in earlierSyncsFirst ? [a, b, a] : [b, a, b] {
            #expect(await mac.sync().result == .synced)
        }
        #expect(server.entries.map(\.projectId) == ["p1", "p2"])
        #expect(server.entries.map(\.end) == [at(30), nil])
        #expect(a.timer.running?.projectId == "p2")
        #expect(b.timer.running?.projectId == "p2")
    }

    @Test func offlineStoppedEntryIsTrimmedByALaterRunningOne() async throws {
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        a.timer.stop(at: at(60))
        b.timer.start(projectId: "p2", at: at(30))
        await b.sync()
        let report = await a.sync()
        #expect(server.entries.map(\.end) == [at(30), nil])
        #expect(report.notices.count == 1)
    }

    @Test func runningOfflineEntryMeetsALaterFinishedOne() async throws {
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        b.timer.start(projectId: "p2", at: at(30))
        b.timer.stop(at: at(40))
        await b.sync()
        await a.sync()
        #expect(server.entries.map(\.end) == [at(30), at(40)])
        #expect(a.timer.running == nil)
        #expect(server.entries.count == 2, "neither is dropped")
    }

    @Test func serverAllowsNoOverlapsAtAll() async throws {
        server.preventOverlap = true
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        a.timer.stop(at: at(60))
        b.timer.start(projectId: "p2", at: at(30))
        b.timer.stop(at: at(90))
        #expect(await b.sync().result == .synced)
        #expect(await a.sync().result == .synced)
        #expect(server.entries.map(\.end) == [at(30), at(90)])
    }

    @Test func offlineStopKeepsTheEarlierStopFromTheOtherMac() async throws {
        let a = try Mac(server), b = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        await a.sync()
        await b.sync()
        b.timer.stop(at: at(10))
        await b.sync()
        a.timer.stop(at: at(50))
        await a.sync()
        #expect(server.entries.map(\.end) == [at(10)])
        #expect(try a.store.entries().map(\.end) == [at(10)])
    }

    @Test func noteTypedOfflineSurvivesARemoteStop() async throws {
        let a = try Mac(server), b = try Mac(server)
        let entry = try #require(a.timer.start(projectId: "p1", at: at(0)))
        await a.sync()
        await b.sync()
        b.timer.stop(at: at(10))
        await b.sync()
        a.timer.updateDescription(entryId: entry.id, text: "written on A")
        await a.sync()
        #expect(server.entries.map(\.note) == ["written on A"])
        #expect(server.entries.map(\.end) == [at(10)])
    }

    @Test func deletionElsewhereIsMirrored() async throws {
        let a = try Mac(server)
        a.timer.start(projectId: "p1", at: at(0))
        await a.sync()
        server.remove("s1")
        await a.sync()
        #expect(a.timer.running == nil)
        #expect(try a.store.entries().isEmpty)
    }

    @Test func overlapsMadeOnPurposeInTheWebUIAreLeftAlone() async throws {
        for (id, start, end) in [("w1", 0, 60), ("w2", 30, 90)] {
            server.add(RemoteEntry(id: id, organizationId: "org", projectId: "p1", note: "", start: at(start),
                                   end: at(end), billable: false))
        }
        let a = try Mac(server)
        await a.sync()
        await a.sync()
        #expect(server.log.isEmpty)
        #expect(try a.store.entries().map(\.end) == [at(60), at(90)])
    }

    @Test func otherMacStartsBetweenPullAndPush() async throws {
        let racing = RacingClient(server: server)
        let a = try Mac(racing)
        a.timer.start(projectId: "p1", at: at(30))
        #expect(await a.sync().result == .synced)
        #expect(server.entries.map(\.end) == [at(30), nil])
    }
}

/// Another Mac's running entry appears just before our first create.
private final class RacingClient: APIClient, @unchecked Sendable {
    let server: MockAPIClient
    var raced = false
    init(server: MockAPIClient) { self.server = server }

    func createEntry(organization: String, _ entry: NewEntry) async throws -> RemoteEntry {
        if !raced {
            raced = true
            server.add(RemoteEntry(id: "other", organizationId: organization, projectId: "p2", note: "", start: at(0),
                                   end: nil, billable: false))
        }
        return try await server.createEntry(organization: organization, entry)
    }
    func me() async throws -> String { try await server.me() }
    func memberships() async throws -> [Membership] { [] }
    func clients(organization: String) async throws -> [Client] { try await server.clients(organization: organization) }
    func projects(organization: String) async throws -> [Project] { try await server.projects(organization: organization) }
    func activeEntry() async throws -> RemoteEntry? { try await server.activeEntry() }
    func entries(organization: String, member: String, from: Date, to: Date) async throws -> [RemoteEntry] {
        try await server.entries(organization: organization, member: member, from: from, to: to)
    }
    func updateEntry(organization: String, id: String, _ patch: EntryPatch) async throws {
        try await server.updateEntry(organization: organization, id: id, patch)
    }
    func deleteEntry(organization: String, id: String) async throws {
        try await server.deleteEntry(organization: organization, id: id)
    }
}

@Suite struct ServerAddressTests {
    @Test func normalises() {
        for text in ["solidtime.example.com", " https://solidtime.example.com/ ", "https://solidtime.example.com/api/v1"] {
            #expect(SolidtimeAPIClient.serverURL(from: text)?.absoluteString == "https://solidtime.example.com")
        }
        #expect(SolidtimeAPIClient.serverURL(from: "http://solidtime.example.com") == nil)
        #expect(SolidtimeAPIClient.serverURL(from: "") == nil)
    }
}
