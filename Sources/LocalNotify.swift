// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation
import UserNotifications

/* "Edit window opens" notification (Kanyon, Dec 30, 2026): one local notification each day at the
   moment the Scheduled unlock (edit window) opens. Opt-in, default OFF, switched in Settings >
   Notifications (mtλapp.html, selfWinNotify*).

   Local, not a server push: the window is only 30 to 300 seconds long, and a minute-by-minute
   server sweep plus Apple's best-effort delivery can land after it has already closed. A local
   calendar trigger fires on the device at the exact minute, with no network.

   The page sends the title and body (so the wording lives in one place, the web code) and the
   window's own saved time zone, so the trigger follows the same clock the server uses to open the
   window. One fixed identifier: scheduling again replaces the old one, cancel removes it. The text
   never names apps or rules (lock-screen privacy). No badge.

   Bridge: messageHandlers.localNotify, body is a JSON string
     {"cmd":"schedule","hour":11,"minute":0,"tz":"America/Denver","title":"...","body":"..."}
     {"cmd":"cancel"}   {"cmd":"status"}
   Reply: window.__localNotifyResult({ok, scheduled, denied, next, error}) */
enum LocalNotify {
    static let identifier = "mtlogos.selfWindowOpen"

    static func handle(_ raw: String, reply: @escaping ([String: Any]) -> Void) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            reply(["ok": false, "error": "bad request"]); return
        }
        let center = UNUserNotificationCenter.current()
        switch cmd {
        case "cancel":
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            reply(["ok": true, "scheduled": false])
        case "status":
            status(reply: reply)
        case "schedule":
            guard let hour = obj["hour"] as? Int, let minute = obj["minute"] as? Int,
                  (0...23).contains(hour), (0...59).contains(minute),
                  let tzName = obj["tz"] as? String, let tz = TimeZone(identifier: tzName) else {
                reply(["ok": false, "error": "bad time"]); return
            }
            let title = String(((obj["title"] as? String) ?? "Switchback").prefix(60))
            let body = String(((obj["body"] as? String) ?? "").prefix(180))
            guard !body.isEmpty else { reply(["ok": false, "error": "empty text"]); return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else {
                    center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    reply(["ok": false, "denied": true, "scheduled": false]); return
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
                    if let err = err { reply(["ok": false, "error": err.localizedDescription]); return }
                    var out: [String: Any] = ["ok": true, "scheduled": true]
                    if let next = trigger.nextTriggerDate() { out["next"] = ISO8601DateFormatter().string(from: next) }
                    reply(out)
                }
            }
        default:
            reply(["ok": false, "error": "unknown command"])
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
