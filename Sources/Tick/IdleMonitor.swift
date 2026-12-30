import AppKit
import TickCore

/// Notices when the Mac slept, was locked, or Tick was not running, and offers to
/// end the timer at that moment. State is persisted so it survives a crash or restart.
@MainActor
final class IdleMonitor {
    private static let threshold: TimeInterval = 5 * 60

    private unowned let model: AppModel

    init(model: AppModel) {
        self.model = model

        // At launch: asleep when we quit, or the last sign of life is old.
        let lastAlive = date("lastAlive")
        if date("awaySince") == nil, let lastAlive, Date().timeIntervalSince(lastAlive) > Self.threshold {
            set("awaySince", lastAlive)
        }
        returned()
        heartbeat()

        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observe(workspace, NSWorkspace.willSleepNotification) { $0.left() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.returned() }
        observe(distributed, .init("com.apple.screenIsLocked")) { $0.left() }
        observe(distributed, .init("com.apple.screenIsUnlocked")) { $0.returned() }
    }

    func heartbeat() {
        // Once away, keep the time we left until the user is back.
        if date("awaySince") == nil { set("lastAlive", Date()) }
    }

    private func left() {
        if date("awaySince") == nil { set("awaySince", Date()) }
    }

    private func returned() {
        guard let since = date("awaySince") else { return }
        set("awaySince", nil)
        set("lastAlive", Date())
        // Only timers started on this Mac: sleeping here says nothing about the other one.
        guard model.settings.idlePrompt, let running = model.timer.running, running.startedHere,
              since > running.start, Date().timeIntervalSince(since) >= Self.threshold else { return }
        model.offerIdleStop(entry: running, since: since.wholeSeconds)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor (IdleMonitor) -> Void) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
    }

    private func date(_ key: String) -> Date? {
        (try? model.store.meta(key)).flatMap { $0 }.flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
    }

    private func set(_ key: String, _ value: Date?) {
        try? model.store.setMeta(key, value.map { String($0.timeIntervalSince1970) })
    }
}
