import Foundation

/// What flipping the Timeular to a side does.
public enum SideAction: Codable, Equatable, Sendable {
    case project(String)
    case stop
}

/// Which action belongs to each of the eight sides. A side with no entry does nothing.
public struct SideMap: Codable, Equatable, Sendable {
    public static let sides = 1...8
    public var actions: [Int: SideAction]

    public init(actions: [Int: SideAction] = [:]) { self.actions = actions }

    /// Reported when the tracker stands upright, resting on no side. Always stops the timer.
    public static let upright = 0

    /// The tracker reports one byte: 1–8 for a side, 0 when upright. Anything else is ignored.
    public static func side(fromOrientation byte: UInt8) -> Int? {
        byte == 0 ? upright : sides.contains(Int(byte)) ? Int(byte) : nil
    }

    public subscript(side: Int) -> SideAction? {
        get { actions[side] }
        set { actions[side] = newValue }
    }
}

public enum SideDecision: Equatable, Sendable {
    case ignore
    case start(projectId: String)
    case stop
}

extension SideMap {
    /// Decides what to do for a flip. Flipping to the project that is already running changes nothing.
    public func decision(forSide side: Int, runningProjectId: String?, isRunning: Bool,
                         knownProjects: Set<String>) -> SideDecision {
        if side == Self.upright { return isRunning ? .stop : .ignore }
        switch actions[side] {
        case nil: return .ignore
        case .stop: return isRunning ? .stop : .ignore
        case .project(let id):
            guard knownProjects.contains(id) else { return .ignore }
            return isRunning && runningProjectId == id ? .ignore : .start(projectId: id)
        }
    }
}
