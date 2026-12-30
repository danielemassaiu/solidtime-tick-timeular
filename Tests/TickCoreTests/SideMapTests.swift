import Foundation
import Testing
@testable import TickCore

@Suite struct SideMapTests {
    @Test func orientationBytes() {
        #expect(SideMap.side(fromOrientation: 0) == SideMap.upright)
        #expect(SideMap.side(fromOrientation: 9) == nil)
        #expect(SideMap.side(fromOrientation: 1) == 1)
        #expect(SideMap.side(fromOrientation: 8) == 8)
    }

    @Test func decisions() {
        var map = SideMap()
        map[1] = .project("a")
        map[2] = .project("gone")
        map[3] = .stop
        let known: Set = ["a", "b"]
        func d(_ side: Int, running: String?, on: Bool) -> SideDecision {
            map.decision(forSide: side, runningProjectId: running, isRunning: on, knownProjects: known)
        }
        #expect(d(1, running: nil, on: false) == .start(projectId: "a"))
        #expect(d(1, running: "b", on: true) == .start(projectId: "a"))
        #expect(d(1, running: "a", on: true) == .ignore)
        #expect(d(2, running: nil, on: false) == .ignore)
        #expect(d(3, running: "a", on: true) == .stop)
        #expect(d(3, running: nil, on: false) == .ignore)
        #expect(d(4, running: nil, on: false) == .ignore)
        #expect(d(SideMap.upright, running: "a", on: true) == .stop)
        #expect(d(SideMap.upright, running: nil, on: false) == .ignore)
    }

    @Test func codableRoundTrip() throws {
        var map = SideMap()
        map[1] = .project("a")
        map[8] = .stop
        let back = try JSONDecoder().decode(SideMap.self, from: JSONEncoder().encode(map))
        #expect(back == map)
    }
}
