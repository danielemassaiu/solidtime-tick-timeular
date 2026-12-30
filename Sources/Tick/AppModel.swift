import AppKit
import Network
import Observation
import TickCore

/// Glue between the core (database, timer, sync) and the UI.
@MainActor @Observable
final class AppModel {
    let store: Store
    let timer: TimerController
    let settings = Settings()
    let tracker = TimeularTracker()

    private(set) var clients: [Client] = []
    private(set) var projects: [Project] = []
    private(set) var lastEntry: TimeEntry?
    private(set) var todayTotal: TimeInterval = 0
    private(set) var pendingCount = 0
    private(set) var failures: [String] = []
    private(set) var syncResult: SyncResult?
    private(set) var syncing = false
    private(set) var notices: [String] = []
    /// Refreshed every few seconds; drives the elapsed time.
    private(set) var now = Date()

    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private var backoff = Backoff()
    @ObservationIgnored private var pendingFlip: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var lastCatalogRefresh = Date.distantPast
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var idleMonitor: IdleMonitor?
    @ObservationIgnored private lazy var prompts = PromptPresenter()
    @ObservationIgnored private lazy var settingsWindow = SettingsWindow(model: self)

    init() {
        do {
            let dir = URL.applicationSupportDirectory.appending(path: "Tick")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            store = try Store(path: dir.appending(path: "tick.sqlite").path)
        } catch {
            // Without the database nothing can be tracked safely; say so instead of losing time.
            let alert = NSAlert()
            alert.messageText = "Tick cannot open its database"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            exit(1)
        }
        timer = TimerController(store: store)
    }

    func launch() {
        timer.onChange = { [weak self] in
            self?.reload()
            self?.requestSync()
        }
        configureEngine()
        reload()

        every(5) { [weak self] in self?.tick() }
        every(300) { [weak self] in self?.requestSync(refreshCatalog: true) }

        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.requestSync() }
        }
        monitor.start(queue: .global(qos: .utility))

        idleMonitor = IdleMonitor(model: self)
        tracker.onSide = { [weak self] side in self?.trackerFlipped(to: side) }
        tracker.start()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.requestSync(refreshCatalog: true)
                self?.tracker.reconnectSaved()
            }
        }

        requestSync(refreshCatalog: true)
        if settings.account == nil { showSettings() }
    }

    private func every(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { action() } }
        RunLoop.main.add(t, forMode: .common)
    }

    private func tick() {
        now = Date()
        reloadTotals()
        idleMonitor?.heartbeat()
    }

    // MARK: - Data for the UI

    func reload() {
        now = Date()
        timer.reload()
        do {
            clients = try store.clients()
            projects = try store.projects()
            lastEntry = try store.lastStoppedEntry()
            pendingCount = Set(try store.pendingOps().map(\.entryId)).count
            failures = try store.failedOps().compactMap(\.failure)
        } catch {
            syncResult = .failed(error.localizedDescription)
        }
        reloadTotals()
    }

    private func reloadTotals() {
        let day = Calendar.current.dateInterval(of: .day, for: now)!
        todayTotal = (try? store.total(from: day.start, to: day.end, now: now)) ?? 0
    }

    func project(_ id: String?) -> Project? { projects.first { $0.id == id } }

    func projectName(_ id: String?) -> String {
        id == nil ? "No project" : project(id)?.name ?? "Unknown project"
    }

    // MARK: - Timer actions

    /// The timer starts right away; the prompt only adds the note afterwards.
    func startFromMenu(projectId: String, at date: Date = Date()) {
        guard let entry = timer.start(projectId: projectId, at: date) else { return }
        askForNote(entry, title: "What are you doing?")
    }

    /// The Timeular was flipped. Acts only once it has stayed on that side for the settle delay,
    /// so spinning it through several sides does nothing. The change is dated to the flip itself.
    func trackerFlipped(to side: Int) {
        pendingFlip?.cancel()
        let flippedAt = Date()
        let delay = settings.flipDelay
        guard delay > 0 else { return applyFlip(side, at: flippedAt) }
        pendingFlip = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { self?.applyFlip(side, at: flippedAt) }
        }
    }

    private func applyFlip(_ side: Int, at date: Date) {
        let decision = settings.sideMap.decision(
            forSide: side, runningProjectId: timer.running?.projectId, isRunning: timer.running != nil,
            knownProjects: Set(projects.filter { !$0.isArchived }.map(\.id)))
        switch decision {
        case .ignore: break
        case .stop: timer.stop(at: date)
        case .start(let id): startFromMenu(projectId: id, at: date)
        }
    }

    func resumeLast() {
        guard let lastEntry else { return }
        timer.start(projectId: lastEntry.projectId, description: lastEntry.note)
    }

    func askForNote(_ entry: TimeEntry, title: String) {
        let suggestions = (try? store.recentNotes(projectId: entry.projectId)) ?? []
        prompts.showNote(title: title, subtitle: projectName(entry.projectId), initial: entry.note,
                         suggestions: suggestions,
                         forget: { [weak self] note in try? self?.store.hideNote(note, projectId: entry.projectId) }) { [weak self] text in
            self?.timer.updateDescription(entryId: entry.id, text: text)
        }
    }

    func offerIdleStop(entry: TimeEntry, since: Date) {
        prompts.showIdle(project: projectName(entry.projectId), since: since) { [weak self] in
            guard let self, self.timer.running?.id == entry.id else { return }
            self.timer.stop(at: since)
        }
    }

    // MARK: - Sync

    func configureEngine() {
        engine = nil
        syncResult = nil
        guard let account = settings.account,
              let url = SolidtimeAPIClient.serverURL(from: settings.serverURL),
              let token = TokenStore().read() else { return }
        engine = SyncEngine(store: store, api: SolidtimeAPIClient(serverURL: url, token: token), account: account)
    }

    var isConfigured: Bool { engine != nil }

    func requestSync(refreshCatalog: Bool = false) {
        retryTask?.cancel()
        guard let engine else { return }
        let refresh = refreshCatalog || Date().timeIntervalSince(lastCatalogRefresh) > 290
        syncing = true
        Task {
            let report = await engine.sync(refreshCatalog: refresh)
            guard engine === self.engine else { return }
            syncing = false
            syncResult = report.result
            if !report.notices.isEmpty { notices = Array((report.notices + notices).prefix(5)) }
            reload()
            if report.result == .synced {
                if refresh { lastCatalogRefresh = Date() }
                backoff.reset()
                // Something was queued while this sync was running.
                if pendingCount > 0 { scheduleRetry(1) }
            } else if pendingCount > 0 {
                scheduleRetry(backoff.next())
            }
        }
    }

    private func scheduleRetry(_ delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { self?.requestSync() }
        }
    }

    var statusText: String {
        let changes = pendingCount == 1 ? "1 change pending" : "\(pendingCount) changes pending"
        if !isConfigured { return "Not set up, open Settings" }
        if syncing { return "Syncing…" }
        switch syncResult {
        case .synced: return pendingCount == 0 ? "Synced" : changes
        case .offline: return pendingCount == 0 ? "Offline" : "Offline — \(changes)"
        case .failed(let why): return "Sync error: \(why)"
        case nil: return "Not synced yet"
        }
    }

    func retryFailed() {
        try? store.retryFailed()
        reload()
        requestSync()
    }

    func discardFailed() {
        try? store.discardFailed()
        reload()
        requestSync()
    }

    func clearNotices() { notices = [] }

    // MARK: - Web

    func openDashboard() {
        guard let url = SolidtimeAPIClient.serverURL(from: settings.serverURL) else { return showSettings() }
        NSWorkspace.shared.open(url.appending(path: "dashboard"))
    }

    // MARK: - Settings

    func showSettings() { settingsWindow.show() }

    /// Returns false if the user backs out because unsent changes would be lost.
    func apply(serverURL: String, token: String, account: Account) throws -> Bool {
        let identity = "\(serverURL)|\(account.organizationId)|\(account.memberId)"
        if let previous = try store.meta("account"), previous != identity {
            let unsent = try store.pendingOps().count + store.failedOps().count
            if unsent > 0 {
                let alert = NSAlert()
                alert.messageText = "Discard unsynced changes?"
                alert.informativeText = "You are switching accounts. Changes not yet sent to the old one will be lost."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Discard and Switch")
                if alert.runModal() == .alertFirstButtonReturn { return false }
            }
            try store.wipe()
        }
        try store.setMeta("account", identity)
        try TokenStore().save(token)
        settings.serverURL = serverURL
        settings.account = account
        lastCatalogRefresh = .distantPast
        notices = []
        configureEngine()
        reload()
        requestSync(refreshCatalog: true)
        return true
    }
}

/// Non-secret preferences. The token is in the Keychain.
struct Settings {
    private let defaults = UserDefaults.standard

    var serverURL: String {
        get { defaults.string(forKey: "serverURL") ?? "" }
        nonmutating set { defaults.set(newValue, forKey: "serverURL") }
    }

    var account: Account? {
        get { defaults.data(forKey: "account").flatMap { try? JSONDecoder().decode(Account.self, from: $0) } }
        nonmutating set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "account") }
    }

    var sideMap: SideMap {
        get { defaults.data(forKey: "sideMap").flatMap { try? JSONDecoder().decode(SideMap.self, from: $0) } ?? SideMap() }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "sideMap") }
    }

    /// Seconds the Timeular must rest on a side before it counts. 0 acts immediately.
    var flipDelay: Int {
        get { defaults.object(forKey: "flipDelay") as? Int ?? 2 }
        nonmutating set { defaults.set(newValue, forKey: "flipDelay") }
    }

    var idlePrompt: Bool {
        get { defaults.object(forKey: "idlePrompt") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "idlePrompt") }
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int(seconds)) / 60
    return String(format: "%d:%02d", minutes / 60, minutes % 60)
}
