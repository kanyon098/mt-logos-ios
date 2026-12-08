import CoreLocation
import CryptoKit
import FamilyControls
import Foundation
import ManagedSettings

/* Per-app LOCATION rules (2026-11-26, Kanyon): "if I am inside this radius I CAN use this app" or "I CANNOT use this
   app". See LocationRule / AppBlockRule.locationAllows in AppBlockingRules.swift for the model and the combine rule
   (time rule AND location rule must both allow; unknown location stays blocked).

   HOW IT IS ENFORCED: one geofence (CLCircularRegion) per app that has a location rule. iOS wakes this app in the
   background when the phone enters or leaves a circle (needs "Always" location access; no paid service, no background
   mode entry needed for region monitoring, iOS allows 20 regions per app). Each event stores inside/outside in the App
   Group (read by the monitor extension too) and re-applies that app's shield right away. Apps whose location state is
   unknown (permission off, nothing determined yet) stay shielded. Cooldown/session tiers are not re-evaluated here;
   the time windows, the period budget and the clock-tamper flag are. */
final class LocationRuleMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = LocationRuleMonitor()

    private let manager = CLLocationManager()
    private let store = ManagedSettingsStore()
    private var askedAlways = false

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest   // 2026-12-06: small zones (50 ft) need a sharp fix
    }

    /// True when iOS will deliver region events in the background (Always access).
    var hasAlwaysAccess: Bool { manager.authorizationStatus == .authorizedAlways }

    private func regionId(_ token: ApplicationToken) -> String {
        let data = (try? JSONEncoder().encode(token)) ?? Data()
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
        checkAccess(wanted: Array(wanted.keys))
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        if !wanted.isEmpty, !askedAlways {
            let s = manager.authorizationStatus
            // 2026-12-07 (UNCOMPILED): While Using first, Always second. Asking Always from "not asked yet" makes iOS report a temporary
            // Always, which could later look like the person lowered it during first setup.
            if s == .notDetermined { manager.requestWhenInUseAuthorization() }
            else if s == .authorizedWhenInUse { askedAlways = true; manager.requestAlwaysAuthorization() }
        }
        var wantedIds = Set<String>()
        for (token, rule) in wanted {
            guard let loc = rule.location else { continue }
            let id = regionId(token)
            wantedIds.insert(id)
            let center = CLLocationCoordinate2D(latitude: loc.lat, longitude: loc.lng)
            // 2026-12-02: an ALLOWED zone gets 50 m of slack so standing on the edge (or GPS being a little off) is allowed. A BLOCKED zone is never widened or narrowed.
            let base = loc.allowInside ? loc.radiusMeters + 50 : loc.radiusMeters
            let radius = min(max(base, 100), min(manager.maximumRegionMonitoringDistance, 20000))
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
        for r in manager.monitoredRegions where !wantedIds.contains(r.identifier) { manager.stopMonitoring(for: r) }
        // 2026-12-02: also take ONE fresh fix now (the region callbacks can lag by minutes). Used only to say "inside" for allowed zones, below.
        if !wanted.isEmpty, manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways { manager.requestLocation() }
        for (token, _) in wanted { reconcile(token) }
    }

    private func accessCode() -> String? {
        switch manager.authorizationStatus {
        case .authorizedAlways: return manager.accuracyAuthorization == .reducedAccuracy ? "precise" : nil
        case .authorizedWhenInUse: return "while_using"
        case .notDetermined: return "ask"
        default: return "off"
        }
    }

    /// 2026-12-07 (UNCOMPILED): fail closed. Lowered access drops every stored inside/outside answer and shields the apps with a
    /// place rule right away; the partner report follows if full access had been there before.
    private func checkAccess(wanted: [ApplicationToken]) {
        guard !wanted.isEmpty else { LocationAccess.clear(); return }
        let before = LocationAccess.code
        let now = accessCode()
        if now != nil || before != nil { for t in wanted { AppBlockingRulesStore.shared.setLocationInside(nil, for: t) } }
        LocationAccess.record(now)
        if now != nil { ShieldReconciler.reconcile(store); AppBlocking.shared.reportLocationLimitedIfNeeded() }
    }

    private func token(forRegion id: String) -> ApplicationToken? {
        AppBlockingRulesStore.shared.loadAll().first(where: { $0.value.location != nil && regionId($0.key) == id })?.key
    }

    private func handle(_ region: CLRegion, inside: Bool?) {
        guard let token = token(forRegion: region.identifier) else { return }
        if let inside, !LocationAccess.degraded {
            // 2026-12-06: a zone smaller than the 100 m wake-up ring is only "near" when the ring says inside: ask the GPS for the
            // real answer (didUpdateLocations decides). Outside the ring is certain, so that is stored straight away.
            if inside, AppBlockingRulesStore.shared.rule(for: token).location?.isSmall == true {
                manager.requestLocation()
            } else {
                AppBlockingRulesStore.shared.setLocationInside(inside, for: token)
            }
        }
        reconcile(token)
    }

    /// Re-applies ONE app's shield from the current time rule AND location rule.
    private func reconcile(_ token: ApplicationToken) {
        let rulesStore = AppBlockingRulesStore.shared
        let rule = rulesStore.rule(for: token)
        guard rule.location != nil else { return }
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
        if let fired = rulesStore.thresholdFiredPeriodKey(for: token),
           fired == AppBlockingRulesStore.periodKey(for: rule.budgetPeriod) { return false }
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return rule.unlockWindows.contains { $0.contains(minuteOfDay: m) }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        switch state {
        case .inside: handle(region, inside: true)
        case .outside: handle(region, inside: false)
        default: handle(region, inside: nil)
        }
    }

    /// A fresh fix can only turn an ALLOWED zone to "inside" (distance within radius + GPS accuracy (capped at 100 m) + 25 m). It never changes a
    /// blocked zone and never sets anything to "outside"; the region callbacks keep doing that. Layer locking is not involved.
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last, fix.horizontalAccuracy >= 0, !LocationAccess.degraded else { return }
        // 2026-12-02: remember when and how exactly we last knew where the phone was (numbers only), so a later bug can be told apart from a stale fix.
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set("fixAge0 acc=\(Int(fix.horizontalAccuracy))m", forKey: "mtlogos.loc.lastFix")
        let rulesStore = AppBlockingRulesStore.shared
        var changed = false
        for (token, rule) in rulesStore.loadAll() {
            guard let l = rule.location else { continue }
            let d = fix.distance(from: CLLocation(latitude: l.lat, longitude: l.lng))
            // 2026-12-06: a SMALL zone (under 100 m, down to 50 ft) is decided by the fix itself, both ways. Allowed zone: GPS
            // error counts in the person's favor up to 50 m (same as unlock places); blocked zone: no slack.
            if l.isSmall {
                let inside = d <= l.radiusMeters + (l.allowInside ? min(max(fix.horizontalAccuracy, 0), 50) : 0)
                if rulesStore.locationInside(for: token) != inside {
                    rulesStore.setLocationInside(inside, for: token)
                    changed = true
                }
                continue
            }
            guard l.allowInside else { continue }
            let slack = min(max(fix.horizontalAccuracy, 0), 100) + 25
            if d <= l.radiusMeters + slack, rulesStore.locationInside(for: token) != true {
                rulesStore.setLocationInside(true, for: token)
                changed = true
            }
        }
        if changed { ShieldReconciler.reconcile(store) }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    // 2026-12-04: a region wake also re-checks the DNS guard (the app is awake in the background anyway).
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) { handle(region, inside: true); AppBlocking.shared.checkDnsGuard() }
    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) { handle(region, inside: false); AppBlocking.shared.checkDnsGuard() }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { syncNow() }
}
