import AppKit
import ServiceManagement
import SwiftUI
import TickCore

@MainActor
final class SettingsWindow {
    private unowned let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) { self.model = model }

    func show() {
        if window?.isVisible != true {
            let host = NSHostingController(rootView: SettingsView(model: model))
            let w = NSWindow(contentViewController: host)
            w.title = "Tick Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    let model: AppModel

    @State private var server = ""
    @State private var token = ""
    @State private var memberships: [Membership] = []
    @State private var memberId = ""
    @State private var message = ""
    @State private var busy = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var idlePrompt = true
    @State private var flipDelay = 2
    /// Bumped when a side changes, because the map lives in UserDefaults, not in view state.
    @State private var sideMapVersion = 0

    var body: some View {
        Form {
            Section("Server") {
                TextField("URL", text: $server, prompt: Text("https://solidtime.example.com"))
                SecureField("API token", text: $token)
                if memberships.count > 1 {
                    Picker("Organization", selection: $memberId) {
                        ForEach(memberships) { Text($0.organizationName).tag($0.id) }
                    }
                } else if let only = memberships.first {
                    LabeledContent("Organization", value: only.organizationName)
                }
                HStack {
                    Button("Test Connection") { Task { await test() } }
                    Button("Save") { Task { await save() } }.keyboardShortcut(.defaultAction)
                    if busy { ProgressView().controlSize(.small) }
                }
                if !message.isEmpty {
                    Text(message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Timeular") {
                LabeledContent("Tracker", value: trackerStatus)
                HStack {
                    if model.tracker.state == .pairing {
                        Button("Cancel") { model.tracker.cancelPairing() }
                        ProgressView().controlSize(.small)
                    } else {
                        Button(model.tracker.isPaired ? "Pair Again" : "Pair Tracker") { model.tracker.beginPairing() }
                    }
                    if model.tracker.isPaired { Button("Forget") { model.tracker.forget() } }
                }
                ForEach(SideMap.sides, id: \.self) { side in
                    Picker(sideLabel(side), selection: sideBinding(side)) {
                        Text("Nothing").tag("")
                        Text("Stop timer").tag("stop")
                        Divider()
                        ForEach(model.projects.filter { !$0.isArchived }) { Text($0.name).tag("p:" + $0.id) }
                    }
                }
                Stepper(value: $flipDelay, in: 0...10) {
                    LabeledContent("Wait before acting", value: flipDelay == 0 ? "No wait" : "\(flipDelay) s")
                }
                .onChange(of: flipDelay) { _, seconds in model.settings.flipDelay = seconds }
                Text("The tracker must stay on a side for the wait before anything happens, so spinning it does nothing; the entry is still dated to the flip. Standing it upright always stops the timer. The side that is up is marked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLaunchAtLogin(on) }
                Toggle("Ask about idle time after sleep or lock", isOn: $idlePrompt)
                    .onChange(of: idlePrompt) { _, on in model.settings.idlePrompt = on }
            }
        }
        .id(sideMapVersion)
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .onAppear {
            server = model.settings.serverURL
            token = TokenStore().read() ?? ""
            memberId = model.settings.account?.memberId ?? ""
            idlePrompt = model.settings.idlePrompt
            flipDelay = model.settings.flipDelay
        }
    }

    private var trackerStatus: String {
        let t = model.tracker
        var text: String
        switch t.state {
        case .unavailable(let why): text = why
        case .notPaired: text = "Not paired. Put it in pairing mode, then Pair Tracker."
        case .pairing: text = "Looking for a tracker in pairing mode…"
        case .connecting:
            text = "Waiting for the tracker… flip it to wake it"
            if let why = t.lastProblem { text += " (\(why))" }
        case .connected: text = "Connected"
        }
        if t.state == .connected, let battery = t.batteryPercent { text += ", battery \(battery)%" }
        return text
    }

    private func sideLabel(_ side: Int) -> String {
        "Side \(side)" + (model.tracker.currentSide == side ? "  ◀ up" : "")
    }

    private func sideBinding(_ side: Int) -> Binding<String> {
        Binding {
            switch model.settings.sideMap[side] {
            case .stop: "stop"
            case .project(let id): "p:" + id
            case nil: ""
            }
        } set: { value in
            var map = model.settings.sideMap
            map[side] = value == "stop" ? .stop : value.hasPrefix("p:") ? .project(String(value.dropFirst(2))) : nil
            model.settings.sideMap = map
            sideMapVersion += 1
        }
    }

    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    @discardableResult
    private func test() async -> URL? {
        guard let url = SolidtimeAPIClient.serverURL(from: server) else {
            message = "Enter an https:// server address."
            return nil
        }
        guard !trimmedToken.isEmpty else {
            message = "Enter an API token (solidtime: Profile → API tokens)."
            return nil
        }
        busy = true
        defer { busy = false }
        do {
            let api = SolidtimeAPIClient(serverURL: url, token: trimmedToken)
            memberships = try await api.memberships()
            guard let first = memberships.first else {
                message = "Connected, but this user belongs to no organization."
                return nil
            }
            if !memberships.contains(where: { $0.id == memberId }) { memberId = first.id }
            message = "Connection OK."
            return url
        } catch {
            memberships = []
            message = error.localizedDescription
            return nil
        }
    }

    private func save() async {
        guard let url = await test(), let membership = memberships.first(where: { $0.id == memberId }) else { return }
        do {
            let account = Account(organizationId: membership.organizationId, memberId: membership.id)
            if try model.apply(serverURL: url.absoluteString, token: trimmedToken, account: account) {
                message = "Saved."
            }
        } catch {
            message = "Could not save: \(error.localizedDescription)"
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        guard on != (SMAppService.mainApp.status == .enabled) else { return }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            message = "Launch at login: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
