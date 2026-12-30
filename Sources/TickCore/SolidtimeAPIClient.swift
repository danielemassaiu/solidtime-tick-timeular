import Foundation

/// solidtime REST API v1. TLS is validated by the system; the token is never logged.
public final class SolidtimeAPIClient: APIClient, Sendable {
    private let base: URL
    private let token: String
    private let session: URLSession

    /// `serverURL` is the address of the web UI, e.g. https://solidtime.example.com
    public init(serverURL: URL, token: String, configuration: URLSessionConfiguration = .ephemeral) {
        base = serverURL.appendingPathComponent("api/v1")
        self.token = token
        configuration.timeoutIntervalForRequest = 10
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    /// Accepts "solidtime.example.com" or "https://solidtime.example.com/". Plain http is refused: it would leak the token.
    public static func serverURL(from text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/api/v1") { s.removeLast("/api/v1".count) }
        guard let url = URL(string: s), url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    public func me() async throws -> String {
        let user: DataWrapper<IdDTO> = try await get("users/me")
        return user.data.id
    }

    public func memberships() async throws -> [Membership] {
        let list: [MembershipDTO] = try await getPaged("users/me/memberships")
        return list.map { Membership(id: $0.id, organizationId: $0.organization.id, organizationName: $0.organization.name) }
    }

    public func clients(organization: String) async throws -> [Client] {
        let list: [ClientDTO] = try await getPaged("organizations/\(organization)/clients", [("archived", "all")])
        return list.map { Client(id: $0.id, name: $0.name, isArchived: $0.is_archived) }
    }

    public func projects(organization: String) async throws -> [Project] {
        let list: [ProjectDTO] = try await getPaged("organizations/\(organization)/projects", [("archived", "all")])
        return list.map {
            Project(id: $0.id, name: $0.name, color: $0.color, clientId: $0.client_id,
                    isArchived: $0.is_archived, isBillable: $0.is_billable)
        }
    }

    public func activeEntry() async throws -> RemoteEntry? {
        do {
            let result: DataWrapper<EntryDTO> = try await get("users/me/time-entries/active")
            return try result.data.model()
        } catch APIError.notFound {
            return nil
        }
    }

    public func entries(organization: String, member: String, from: Date, to: Date) async throws -> [RemoteEntry] {
        var all: [RemoteEntry] = []
        let pageSize = 500
        while true {
            let page: Page<EntryDTO> = try await get("organizations/\(organization)/time-entries", [
                ("member_id", member), ("start", Self.format(from)), ("end", Self.format(to)),
                ("limit", "\(pageSize)"), ("offset", "\(all.count)"),
            ])
            all += try page.data.map { try $0.model() }
            if page.data.count < pageSize { return all }
        }
    }

    public func createEntry(organization: String, _ e: NewEntry) async throws -> RemoteEntry {
        let body: [String: Any] = [
            "member_id": e.memberId,
            "project_id": e.projectId ?? NSNull(),
            "start": Self.format(e.start),
            "end": e.end.map(Self.format) ?? NSNull(),
            "billable": e.billable,
            "description": e.note,
            "tags": [String](),
        ]
        let data = try await send("POST", "organizations/\(organization)/time-entries", body: body)
        return try Self.decode(DataWrapper<EntryDTO>.self, data).data.model()
    }

    public func updateEntry(organization: String, id: String, _ patch: EntryPatch) async throws {
        var body: [String: Any] = [:]
        if let start = patch.start { body["start"] = Self.format(start) }
        if let end = patch.end { body["end"] = Self.format(end) }
        if let note = patch.note { body["description"] = note }
        _ = try await send("PUT", "organizations/\(organization)/time-entries/\(id)", body: body)
    }

    public func deleteEntry(organization: String, id: String) async throws {
        _ = try await send("DELETE", "organizations/\(organization)/time-entries/\(id)")
    }

    // MARK: - Plumbing

    static func format(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    private func get<T: Decodable>(_ path: String, _ query: [(String, String)] = []) async throws -> T {
        try Self.decode(T.self, try await send("GET", path, query: query))
    }

    private func getPaged<T: Decodable>(_ path: String, _ query: [(String, String)] = []) async throws -> [T] {
        var all: [T] = []
        var page = 1
        while true {
            let result: Page<T> = try await get(path, query + [("page", "\(page)")])
            all += result.data
            guard page < (result.meta?.last_page ?? 1) else { return all }
            page += 1
        }
    }

    private func send(_ method: String, _ path: String, query: [(String, String)] = [],
                      body: [String: Any]? = nil) async throws -> Data {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse("not HTTP") }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw APIError.unauthorized
        case 404: throw APIError.notFound
        case 408, 429, 500...: throw APIError.server(http.statusCode)
        case 400, 409, 422:
            let error = try? JSONDecoder().decode(ErrorDTO.self, from: data)
            throw APIError.rejected(status: http.statusCode, key: error?.key,
                                    message: error?.message ?? "Rejected (\(http.statusCode))")
        default: throw APIError.badResponse("status \(http.statusCode). Check the server URL")
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw APIError.badResponse("could not read the data. Check the server URL") }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

private struct DataWrapper<T: Decodable>: Decodable { let data: T }
private struct Page<T: Decodable>: Decodable {
    struct Meta: Decodable { let last_page: Int? }
    let data: [T]
    let meta: Meta?
}
private struct IdDTO: Decodable { let id: String }
private struct ErrorDTO: Decodable { let key: String?; let message: String? }
private struct MembershipDTO: Decodable {
    struct Org: Decodable { let id: String; let name: String }
    let id: String
    let organization: Org
}
private struct ClientDTO: Decodable { let id: String; let name: String; let is_archived: Bool }
private struct ProjectDTO: Decodable {
    let id: String, name: String, color: String
    let client_id: String?
    let is_archived: Bool, is_billable: Bool
}
private struct EntryDTO: Decodable {
    let id: String, organization_id: String, start: String
    let end: String?, description: String?, project_id: String?
    let billable: Bool

    func model() throws -> RemoteEntry {
        func date(_ s: String) throws -> Date {
            do { return try Date(s, strategy: .iso8601) }
            catch { throw APIError.badResponse("bad timestamp") }
        }
        return RemoteEntry(id: id, organizationId: organization_id, projectId: project_id, note: description ?? "",
                           start: try date(start), end: try end.map(date), billable: billable)
    }
}
