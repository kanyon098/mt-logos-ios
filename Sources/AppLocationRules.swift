// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import CoreLocation
import FamilyControls
import Foundation
import ManagedSettings

/* Per-app LOCATION rules (2026-11-26, Kanyon): "if I am inside this radius I CAN use this app" or "I CANNOT use this
   app". See LocationRule / AppBlockRule.locationAllows in AppBlockingRules.swift for the model and the combine rule
   (time rule AND location rule must both allow; unknown location stays blocked).

   2026-12-09 (build 78): NO background location. The "Always" request and the geofences (region monitoring) are gone, so iOS no longer
   shows "Switchback has been using your location in the background". Location is read with "While Using" access only: one fix each time
   Switchback opens or comes to the front, and when a rule is saved. Between those checks the last answer (inside or outside) is kept.
   Apps whose location state is unknown (permission off, nothing determined yet) stay shielded. Saved rules are untouched.
   Cooldown/session tiers are not re-evaluated here; the time windows, the period budget and the clock-tamper flag are. */
final class LocationRuleMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = LocationRuleMonitor()

    private let manager = CLLocationManager()
    private let store = ManagedSettingsStore()

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest   // 2026-12-06: small zones (50 ft) need a sharp fix
    }

    /// Call after any rule change and at launch. Safe to call often.
    func sync() {
        DispatchQueue.main.async { self.syncNow() }
    }

    private func syncNow() {
        let rulesStore = AppBlockingRulesStore.shared
        let rules = rulesStore.loadAll()
        let wanted = rules.filter { $0.value.location != nil }
        for (token, rule) in rules where rule.location == nil { rulesStore.setLocationInside(nil, for: token) }
        // 2026-12-09: stop every geofence an older build registered, so nothing keeps using location in the background.
        for r in manager.monitoredRegions { manager.stopMonitoring(for: r) }
        guard !wanted.isEmpty else { return }
        let s = manager.authorizationStatus
        if s == .notDetermined { manager.requestWhenInUseAuthorization() }
        if s == .authorizedWhenInUse || s == .authorizedAlways { manager.requestLocation() }
        for (token, _) in wanted { reconcile(token) }
    }
    /// Re-applies ONE app's shield from the current time rule AND location rule.
    private func reconcile(_ token: ApplicationToken) {
        let rulesStore = AppBlockingRulesStore.shared
        let rule = rulesStore.rule(for: token)
        guard rule.location != nil, !AppBlockingPause.on else { return }
        var apps = store.shield.applications ?? []
        // 2026-12-06: Full block wins over everything (a place kept under it must not lift the shield).
        if !rule.isFullyBlocked && rule.locationAllows(inside: rulesStore.locationInside(for: token)) && timeAllowsNow(rule, token) {
            apps.remove(token)
        } else {
            apps.insert(token)
        }
        store.shield.applications = apps.isEmpty ? nil : apps
    }

    /// The time half of the combine rule. No windows = no time limit (a location-only rule).
    private func timeAllowsNow(_ rule: AppBlockRule, _ token: ApplicationToken) -> Bool {
        if ClockIntegrityGuard.wasTamperedRecently() { return false }
        if rule.unlockWindows.isEmpty { return true }
        let rulesStore = AppBlockingRulesStore.shared
        if rule.budgetMinutes != nil, let fired = rulesStore.thresholdFiredPeriodKey(for: token),
           fired == AppBlockingRulesStore.periodKey(for: rule.budgetPeriod) { return false }
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return rule.unlockWindows.contains { $0.contains(minuteOfDay: m) }
    }

    // MARK: - CLLocationManagerDelegate

    /// One fresh fix decides inside or outside for every rule, both ways. Allowed zone: GPS error counts in the person's favour (same as unlock places).
    /// Blocked zone: no slack, and when the fix is too rough to be sure we are outside, the zone counts as inside (the app stays blocked).
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last, fix.horizontalAccuracy >= 0 else { return }
        // 2026-12-02: remember when and how exactly we last knew where the phone was (numbers only), so a later bug can be told apart from a stale fix.
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set("fixAge0 acc=\(Int(fix.horizontalAccuracy))m", forKey: "mtlogos.loc.lastFix")
        let rulesStore = AppBlockingRulesStore.shared
        var changed = false
        for (token, rule) in rulesStore.loadAll() {
            guard let l = rule.location else { continue }
            let d = fix.distance(from: CLLocation(latitude: l.lat, longitude: l.lng))
            let acc = max(fix.horizontalAccuracy, 0)
            let inside: Bool
            if l.allowInside {
                // build 80: a big allowed zone is never wider than the old 50 m ring (radius + 50) and also needs the fix to agree (acc + 25), exactly as before build 78
                let slack = l.isSmall ? min(acc, 50) : min(50, min(acc, 100) + 25)
                inside = d <= l.radiusMeters + slack
            } else {
                inside = (d - min(acc, 100)) <= l.radiusMeters
            }
            if rulesStore.locationInside(for: token) != inside {
                rulesStore.setLocationInside(inside, for: token)
                changed = true
            }
        }
        if changed { ShieldReconciler.reconcile(store) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { syncNow() }
}
