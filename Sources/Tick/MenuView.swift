import SwiftUI
import TickCore

struct MenuView: View {
    let model: AppModel

    var body: some View {
        timerSection
        Divider()
        projectSection
        Divider()
        statusSection
        Divider()
        Button("Open solidtime Dashboard") { model.openDashboard() }.keyboardShortcut("d")
        Button("Settings…") { model.showSettings() }.keyboardShortcut(",")
        Button("Quit Tick") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    @ViewBuilder private var timerSection: some View {
        if let running = model.timer.running {
            let elapsed = formatDuration(model.now.timeIntervalSince(running.start))
            Button("Stop — \(label(running)) (\(elapsed))") { model.timer.stop() }
            Button("Edit Note…") { model.askForNote(running, title: "What are you doing?") }
            Button("Discard This Timer") { model.timer.delete(entryId: running.id) }
        } else if let last = model.lastEntry {
            Button("Resume Last: \(label(last))") { model.resumeLast() }
        } else {
            Text("No timer running")
        }
        if let error = model.timer.lastError { Text(error) }
    }

    @ViewBuilder private var projectSection: some View {
        let active = model.projects.filter { !$0.isArchived }.sorted(by: byName)
        let clients = model.clients.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if active.isEmpty {
            Text("No projects yet")
        }
        ForEach(clients) { client in
            let own = active.filter { $0.clientId == client.id }
            if !own.isEmpty {
                Menu(client.name) { projectButtons(own) }
            }
        }
        let orphans = active.filter { p in !clients.contains { $0.id == p.clientId } }
        if !orphans.isEmpty {
            Menu("No client") { projectButtons(orphans) }
        }
    }

    private func projectButtons(_ projects: [Project]) -> some View {
        ForEach(projects) { project in
            Button {
                model.startFromMenu(projectId: project.id)
            } label: {
                Image(nsImage: StatusImage.dot(project.color))
                Text(project.name)
            }
        }
    }

    @ViewBuilder private var statusSection: some View {
        Text("Today: \(formatDuration(model.todayTotal))")
        Text(model.statusText)
        ForEach(model.notices, id: \.self) { Text($0) }
        if !model.notices.isEmpty {
            Button("Dismiss Notices") { model.clearNotices() }
        }
        if !model.failures.isEmpty {
            Menu("Refused Changes (\(model.failures.count))") {
                ForEach(Array(model.failures.enumerated()), id: \.offset) { Text($0.element) }
                Divider()
                Button("Retry") { model.retryFailed() }
                Button("Discard Them") { model.discardFailed() }
            }
        }
        Button("Sync Now") { model.requestSync(refreshCatalog: true) }.disabled(!model.isConfigured)
    }

    private func byName(_ a: Project, _ b: Project) -> Bool {
        a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    private func label(_ entry: TimeEntry) -> String {
        let name = model.projectName(entry.projectId)
        let line = entry.note.replacingOccurrences(of: "\n", with: " ")
        let note = line.count > 40 ? line.prefix(40) + "…" : Substring(line)
        return note.isEmpty ? name : "\(name) · \(note)"
    }
}
