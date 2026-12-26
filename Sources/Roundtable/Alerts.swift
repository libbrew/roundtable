import AppKit
import RoundtableCore
import UserNotifications

/// Tells the user about the team while they're in another app: a notification, a Dock bounce and a badge.
@MainActor
final class Alerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()
    /// The chat a clicked notification asks for.
    @Published var open: UUID?
    private var waiting = 0
    private var center: UNUserNotificationCenter { .current() }

    func begin() {
        center.delegate = self
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    func handle(_ e: RoomEngine, _ event: RoomEvent) {
        if event == .started {
            // macOS shows its question once; after that this does nothing.
            Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
            return
        }
        guard !NSApp.isActive, let text = Self.text(event, e.room.way) else { return }
        waiting += 1
        NSApp.dockTile.badgeLabel = "\(waiting)"
        NSApp.requestUserAttention(.informationalRequest)
        let c = UNMutableNotificationContent()
        c.title = e.room.title; c.body = text; c.sound = .default
        c.userInfo = ["chat": e.id.uuidString]
        // One per chat: the newest news replaces the last.
        center.add(UNNotificationRequest(identifier: e.id.uuidString, content: c, trigger: nil))
    }

    static func text(_ event: RoomEvent, _ mode: Mode) -> String? {
        switch event {
        case .started: return nil
        case .needsOK(let who): return "\(who) needs your OK to continue."
        case .planReady: return "The plan is ready for you to look at."
        case .finished: return mode == .work ? "The work is finished." : "The build is finished."
        case .replied: return "The team replied."
        case .failed: return "The team ran into a problem and stopped."
        }
    }

    private func clear() {
        waiting = 0
        NSApp.dockTile.badgeLabel = nil
        center.removeAllDeliveredNotifications()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard let id = (r.notification.request.content.userInfo["chat"] as? String).flatMap(UUID.init) else { return }
        await MainActor.run {
            open = id
            // Opening the app again brings its window back if it was closed.
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
        }
    }
}
