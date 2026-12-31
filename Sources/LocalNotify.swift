// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation
import UserNotifications

/* "Edit window opens" notification (Kanyon, Dec 30, 2026): one local notification each day at the
   moment the Scheduled unlock (edit window) opens. Opt-in, default OFF, switched in Settings >
   Notifications (mtλapp.html, selfWinNotify*).

   Local, not a server push: the window is only 30 to 300 seconds long, and a minute-by-minute
   server sweep plus Apple's best-effort delivery can land after it has already closed. A local
   calendar trigger fires on the device at the exact minute, with no network.

   The trigger uses the window's own saved time zone, so it follows the same clock the server uses
   to open the window. One fixed identifier: scheduling again replaces the old one, cancel removes it.
   No badge.

   Lock-screen text is fixed here, not taken freely from the page (checker, Dec 30): the title is
   always "Switchback" and the body must be exactly "Your edit window is open now." or
   "Your edit window is open now. It closes at H:MM AM/PM." Anything else is refused.

   A cancel that arrives while a schedule is still waiting on the permission answer wins: every
   cancel bumps cancelGeneration (main thread only), and a schedule that started before it skips
   its add.

   Bridge: messageHandlers.localNotify, body is a JSON string
     {"cmd":"schedule","rid":3,"hour":11,"minute":0,"tz":"America/Denver","body":"..."}
     {"cmd":"cancel","rid":4}   {"cmd":"status","rid":5}
   Reply: window.__localNotifyResult({rid, ok, scheduled, denied, next, error}) */
enum LocalNotify {
    static let identifier = "mtlogos.selfWindowOpen"
    static let title = "Switchback"
    static let shortBody = "Your edit window is open now."
    private static let longBodyPattern = "^Your edit window is open now\\. It closes at \\d{1,2}:\\d{2} [AP]M\\.$"
    /// Read and written on the main thread only (WKScriptMessageHandler calls arrive on main).
    private static var cancelGeneration = 0

    static func allowedBody(_ s: String) -> Bool {
        if s == shortBody { return true }
        return s.range(of: longBodyPattern, options: .regularExpression) != nil
    }

    static func handle(_ raw: String, reply: @escaping ([String: Any]) -> Void) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            reply(["ok": false, "error": "bad request"]); return
        }
        let rid = obj["rid"] ?? NSNull()
        let send: ([String: Any]) -> Void = { r in var out = r; out["rid"] = rid; reply(out) }
        let center = UNUserNotificationCenter.current()
        switch cmd {
        case "cancel":
            cancelGeneration += 1
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            send(["ok": true, "scheduled": false])
        case "status":
            status(reply: send)
        case "schedule":
            guard let hour = obj["hour"] as? Int, let minute = obj["minute"] as? Int,
                  (0...23).contains(hour), (0...59).contains(minute),
                  let tzName = obj["tz"] as? String, let tz = TimeZone(identifier: tzName) else {
                send(["ok": false, "error": "bad time"]); return
            }
            let body = (obj["body"] as? String) ?? ""
            guard allowedBody(body) else { send(["ok": false, "error": "text not allowed"]); return }
            let startedAt = cancelGeneration
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                DispatchQueue.main.async {
                    // A cancel (switch off, sign-out) came in while this was waiting: do not add.
                    guard startedAt == cancelGeneration else { send(["ok": false, "cancelled": true, "scheduled": false]); return }
                    guard granted else {
                        center.removePendingNotificationRequests(withIdentifiers: [identifier])
                        send(["ok": false, "denied": true, "scheduled": false]); return
                    }
                    let content = UNMutableNotificationContent()
                    content.title = title
                    content.body = body
                    content.sound = .default
                    var cal = Calendar(identifier: .gregorian)
                    cal.timeZone = tz
                    var comps = DateComponents()
                    comps.calendar = cal
                    comps.timeZone = tz
                    comps.hour = hour
                    comps.minute = minute
                    comps.second = 0
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                    let req = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
                    center.add(req) { err in
                        DispatchQueue.main.async {
                            if let err = err { send(["ok": false, "error": err.localizedDescription]); return }
                            // A cancel slipped in between add() and this answer: take it back out.
                            if startedAt != cancelGeneration {
                                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                                send(["ok": false, "cancelled": true, "scheduled": false]); return
                            }
                            var out: [String: Any] = ["ok": true, "scheduled": true]
                            if let next = trigger.nextTriggerDate() { out["next"] = ISO8601DateFormatter().string(from: next) }
                            send(out)
                        }
                    }
                }
            }
        default:
            send(["ok": false, "error": "unknown command"])
        }
    }

    private static func status(reply: @escaping ([String: Any]) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let denied = settings.authorizationStatus == .denied
            center.getPendingNotificationRequests { reqs in
                let mine = reqs.first { $0.identifier == identifier }
                var out: [String: Any] = ["ok": true, "denied": denied, "scheduled": mine != nil]
                if let t = mine?.trigger as? UNCalendarNotificationTrigger, let next = t.nextTriggerDate() {
                    out["next"] = ISO8601DateFormatter().string(from: next)
                }
                reply(out)
            }
        }
    }
}
