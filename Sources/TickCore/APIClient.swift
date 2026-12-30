import Foundation

public struct Membership: Equatable, Sendable, Identifiable {
    /// The member id.
    public var id: String
    public var organizationId: String
    public var organizationName: String

    public init(id: String, organizationId: String, organizationName: String) {
        (self.id, self.organizationId, self.organizationName) = (id, organizationId, organizationName)
    }
}

public struct RemoteEntry: Equatable, Sendable {
    public var id: String
    public var organizationId: String
    public var projectId: String?
    public var note: String
    public var start: Date
    public var end: Date?
    public var billable: Bool

    public init(id: String, organizationId: String, projectId: String?, note: String,
                start: Date, end: Date?, billable: Bool) {
        (self.id, self.organizationId, self.projectId, self.note) = (id, organizationId, projectId, note)
        (self.start, self.end, self.billable) = (start, end, billable)
    }
}

public struct NewEntry: Equatable, Sendable {
    public var memberId: String
    public var projectId: String?
    public var note: String
    public var start: Date
    public var end: Date?
    public var billable: Bool
}

/// Only the fields that are set get sent. `start` must accompany `end`.
public struct EntryPatch: Equatable, Sendable {
    public var start: Date?
    public var end: Date?
    public var note: String?

    public init(start: Date? = nil, end: Date? = nil, note: String? = nil) {
        (self.start, self.end, self.note) = (start, end, note)
    }
}

public enum APIError: Error, Equatable, LocalizedError {
    case unreachable(String)
    case unauthorized
    case server(Int)
    case notFound
    /// The server understood and refused; retrying the same request cannot succeed.
    case rejected(status: Int, key: String?, message: String)
    case badResponse(String)

    public static let stillRunningKey = "time_entry_still_running"

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): "Server unreachable: \(why)"
        case .unauthorized: "The server rejected the API token"
        case .server(let code): "Server error \(code)"
        case .notFound: "Not found on the server"
        case .rejected(_, _, let message): message
        case .badResponse(let why): "Unexpected server response: \(why)"
        }
    }
}

public protocol APIClient: Sendable {
    /// Also the reachability ping. Returns the user's id.
    func me() async throws -> String
    func memberships() async throws -> [Membership]
    func clients(organization: String) async throws -> [Client]
    func projects(organization: String) async throws -> [Project]
    func activeEntry() async throws -> RemoteEntry?
    /// The member's entries with `from <= start < to`.
    func entries(organization: String, member: String, from: Date, to: Date) async throws -> [RemoteEntry]
    func createEntry(organization: String, _ entry: NewEntry) async throws -> RemoteEntry
    func updateEntry(organization: String, id: String, _ patch: EntryPatch) async throws
    func deleteEntry(organization: String, id: String) async throws
}
