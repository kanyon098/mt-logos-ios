// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation
import WidgetKit

// Home-screen widget feed (2026-12-03). The web app (widgetPush() in mtλapp.html) posts a small JSON
// snapshot of this week's key indicators to the "widgetData" bridge; this stores it in the App Group so
// the KIWidget extension can read it, then asks WidgetKit to redraw. Write-only from the app's side:
// nothing here reads or changes any user data, and a bad payload is ignored so the last good copy stays.
enum WidgetBridge {
    private static let suite = "group.com.mtlogos.app"
    private static let key = "mtlogos.ki.snapshot"
    private static let maxBytes = 64 * 1024

    static func store(_ body: Any) {
        guard let s = body as? String, s.utf8.count <= maxBytes,
              let d = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              (obj["v"] as? Int) == 1,
              let goals = obj["goals"] as? [[String: Any]], !goals.isEmpty
        else { return }   // empty or malformed: keep the previous copy
        UserDefaults(suiteName: suite)?.set(s, forKey: key)
        if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
