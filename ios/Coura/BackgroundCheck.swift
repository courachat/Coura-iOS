import Foundation
import BackgroundTasks

// Messages while COURA is closed (Android's "Periodic check" mode, NotifMode.PERIODIC): iOS wakes the
// app now and then (Background App Refresh); for those seconds every account's session reads,
// decrypts and notifies as usual. Instant delivery needs Apple's push service (an Apple developer
// account), like FCM on Android.
enum BackgroundCheck {
    static let id = "org.courachat.coura.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            schedule()
            // Disappearing messages already past their end leave the notification center first.
            Task { @MainActor in Notifier.shared.expire() }
            // The sessions run on their own; they get about 25 s, then the task ends.
            let end = DispatchWorkItem { task.setTaskCompleted(success: true) }
            task.expirationHandler = { end.cancel(); task.setTaskCompleted(success: false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: end)
        }
    }

    // The next wake, at the earliest in 15 minutes (iOS decides when).
    static func schedule() {
        let req = BGAppRefreshTaskRequest(identifier: id)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }
}
