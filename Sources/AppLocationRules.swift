// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import CoreLocation
import CryptoKit
import FamilyControls
import Foundation
import ManagedSettings
import UIKit

/* Per-app LOCATION rules (2026-11-26, Kanyon): "if I am inside this radius I CAN use this app" or "I CANNOT use this
   app". See LocationRule / AppBlockRule.locationAllows in AppBlockingRules.swift for the model and the combine rule
   (time rule AND location rule must both allow; unknown location stays blocked).

   2026-12-09 (build 78, wake-ups put back 2026-12-27, see below): NO background location. The "Always" request and the geofences (region monitoring) are gone, so iOS no longer
   shows "Switchback has been using your location in the background". Location is read with "While Using" access only: one fix each time
   Switchback opens or comes to the front, and when a rule is saved. Between those checks the last answer (inside or outside) is kept.
   Apps whose location state is unknown (permission off, nothing determined yet) stay shielded. Saved rules are untouched.
   Cooldown/session tiers are not re-evaluated here; the time windows, the period budget and the clock-tamper flag are.

   2026-12-27 (Kanyon's bug: "the app isnt letting me do always allow location acess ... if i have a location lock on, it wont apply
   unless i open the app"): background wake-ups are BACK. One geofence (CLCircularRegion, wake-up ring never under
   LocationRule.regionFloorMeters) per app with a location rule; iOS wakes Switchback when the phone crosses it, even when Switchback is
   closed. Needs "Always" access (Info.plist key NSLocationAlwaysAndWhenInUseUsageDescription, project.yml). No location background mode:
   region monitoring does not need one. Asked in two steps: While Using first, then Always once. iOS shows its own occasional
   "using your location in the background" reminder while Always is on; apps cannot hide it. UNCOMPILED. */
extension Notification.Name {
    /// 2026-12-30: a place reading finished (or failed); the rule screen redraws its "why" lines.
    static let mtPlaceChecked = Notification.Name("mtlogos.placeChecked")
}

final class LocationRuleMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = LocationRuleMonitor()

    private let manager = CLLocationManager()
    private let store = ManagedSettingsStore()
    private var askedAlways = false
    /// 2026-12-30: one fresh-fix retry after an old cached reading (see didUpdateLocations).
    private var staleRetries = 0
    /// iOS limit: 20 monitored regions per app (Apple, CLLocationManager region monitoring). Nothing else in this app uses regions.
    static let maxRings = 20

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest   // 2026-12-06: small zones (50 ft) need a sharp fix
    }

    /// True when iOS will deliver region events while Switchback is closed (Always access).
    var hasAlwaysAccess: Bool { manager.authorizationStatus == .authorizedAlways }
    /// 2026-12-29: Precise Location off for Switchback. A reduced fix can be off by kilometres (far rougher than any circle)
    /// and iOS gives no ring events, so every place rule counts as unknown (blocked) until Precise Location is back on.
    var isReducedAccuracy: Bool { manager.accuracyAuthorization == .reducedAccuracy }
    /// For the App rules screen: location is on but Precise Location is off.
    var needsPreciseLocation: Bool {
        let s = manager.authorizationStatus
        return (s == .authorizedWhenInUse || s == .authorizedAlways) && isReducedAccuracy
    }

    /// nil when the token cannot be encoded: that rule gets no ring (never a shared id), and the GPS fix still decides it.
    private func regionId(_ token: ApplicationToken) -> String? {
        guard let data = try? JSONEncoder().encode(token), !data.isEmpty else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        var wantedIds = Set<String>()
        // Ask only while Switchback is on screen: a request made during a background launch shows nothing and can use up iOS's one Always prompt.
        if !wanted.isEmpty, UIApplication.shared.applicationState != .background {
            let s = manager.authorizationStatus
            if s == .notDetermined { manager.requestWhenInUseAuthorization() }
            else if s == .authorizedWhenInUse, !askedAlways { askedAlways = true; manager.requestAlwaysAuthorization() }
        }
        if CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) {
            // iOS watches at most 20 rings per app. With more location rules, ring the 20 nearest the last known fix (no fix: a stable
            // order by ring id). The rest have no wake-up, so their last answer is cleared (unknown = blocked) until the next fix decides them.
            let here = manager.location
            func edge(_ l: LocationRule) -> Double {
                guard let here else { return 0 }
                return here.distance(from: CLLocation(latitude: l.lat, longitude: l.lng)) - l.radiusMeters
            }
            var ordered: [(token: ApplicationToken, loc: LocationRule, id: String)] = []
            for (t, r) in wanted {
                guard let loc = r.location, let id = regionId(t) else { continue }
                ordered.append((token: t, loc: loc, id: id))
            }
            ordered.sort { a, b in edge(a.loc) != edge(b.loc) ? edge(a.loc) < edge(b.loc) : a.id < b.id }
            let chosen = Array(ordered.prefix(Self.maxRings))
            wantedIds = Set(chosen.map { $0.id })
            for item in ordered.dropFirst(Self.maxRings) { rulesStore.setLocationInside(nil, for: item.token) }
            // Stop the rings that are no longer wanted BEFORE starting new ones, so a full set of 20 never blocks a new ring.
            for r in manager.monitoredRegions where !wantedIds.contains(r.identifier) { manager.stopMonitoring(for: r) }
            for item in chosen {
                let loc = item.loc, id = item.id
                let center = CLLocationCoordinate2D(latitude: loc.lat, longitude: loc.lng)
                // 2026-12-29 (Kanyon: "tighten the map pin. To be precise."): no slack on any ring. iOS rings are never under ~100 m
                // (regionFloorMeters) and are rough, so a ring only WAKES Switchback for a loosening move; a GPS fix decides it (handle()).
                let base = loc.radiusMeters
                let radius = min(max(base, LocationRule.regionFloorMeters), min(manager.maximumRegionMonitoringDistance, 20000))
                if let existing = manager.monitoredRegions.first(where: { $0.identifier == id }) as? CLCircularRegion,
                   existing.center.latitude == center.latitude, existing.center.longitude == center.longitude, existing.radius == radius {
                    manager.requestState(for: existing)
                } else {
                    let region = CLCircularRegion(center: center, radius: radius, identifier: id)
                    region.notifyOnEntry = true
                    region.notifyOnExit = true
                    manager.startMonitoring(for: region)
                    manager.requestState(for: region)
                }
            }
        }
        // Rings for removed rules (or every ring, when no rule has a place) are stopped.
        for r in manager.monitoredRegions where !wantedIds.contains(r.identifier) { manager.stopMonitoring(for: r) }
        guard !wanted.isEmpty else { return }
        let s = manager.authorizationStatus
        if s == .authorizedWhenInUse || s == .authorizedAlways { manager.requestLocation() }
        // Location turned off for Switchback: no answer can be trusted any more, so every place counts as unknown (blocked).
        let untrusted = s == .denied || s == .restricted || isReducedAccuracy
        if untrusted { for (token, _) in wanted { rulesStore.setLocationInside(nil, for: token) } }
        for (token, _) in wanted { reconcile(token) }
        // 2026-12-29 (checker): reconcile(token) touches only the app shield; the full pass also re-blocks each rule's website half.
        // 2026-12-30: always run it, so each app's block-screen reason (ShieldReconciler) matches what was just applied.
        ShieldReconciler.reconcile(store)
    }

    private func token(forRegion id: String) -> ApplicationToken? {
        AppBlockingRulesStore.shared.loadAll().first(where: { $0.value.location != nil && regionId($0.key) == id })?.key
    }

    /// A ring event. 2026-12-29 (precise pin): a ring is rough and never under ~100 m, so it may only TIGHTEN on its own. Moves that
    /// tighten (leaving an allowed zone, entering a blocked zone) are stored at once; moves that would loosen (entering an allowed zone,
    /// leaving a blocked zone) keep the current answer and ask for a GPS fix, which decides (didUpdateLocations).
    private func handle(_ region: CLRegion, inside: Bool?) {
        guard let token = token(forRegion: region.identifier) else { return }
        if isReducedAccuracy {
            AppBlockingRulesStore.shared.setLocationInside(nil, for: token)   // Precise Location off: unknown (blocked)
        } else if let inside, let loc = AppBlockingRulesStore.shared.rule(for: token).location {
            if inside != loc.allowInside {
                AppBlockingRulesStore.shared.setLocationInside(inside, for: token)   // tightens: outside an allowed zone, inside a blocked one
                AppBlockingRulesStore.shared.setPlaceNote(source: "ring", accuracy: nil, for: token)
            }
            // 2026-12-30 (Kanyon's Instagram case: in the time window, place rule still "outside"): EVERY ring answer is followed by a GPS fix,
            // and the fix has the last word. Before, a ring "outside" for an allowed zone was stored with no fix asked for, so a rough or late
            // ring answer (sync() asks the ring state on every foreground) could overwrite a good GPS "inside" and stay until the next fix.
            // If this fix fails or comes back stale, the ring's tightening answer stays (fails closed, never loosens).
            manager.requestLocation()
        }
        reconcile(token)
        ShieldReconciler.reconcile(store)   // also the rule's website half (reconcile above only touches the app shield)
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
        if rule.budgetMinutes != nil, rulesStore.limitStillFired(for: token) { return false }
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return rule.unlockWindows.contains { $0.contains(minuteOfDay: m) }
    }

    // MARK: - CLLocationManagerDelegate

    /// One fresh fix decides inside or outside for every rule, both ways. Allowed zone (2026-12-29, precise pin): inside only when the fix is
    /// inside the circle AND sharp (error no bigger than the circle, or 30 m for small ones); rougher = not known (blocked), or outside when
    /// clearly outside even with the error (2026-12-30). Same strictness as unlock places.
    /// Blocked zone: no slack, and when the fix is too rough to be sure we are outside, the zone counts as inside (the app stays blocked).
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last, fix.horizontalAccuracy >= 0 else { return }
        // 2026-12-29: a reduced (approximate) fix never decides a place: every place rule goes unknown (blocked), like a failed reading.
        if isReducedAccuracy {
            defer { NotificationCenter.default.post(name: .mtPlaceChecked, object: nil) }
            let rulesStore = AppBlockingRulesStore.shared
            var changed = false
            for (token, rule) in rulesStore.loadAll() where rule.location != nil && rulesStore.locationInside(for: token) != nil {
                rulesStore.setLocationInside(nil, for: token)
                changed = true
            }
            if changed { ShieldReconciler.reconcile(store) }
            return
        }
        // 2026-12-30: an old cached reading never decides a place (it may be from somewhere else). requestLocation() is one-shot,
        // so ask once more for a fresh one; the screen is told "checked" only when a reading really decided (or the retry also failed).
        if abs(fix.timestamp.timeIntervalSinceNow) > 120 {
            if staleRetries < 1 { staleRetries += 1; manager.requestLocation() }
            else { staleRetries = 0; NotificationCenter.default.post(name: .mtPlaceChecked, object: nil) }
            return
        }
        staleRetries = 0
        defer { NotificationCenter.default.post(name: .mtPlaceChecked, object: nil) }
        // 2026-12-02: remember when and how exactly we last knew where the phone was (numbers only), so a later bug can be told apart from a stale fix.
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set("fixAge0 acc=\(Int(fix.horizontalAccuracy))m", forKey: "mtlogos.loc.lastFix")
        let rulesStore = AppBlockingRulesStore.shared
        var changed = false
        for (token, rule) in rulesStore.loadAll() {
            guard let l = rule.location else { continue }
            let d = fix.distance(from: CLLocation(latitude: l.lat, longitude: l.lng))
            let acc = max(fix.horizontalAccuracy, 0)
            let inside: Bool?
            if l.allowInside {
                let sharp = acc <= max(l.radiusMeters, 30)
                // 2026-12-30: a reading too rough to tell (could be inside) is "not known" (still blocked), not "outside", so the screen
                // says the truth. Clearly outside even allowing for the error stays "outside".
                if sharp { inside = d <= l.radiusMeters }
                else if (d - acc) > l.radiusMeters { inside = false }
                else { inside = nil }
                rulesStore.setPlaceNote(source: inside == nil ? "rough" : "gps", accuracy: acc, for: token)
            } else {
                inside = (d - acc) <= l.radiusMeters   // 2026-12-29 (checker): error not capped; if you could be inside, it stays blocked
                let sure = (d - acc) > l.radiusMeters || acc <= max(l.radiusMeters, 30)
                rulesStore.setPlaceNote(source: sure ? "gps" : "rough", accuracy: acc, for: token)
            }
            if rulesStore.locationInside(for: token) != inside {
                rulesStore.setLocationInside(inside, for: token)
                changed = true
            }
        }
        if changed { ShieldReconciler.reconcile(store) }
    }

    // 2026-12-27: failures are remembered (error code and time only, no position) so a later "rule did not apply" can be traced.
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        staleRetries = 0   // 2026-12-30: the next old reading gets its one retry again
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set("fixFail code=\((error as NSError).code) t=\(Int(Date().timeIntervalSince1970))", forKey: "mtlogos.loc.lastFail")
        NotificationCenter.default.post(name: .mtPlaceChecked, object: nil)   // 2026-12-30: the rule screen stops waiting
    }
    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set("ringFail code=\((error as NSError).code) rings=\(manager.monitoredRegions.count) t=\(Int(Date().timeIntervalSince1970))", forKey: "mtlogos.loc.lastRingFail")
        // No ring means no wake-up: forget the last answer (unknown = blocked) until a fix decides it.
        if let region, let token = token(forRegion: region.identifier) {
            AppBlockingRulesStore.shared.setLocationInside(nil, for: token)
            reconcile(token)
            ShieldReconciler.reconcile(store)   // 2026-12-29 (checker): the rule's website half too
        }
    }

    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        switch state {
        case .inside: handle(region, inside: true)
        case .outside: handle(region, inside: false)
        default: handle(region, inside: nil)
        }
    }
    // A ring wake also re-checks the DNS guard (the app is awake in the background anyway), as before build 78.
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { handle(region, inside: true); AppBlocking.shared.checkDnsGuard() }
    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) { handle(region, inside: false); AppBlocking.shared.checkDnsGuard() }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { syncNow() }
}
