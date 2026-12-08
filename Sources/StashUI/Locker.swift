import AppKit

/// Автоблокировка: бездействие (NSEvent), сон и блокировка экрана. Плюс триггеры автозапроса Touch ID.
@MainActor
final class Locker {
    private unowned let model: AppModel
    private var lastActivity = Date.now

    init(model: AppModel) {
        self.model = model
        NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.touch()
                self?.model.touchIDTrigger(.onActivity)
            }
            return event
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIdle() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.touchIDTrigger(.onReturn) }
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification)
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))
    }

    func touch() { lastActivity = .now }

    private func checkIdle() {
        let minutes = model.autolockMinutes
        guard minutes > 0, Date.now.timeIntervalSince(lastActivity) >= Double(minutes) * 60 else { return }
        model.lock(auto: true)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.lockOnSleep else { return }
                self.model.lock(auto: true)
            }
        }
    }
}
