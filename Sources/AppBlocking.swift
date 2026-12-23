// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import DeviceActivity
import FamilyControls
import ManagedSettings
import NetworkExtension
import SwiftUI
import UserNotifications
import WebKit   // only for AppDelegate.shared?.webView?.evaluateJavaScript in logChange() below

/// Same escaping WebView.swift's own private jsStringLiteral() does — duplicated
/// rather than shared across files, it's a one-line helper with no state.
private func jsStringLiteral(_ s: String) -> String {
    let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "'", with: "\\'")
        .replacingOccurrences(of: "\n", with: "\\n")
    return "'\(escaped)'"
}

/* App-level blocking (2026-10-11) — separate from and unrelated to DnsFilter.swift.
   DNS stays the mechanism for adult-content website blocking (the list never leaves
   the server, nobody has to look at it to turn blocking on/off — see DnsFilter.swift's
   own long comment for why that one is built the way it is). This file is only for
   blocking specific APPS (App Store first, any app the user picks later).

   Apple's Family Controls framework has exactly one way to let an app choose which
   apps/categories get restricted: FamilyActivityPicker, a system-provided SwiftUI view
   that must be shown to and completed BY A HUMAN — there is no API to hand Apple a list
   in the background. That's a real constraint for a website blocklist (which is why DNS
   is used there instead) but a non-issue here: app names aren't sensitive the way a
   website list is, so there's nothing to hide by using the real system picker.

   Everything the picker returns (ApplicationToken/ActivityCategoryToken) is already
   OPAQUE — Apple deliberately withholds the actual bundle identifier from the app even
   after selection, specifically so an app can't build a readable list of what someone
   blocked. FamilyActivitySelection itself is Codable, so it's persisted as-is (opaque
   tokens included) rather than trying to extract readable names out of it. */
final class AppBlocking {
    static let shared = AppBlocking()
    private let store = ManagedSettingsStore()
    private let center = DeviceActivityCenter()
    private let defaultsKey = "mtlogos.appBlockingSelection"
    private let appStoreBlockedKey = "mtlogos.appStoreBlocked"
    private let appStoreBundleID = "com.apple.AppStore"
    private let deletionBlockedKey = "mtlogos.deletionBlocked"

    /// One-tap App Store block (2026-10-11, Kanyon: "a toggle that blocks the app store").
    /// Deliberately a SEPARATE mechanism from the picker-based shield.applications above —
    /// Application(bundleIdentifier:) + store.application.blockedApplications is a real,
    /// distinct ManagedSettings API that works from a KNOWN bundle id with no picker
    /// involved at all (confirmed via Apple's own developer forum documentation before
    /// building this, after initially and WRONGLY telling Kanyon this wasn't possible —
    /// it blocks via the App Store's own well-known system bundle id, com.apple.AppStore,
    /// hides the app and prevents launching it, same as it would for any blocked app).
    /// This is strictly simpler than the shield mechanism: no token, no picker, no rule
    /// tiers — just on or off.
    /// 2026-10-12, real bug found in a security audit: this used to flip the UserDefaults
    /// flag AND the ManagedSettingsStore assignment with no Family Controls authorization
    /// check at all — ensureAuthorized() was only ever called from presentPicker() below.
    /// Anyone who toggled this on WITHOUT ever having opened the app-picker flow first
    /// (Screen Time authorization still .notDetermined) got a UI that said "blocked" and a
    /// UserDefaults flag that said true, while the actual ManagedSettingsStore assignment
    /// was a silent no-op — nothing enforced at all. Now requests authorization first, same
    /// as the picker path, and only commits the on-state (and reports success) once that's
    /// actually granted.
    func setAppStoreBlocked(_ on: Bool, completion: @escaping (Bool) -> Void) {
        guard on else {
            UserDefaults.standard.set(false, forKey: appStoreBlockedKey)
            // 2026-12-01: remove only the App Store entry (the Settings test may be using the same set).
            let rest = (store.application.blockedApplications ?? []).filter { $0.bundleIdentifier != appStoreBundleID }
            store.application.blockedApplications = rest
            completion(true)
            return
        }
        Task { @MainActor in
            guard await ensureAuthorized() else {
                completion(false)
                return
            }
            UserDefaults.standard.set(true, forKey: appStoreBlockedKey)
            var withStore = store.application.blockedApplications ?? []
            withStore.insert(Application(bundleIdentifier: appStoreBundleID))
            store.application.blockedApplications = withStore
            completion(true)
        }
    }

    /// 2026-11-23, real report: "I don't think that feature is working right
    /// now" (about deletion-block, see isDeletionBlocked() below — same real
    /// gap exists here too). This used to just trust the local flag forever.
    /// If the person revokes Family Controls authorization in iOS Settings
    /// (a path Apple always exposes, same honest limit as everywhere else in
    /// this file), ManagedSettingsStore stops actually enforcing anything,
    /// but this kept reporting "Protected" regardless. Same real fix as
    /// DnsFilter.isEnabled()'s 2026-10-12 bug: stop trusting intent, check
    /// what's actually still true.
    /// 2026-11-26, REAL BUG (same family as the Screen Time switch): this READ used to write `false` into the saved flag
    /// whenever isScreenTimeAuthorized() was false at that instant. Right after launch or coming back to the app iOS can
    /// briefly report an unsettled authorization, so a harmless status read silently switched the setting off (and
    /// reapplyAppStoreBlock() then never re-applied it) while the real ManagedSettings block was still active.
    /// Now a read NEVER changes anything. It reports what is really true: the block is on if the device store still has
    /// it, or the saved intent says on; only an explicitly DENIED Family Controls authorization counts as revoked.
    func isAppStoreBlocked() -> Bool {
        // 2026-11-28: the device store is the truth. If it still holds the block, report ON whatever the authorization
        // status says (an unsettled or odd status used to turn a working block into a displayed "off").
        let actual = store.application.blockedApplications?.contains(where: { $0.bundleIdentifier == appStoreBundleID }) ?? false
        if actual { return true }
        if isScreenTimeDenied() { return false }
        return UserDefaults.standard.bool(forKey: appStoreBlockedKey)
    }

    /// 2026-11-28: a short plain description of what the two reads above saw, sent to the web page so a wrong switch can be
    /// diagnosed from its small status line. Only ever read, never writes.
    func statusDetail(forDeletion: Bool) -> String {
        let auth: String
        switch AuthorizationCenter.shared.authorizationStatus {
        case .approved: auth = "approved"
        case .denied: auth = "denied"
        case .notDetermined: auth = "notDetermined"
        @unknown default: auth = "other"
        }
        let flag = UserDefaults.standard.bool(forKey: forDeletion ? deletionBlockedKey : appStoreBlockedKey)
        let actual = forDeletion
            ? (store.application.denyAppRemoval ?? false)
            : (store.application.blockedApplications?.contains(where: { $0.bundleIdentifier == appStoreBundleID }) ?? false)
        // 2026-12-22 (UNCOMPILED): read the live state, not the saved flag. The saved flag can be set by the monitor extension or by an early
        // launch read and stay stale until the next foreground, which showed a false "Screen Time access is off" on the Blocking tab.
        // check() writes only the App Group flags (no network), the same call reconcileShields() already makes.
        let lostNow = ScreenTimeWatch.check(store)
        return "web=1 lost=\(lostNow ? 1 : 0) flag=\(flag ? 1 : 0) wanted=\(DesiredProtection.deletionBlocked ? 1 : 0) actual=\(actual ? 1 : 0) auth=\(auth)"
    }

    /// True only when the person has explicitly turned Screen Time access off (not merely "not settled yet").
    func isScreenTimeDenied() -> Bool {
        AuthorizationCenter.shared.authorizationStatus == .denied
    }

    /// Re-applies on every launch, same reasoning as reapplySavedShield() below — a
    /// plain UserDefaults flag doesn't re-apply the ManagedSettings change itself on
    /// its own, it just remembers what the person chose last.
    func reapplyAppStoreBlock() {
        if isAppStoreBlocked() {
            var merged = store.application.blockedApplications ?? []
            merged.insert(Application(bundleIdentifier: appStoreBundleID))
            store.application.blockedApplications = merged
        }
    }

    /// Deletion blocking (2026-10-30), Kanyon: "have you also added the toggle that
    /// makes it so the user cannot delete the mt logos app to bypass the blockers?" —
    /// real gap the comment at the top of block_edit_requests (worker/src/index.js)
    /// had flagged back on 2026-10-07 ("apps, sites, deletion-prevention... a later,
    /// separate piece") but this was never actually built, so until now simply
    /// deleting Mt. Logos bypassed both DnsFilter and the shield above completely.
    /// `Application.denyAppRemoval` is a real ManagedSettings property (iOS 16+, same
    /// Family Controls authorization already in use here, no new entitlement) —
    /// DEVICE-WIDE by design: Apple gives no way to protect just one app from
    /// deletion, only "deleting any app is off" as a whole. Turning it ON is free, same
    /// "no condition needed to add protection" rule as DnsFilter.enable()/the App
    /// Store block; turning it OFF is gated behind the SAME two-condition (partner
    /// approval + location) check as every other edit here — see "deletionBlocking" in
    /// WebView.swift and blockingCanEdit() in mtλapp.html — otherwise this toggle
    /// alone would let someone delete the app and walk straight around both blockers.
    func setDeletionBlocked(_ on: Bool, completion: @escaping (Bool) -> Void) {
        guard on else {
            UserDefaults.standard.set(false, forKey: deletionBlockedKey)
            DesiredProtection.setDeletionBlocked(false)   // the only place the desired state is cleared
            store.application.denyAppRemoval = false
            completion(true)
            return
        }
        // 2026-11-29: record the wish first, so it is re-applied later even if authorization is not settled right now.
        UserDefaults.standard.set(true, forKey: deletionBlockedKey)
        DesiredProtection.setDeletionBlocked(true)
        Task { @MainActor in
            guard await ensureAuthorized() else {
                completion(false)
                return
            }
            store.application.denyAppRemoval = true
            completion(true)
        }
    }

    /// 2026-11-23, REAL BUG, reported live: "Can you confirm that the app
    /// actually blocks uninstalling apps. i dont think that feature is
    /// working rn." Checked Apple's own developer forums first rather than
    /// guessing: denyAppRemoval under INDIVIDUAL (personal-device, non-MDM)
    /// Family Controls authorization is explicitly NOT guaranteed by Apple to
    /// prevent deletion once that authorization is revoked -- and the person
    /// can revoke it anytime in iOS Settings, a path this app has no way to
    /// block (same honest limit as DnsFilter.disable()'s own comment). This
    /// function only ever trusted the local flag it set, so it kept
    /// reporting "Protected" even after a revoked authorization had already
    /// silently stopped the real protection -- same bug class as
    /// DnsFilter.isEnabled()'s 2026-10-12 fix. Re-checking the real
    /// authorization here can't make denyAppRemoval itself more reliable
    /// (that ceiling is Apple's, not this app's), but it stops this toggle
    /// from lying about whether it's actually still in effect.
    /// 2026-11-26, REAL BUG, reported live ("block uninstalling apps keeps turning itself OFF in the UI while the
    /// protection is clearly working"): this READ used to clear the saved flag whenever isScreenTimeAuthorized() was false
    /// at that moment (often just after launch or returning to the app). The device-level denyAppRemoval stayed on, but
    /// the flag was gone, so the switch read off and reapplyDeletionBlock() never ran again. A read now never changes
    /// anything: it reports the real device state (denyAppRemoval) or the saved intent, and only an explicitly DENIED
    /// Screen Time authorization counts as revoked.
    func isDeletionBlocked() -> Bool {
        // 2026-11-28: device store first (see isAppStoreBlocked): a real denyAppRemoval reads ON even if the
        // authorization status looks odd. Only when the store holds nothing does "denied" mean off.
        DesiredProtection.migrate(legacyFlag: UserDefaults.standard.bool(forKey: deletionBlockedKey))
        // 2026-11-29: a wanted-but-missing block is RE-APPLIED here (it never clears the wish).
        DesiredProtection.reapply(store)
        let actual = store.application.denyAppRemoval ?? false
        if actual { return true }
        if isScreenTimeDenied() { return false }
        return DesiredProtection.deletionBlocked || UserDefaults.standard.bool(forKey: deletionBlockedKey)
    }

    /// Re-applies on every launch, same reasoning as reapplyAppStoreBlock() above.
    func reapplyDeletionBlock() {
        DesiredProtection.migrate(legacyFlag: UserDefaults.standard.bool(forKey: deletionBlockedKey))
        DesiredProtection.reapply(store)
    }

    /// Requests the Family Controls authorization prompt (the one system "Screen Time"
    /// permission dialog) if not already granted. Must happen before the picker can be
    /// shown — presenting FamilyActivityPicker without authorization just shows an empty,
    /// non-functional picker rather than erroring, so this is checked first on purpose.
    /// Not private any more (2026-11-16) — real report: a user who had only ever used
    /// DNS content blocking (a separate mechanism, no Family Controls involved) had NEVER
    /// been through this prompt at all, since it previously only fired lazily the first
    /// time the app-picker opened, and never found Mt. Logos in iOS's own Settings ->
    /// Screen Time -> "Apps With Screen Time Access" list as a result. Now also reachable
    /// directly via its own "Connect to Screen Time" button (see WebView.swift's
    /// "connectScreenTime" case), not just as a side effect of picking apps.
    ///
    /// 2026-11-18, real report: "it wasn't connecting or bringing up the popup... just
    /// inconsistent." This method is called from presentPicker()/the location flow/the
    /// Connect button, and nothing stopped two of those from calling it at the same
    /// moment (e.g. a second tap on the switch before the first round-trip finished).
    /// AuthorizationCenter's requestAuthorization has no documented behavior for being
    /// called twice while one call is already presenting its system sheet — a real,
    /// plausible way for the SECOND call to silently fail with no UI at all, which reads
    /// exactly like "didn't bring up the popup." Coalesce concurrent callers onto one
    /// in-flight Task instead of letting the framework see two simultaneous requests.
    private var authInFlight: Task<Bool, Never>?
    /// 2026-11-19, real report: a friend's real system Screen Time prompt kept
    /// reappearing "relentlessly" with no tap involved -- the actual loop turned
    /// out to be a web-side re-render polling the status check every 3 seconds
    /// (fixed in mtλapp.html's renderLayersSettings), but that bug living on the
    /// OTHER side of the bridge is exactly the kind of thing this side shouldn't
    /// have to trust never happens again. A flat cooldown between real
    /// AuthorizationCenter prompts is a hard backstop against ANY caller (a bug
    /// here, a bug on the web side, a future one neither side has thought of
    /// yet) ever looping this into a real system dialog faster than a human
    /// could plausibly be re-tapping the actual button. Short enough that a
    /// real "tap Connect, got denied, try again a few seconds later" still
    /// works; long enough that nothing resembling a loop ever reaches
    /// requestAuthorization a second time.
    private var lastAuthPromptAt: Date?
    private let authPromptCooldown: TimeInterval = 5
    func ensureAuthorized() async -> Bool {
        let center = AuthorizationCenter.shared
        if center.authorizationStatus == .approved { DesiredProtection.reapply(store); return true }
        if let inFlight = authInFlight { return await inFlight.value }
        if let last = lastAuthPromptAt, Date().timeIntervalSince(last) < authPromptCooldown {
            return false
        }
        lastAuthPromptAt = Date()
        let task = Task<Bool, Never> {
            do {
                try await center.requestAuthorization(for: .individual)
                return center.authorizationStatus == .approved
            } catch {
                return false
            }
        }
        authInFlight = task
        let result = await task.value
        authInFlight = nil
        return result
    }

    /// Read-only check, no prompt — lets the web page show "Connected"/"Not connected"
    /// on load without ever side-effecting a permission dialog just from rendering a tab.
    func isScreenTimeAuthorized() -> Bool {
        AuthorizationCenter.shared.authorizationStatus == .approved
    }

    private func loadSelection() -> FamilyActivitySelection {
        var selection = UserDefaults.standard.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode(FamilyActivitySelection.self, from: $0) } ?? FamilyActivitySelection()
        // 2026-12-19 (UNCOMPILED): rules are enforced even for an app missing from the list, so list those apps. Otherwise the page says
        // "Not set up" over a blocked app, the rules cannot be opened, and an empty picker Done drops every rule.
        selection.applicationTokens.formUnion(AppBlockingRulesStore.shared.loadAll().keys)
        return selection
    }

    private func saveSelection(_ selection: FamilyActivitySelection) {
        guard let data = try? JSONEncoder().encode(selection) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    /// Applies (or re-applies) the shield for whatever is currently saved — called both
    /// right after the picker returns and once at launch, so a shield picked yesterday
    /// is still in force today without the user re-opening the picker.
    func reapplySavedShield() {
        ClockIntegrityGuard.checkAndRecord()
        recoverClearedSelection()
        let selection = loadSelection()
        applyShield(selection)
        LocationRuleMonitor.shared.sync()   // 2026-11-26: re-lift any app whose location rule currently allows it
        ShieldReconciler.reconcile(store)   // 2026-11-29: time-only rules too (applyShield above re-shields everything)
    }

    /// Recompute every app's shield from the saved rules and the current time (app foreground).
    /// Block adult content (2026-12-01). ON: record the wish, make sure Screen Time access exists, apply the Screen Time web filter
    /// (no manual Settings step) and ALSO try the DNS filter as an extra layer. OFF: clear the wish, remove both. The callback
    /// reports whether the web filter really applied (readback), not whether the DNS prompt was accepted.
    func setAdultContent(_ on: Bool, dnsToken: String?, completion: @escaping (Bool, String?) -> Void) {
        guard on else {
            // 2026-12-09 (build 80, UNCOMPILED): the SERVER decides whether the adult filter may come off (partner approval and/or place, same rule as
            // the page gate); the phone asks first and fails closed. Nothing below runs unless it says yes.
            Task { @MainActor in
                var verdict = await self.adultOffVerdict(atLocation: nil)
                if verdict.needLocation { let here = await BlockLocation.shared.check(); verdict = await self.adultOffVerdict(atLocation: here.atLocation) }
                guard verdict.allowed else { completion(false, verdict.message); return }
                self.finishAdultOff(completion)
            }
            return
        }
        DesiredProtection.setAdultContent(true)
        DnsGuard.setOn(true)   // 2026-12-03: the adult toggle is the master switch; ON sets everything up again, guard included
        Task { @MainActor in
            guard await ensureAuthorized() else {
                completion(false, "Screen Time access is needed. Allow it in iPhone Settings > Screen Time > Apps With Screen Time Access.")
                return
            }
            ShieldReconciler.reconcile(store)
            let applied = WebDomainBlocker.lastApplyOk
            DnsFilter.enable(token: dnsToken) { _, _ in }   // extra layer, best effort, never decides the answer
            completion(applied, applied ? nil : "The filter could not be applied. Try again, or restart the app.")
        }
    }

    /// Same server gate for the DNS guard switch (turning the guard OFF is also a loosening of the adult block). Fail closed.
    func adultLoosenAllowed(_ done: @escaping (Bool) -> Void) {
        Task { @MainActor in
            var v = await self.adultOffVerdict(atLocation: nil)
            if v.needLocation { let here = await BlockLocation.shared.check(); v = await self.adultOffVerdict(atLocation: here.atLocation) }
            done(v.allowed)
        }
    }

    /// The actual turn-off, reached ONLY after the server said allowed (see setAdultContent).
    private func finishAdultOff(_ completion: @escaping (Bool, String?) -> Void) {
        DesiredProtection.setAdultContent(false)
        UserDefaults(suiteName: "group.com.mtlogos.app")?.set(false, forKey: "mtlogos.dns.wasEnabled")   // turned off on purpose: not an alert
        DnsGuard.setDnsOff(false); DnsGuard.apply()   // adult content off: the DNS guard has nothing to guard
        ShieldReconciler.reconcile(store)
        DnsFilter.disable { _, _ in completion(true, nil) }
    }

    /// Asks the server whether Block adult content may be turned off. Fail closed: no cookie, no network or a bad answer = not allowed.
    private func adultOffVerdict(atLocation: Bool?) async -> (allowed: Bool, needLocation: Bool, message: String) {
        let wait = "Could not check with your accountability setup. Connect to the internet and try again."
        guard let url = URL(string: "https://mtlogos.com/api/blocking/adult-off-check") else { return (false, false, wait) }
        let cookies: [HTTPCookie] = await withCheckedContinuation { c in
            DispatchQueue.main.async { WKWebsiteDataStore.default().httpCookieStore.getAllCookies { c.resume(returning: $0) } }
        }
        guard let sid = cookies.first(where: { $0.name == "sid" && $0.domain.contains("mtlogos.com") }) else { return (false, false, wait) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("sid=\(sid.value)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [:]
        if let a = atLocation { body["atLocation"] = a }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (false, false, wait) }
        if (obj["allowed"] as? Bool) == true { return (true, false, "") }
        if (obj["needLocation"] as? Bool) == true { return (false, true, "") }
        let why = (obj["reason"] as? String) == "place" ? "Go to one of your approved places, then try again." : "Ask your accountability partner to approve this first."
        return (false, false, "Block adult content stays on. " + why)
    }

    /// True when the Screen Time web filter is on (and applied), or the DNS filter is active.
    func adultBlockActive(completion: @escaping (Bool) -> Void) {
        if DesiredProtection.adultContent && WebDomainBlocker.lastApplyOk, case .auto? = store.webContent.blockedByFilter { completion(true); return }
        DnsFilter.isEnabled { on in completion(on) }
    }

    func reconcileShields() {
        syncCustomSites(); ShieldReconciler.reconcile(store); reapplyAppStoreBlock(); reapplyDeletionBlock()
        LocationRuleMonitor.shared.sync()   // 2026-12-02: re-check the location on every foreground, not only at launch
        ScreenTimeWatch.check(store)
        reportScreenTimeLostIfStillLost()
        registerAndPingCheckIn()
        watchDnsSetting()
    }

    /// POSTs to a fixed server alert path with the web session cookie (no body). True on HTTP 200.
    private func postWithCookie(_ path: String, json: String = "{}") async -> Bool {
        guard let url = URL(string: "https://mtlogos.com" + path) else { return false }
        let cookies: [HTTPCookie] = await withCheckedContinuation { c in
            DispatchQueue.main.async { WKWebsiteDataStore.default().httpCookieStore.getAllCookies { c.resume(returning: $0) } }
        }
        guard let sid = cookies.first(where: { $0.name == "sid" && $0.domain.contains("mtlogos.com") }) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("sid=\(sid.value)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(json.utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        if path.hasSuffix("heartbeat-register"), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tok = obj["token"] as? String { PhoneCheckIn.setToken(tok) }
        return true
    }

    /// Gets this phone's secret ping id once, then checks in (and keeps a daily midnight wake so the extension can check in even if the app is not opened).
    private func registerAndPingCheckIn() {
        Task {
            if PhoneCheckIn.token == nil { _ = await postWithCookie("/api/blocking/heartbeat-register") }
            PhoneCheckIn.ping()
        }
        let name = DeviceActivityName("hb|daily")
        if !center.activities.contains(name) {
            try? center.startMonitoring(name, during: DeviceActivitySchedule(intervalStart: DateComponents(hour: 0, minute: 0), intervalEnd: DateComponents(hour: 0, minute: 1), repeats: true))
        }
    }

    /// 2026-12-03 DNS guard: listens for iOS saying the DNS setting changed while this app is running (foreground or briefly in the background).
    private var dnsObserver: NSObjectProtocol?
    private func observeDnsChanges() {
        guard dnsObserver == nil else { return }
        dnsObserver = NotificationCenter.default.addObserver(forName: .NEDNSSettingsConfigurationDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.checkDnsGuard()
        }
    }

    /// 2026-12-03 DNS guard. Switchback DNS selected again: lift the browser block at once. Not selected (and it was set up): read again
    /// after 8 seconds (the setting can read off for a moment at launch) and only then block the browsers and post one local notice.
    func checkDnsGuard(completion: (() -> Void)? = nil) {
        let g = UserDefaults(suiteName: "group.com.mtlogos.app")
        DnsFilter.state { saved, enabled in
            let setUp = saved || g?.bool(forKey: "mtlogos.dns.wasEnabled") == true
            if enabled || !setUp || !DesiredProtection.adultContent {
                DnsGuard.setDnsOff(false); DnsGuard.apply(); completion?(); return
            }
            if DnsGuard.dnsOff { DnsGuard.apply(); completion?(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                DnsFilter.state { saved2, enabled2 in
                    if !enabled2 && (saved2 || setUp) && DesiredProtection.adultContent {
                        DnsGuard.setDnsOff(true); DnsGuard.apply()
                        if DnsGuard.wanted { Self.postDnsGuardNotice() }
                    }
                    completion?()
                }
            }
        }
    }

    private static func postDnsGuardNotice() {
        let c = UNMutableNotificationContent()
        c.title = "Switchback DNS is off"
        c.body = "Browsers and blocked apps are paused. Turn it back on: Settings > General > VPN & Device Management > DNS > Switchback. Then open Switchback."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "mtlogos.dnsGuard", content: c, trigger: nil))
    }

    /// The DNS filter is an extra layer. If it WAS on and is now off (removed in iPhone Settings), tell the server once per event.
    private func watchDnsSetting() {
        observeDnsChanges()
        checkDnsGuard()
        let g = UserDefaults(suiteName: "group.com.mtlogos.app")
        DnsFilter.isEnabled { [weak self] on in
            if on { g?.set(true, forKey: "mtlogos.dns.wasEnabled"); g?.set(false, forKey: "mtlogos.dns.lostReported"); return }
            guard g?.bool(forKey: "mtlogos.dns.wasEnabled") == true, g?.bool(forKey: "mtlogos.dns.lostReported") != true else { return }
            Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                DnsFilter.isEnabled { on2 in
                    guard !on2, g?.bool(forKey: "mtlogos.dns.lostReported") != true else { return }
                    // 2026-12-06 (UNCOMPILED): tell the server whether the Screen Time web block is still in force, so the partner's
                    // alert can say "DNS is off, Screen Time blocking is still on". Fixed code only, no site names.
                    let web = WebDomainBlocker.screenTimeWebActive
                    Task { if await self?.postWithCookie("/api/blocking/dns-lost", json: web ? "{\"web\":1}" : "{}") == true { g?.set(true, forKey: "mtlogos.dns.lostReported") } }
                }
            }
        }
    }

    /// Waits a few seconds (authorization can look unsettled right after launch), re-checks, and if Screen Time is still not in effect,
    /// tells the server once per event so the partner activity log shows it. Fixed code only, no free text.
    func reportScreenTimeLostIfStillLost() {
        guard ScreenTimeWatch.lost, !ScreenTimeWatch.reported else { return }
        Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard ScreenTimeWatch.check(store), !ScreenTimeWatch.reported else { return }
            guard let url = URL(string: "https://mtlogos.com/api/blocking/screen-time-lost") else { return }
            let cookies: [HTTPCookie] = await withCheckedContinuation { c in
                DispatchQueue.main.async { WKWebsiteDataStore.default().httpCookieStore.getAllCookies { c.resume(returning: $0) } }
            }
            guard let sid = cookies.first(where: { $0.name == "sid" && $0.domain.contains("mtlogos.com") }) else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("sid=\(sid.value)", forHTTPHeaderField: "Cookie")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
            if let (_, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 { ScreenTimeWatch.markReported() }
        }
    }

    /// One-tap fix from the page: ask for Screen Time access again, then re-apply every block.
    func restoreScreenTime() {
        Task { @MainActor in
            _ = await ensureAuthorized()
            reapplySavedShield()   // 2026-12-13: revoking access drops every shield; put back apps AND categories (respects pause)
            reapplyAppStoreBlock()
            reapplyDeletionBlock()
            ScreenTimeWatch.check(store)
        }
    }

    /// Pulls the person's own blocked-websites list from the server (same cookie trick as BlockLocation) into the App
    /// Group and re-applies. Offline or logged out = the last saved list stays in force.
    func syncCustomSites() {
        Task {
            guard let url = URL(string: "https://mtlogos.com/api/blocking/custom-sites") else { return }
            let cookies: [HTTPCookie] = await withCheckedContinuation { c in
                DispatchQueue.main.async { WKWebsiteDataStore.default().httpCookieStore.getAllCookies { c.resume(returning: $0) } }
            }
            guard let sid = cookies.first(where: { $0.name == "sid" && $0.domain.contains("mtlogos.com") }) else { return }
            var req = URLRequest(url: url)
            req.setValue("sid=\(sid.value)", forHTTPHeaderField: "Cookie")
            // 2026-12-05: while layer locking is on the screen gets only a count; this device sync still needs the
            // domains to block them, so it asks with this header. The list is never shown in the app.
            req.setValue("sites-sync", forHTTPHeaderField: "x-switchback-device")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sites = obj["sites"] as? [String] else { return }
            CustomSites.set(sites)
            ShieldReconciler.reconcile(store)
        }
    }

    /// Whether the clock looked tampered with on the most recent check (main app or the
    /// extension, whichever ran last) — see ClockIntegrityGuard's own header comment for
    /// the honest limits of what this can actually catch.
    func clockTamperDetected() -> Bool { ClockIntegrityGuard.wasTamperedRecently() }
    func clearClockTamperFlag() { ClockIntegrityGuard.clearTamperFlag() }

    /* 2026-11-24, Kanyon: picking an app now ONLY ADDS it. A newly picked app sits in the
       "pending" set (below) with no shield until he taps Save (or turns on Full block) in the
       rule editor. Pending apps are skipped here, both right after the picker and at every launch,
       so nothing is restricted before he has confirmed the settings. Apps picked before this
       update are never pending, so existing blocks are untouched. */
    private let pendingKey = "mtlogos.appBlockingPendingTokens"
    func loadPending() -> Set<String> {
        // 2026-12-19: an app with a saved rule is never pending (build 77 could mark a re-picked one). Pending would let its rule
        // be replaced, or the app dropped, without the loosening check.
        Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? [])
            .subtracting(AppBlockingRulesStore.shared.loadAll().keys.map { tokenB64($0) })
    }
    private func savePending(_ s: Set<String>) {
        UserDefaults.standard.set(Array(s), forKey: pendingKey)
    }
    func isPending(_ token: ApplicationToken) -> Bool { loadPending().contains(tokenB64(token)) }
    private func confirmPending(_ token: ApplicationToken) {
        var p = loadPending(); p.remove(tokenB64(token)); savePending(p)
    }

    private func applyShield(_ selection: FamilyActivitySelection) {
        if AppBlockingPause.on {
            store.shield.applications = nil
            store.shield.applicationCategories = nil
            ShieldReconciler.reconcile(store)   // keeps the person's own website list blocked
            return
        }
        let pending = loadPending()
        let shielded = selection.applicationTokens.filter { !pending.contains(tokenB64($0)) }
        // 2026-12-01: an app WITH a rule keeps its current shield state here (the reconcile call below decides it from the rule),
        // so opening the picker or the rules screen never flips an app that is correctly open. Apps with no rule are blocked by default.
        let ruled = AppBlockingRulesStore.shared.loadAll()
        let current = store.shield.applications ?? []
        let keep = shielded.filter { ruled[$0] == nil || current.contains($0) }
        store.shield.applications = keep.isEmpty ? nil : keep
        store.shield.applicationCategories = selection.categoryTokens.isEmpty
            ? nil
            : .specific(selection.categoryTokens, except: [])
        // 2026-11-30: the line above shields EVERY selected app. Re-evaluate the rules right away so an app whose schedule,
        // window or location says open right now is not left blocked (opening/saving app rules used to re-block it).
        ShieldReconciler.reconcile(store)
    }

    /// Fire-and-forget: tells the web app's log (and, through it, the server) that a
    /// loosening change just happened — see mtλapp.html's __blockLogChange and
    /// worker/src/index.js's /api/blocking/log-change, which silently ignores this if
    /// there's no currently-approved window to attach it to (the normal case for a
    /// tightening change). Only ever called for the loosening direction, same
    /// principle as every other call site of this in mtλapp.html.
    private func logChange(_ action: String, _ detail: String) {
        let js = "window.__blockLogChange && window.__blockLogChange(" + jsStringLiteral(action) + "," + jsStringLiteral(detail) + ")"
        DispatchQueue.main.async { AppDelegate.shared?.webView?.evaluateJavaScript(js) }
    }

    /// 2026-12-08: the rule editor saves only on Done, so "may this be loosened?" is asked then, not when it opened.
    /// Anything but a clear yes from the page (offline, old page, no answer in 20 s) means no.
    private func askUnlockNow(_ reply: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            var answered = false
            let answer: (Bool) -> Void = { ok in
                if answered { return }
                answered = true
                reply(ok)
            }
            guard let web = AppDelegate.shared?.webView else { answer(false); return }
            web.callAsyncJavaScript("return window.mtlCanEditNow ? await window.mtlCanEditNow() : false;", arguments: [:], in: nil, in: .page) { result in
                if case .success(let value) = result, (value as? Bool) == true { answer(true) } else { answer(false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { answer(false) }
        }
    }

    /// Requests authorization (if needed) and presents the real system app picker modally
    /// over whatever view controller is on screen. On Done, chains straight into the rule
    /// editor for whatever's now selected (newly-added apps start fully blocked, Kanyon's
    /// stated default, until a rule is actually set for them) — completion only fires once
    /// that whole flow (picker + rule editor) is dismissed. completion gets (ok, appCount, error).
    ///
    /// canEdit (2026-10-30): picking apps is always allowed — ADDING a new blocked app
    /// is tightening, same "no condition needed to add more accountability" rule as
    /// every binary toggle in this file. REMOVING an already-blocked app is the
    /// loosening half; when canEdit is false, any token/category present in the OLD
    /// selection but missing from what the picker returned is silently added back in
    /// before saving, so the picker can never be used to quietly un-block something
    /// without the partner gate mtλapp.html already checked before calling this.
    func presentPicker(from vc: UIViewController, canEdit: Bool, layerLocking: Bool = false, completion: @escaping (Bool, Int, String?) -> Void) {
        Task { @MainActor in
            guard await ensureAuthorized() else {
                completion(false, 0, "Screen Time permission was not granted.")
                return
            }
            let oldSelection = self.loadSelection()
            let picker = AppBlockPickerView(
                initial: oldSelection,
                onDone: { [weak self] pickerResult in
                    guard let self else { return }
                    var finalSelection = pickerResult
                    // Pending (not yet blocked) apps can be dropped freely: removing something that was
                    // never blocked is not a loosening, so only really-blocked apps count here.
                    let pendingBefore = self.loadPending()
                    let removedApps = oldSelection.applicationTokens
                        .subtracting(pickerResult.applicationTokens)
                        .filter { !pendingBefore.contains(self.tokenB64($0)) }
                    // Newly picked apps are ADDED only: pending, no shield until confirmed in the editor.
                    let newlyAdded = pickerResult.applicationTokens.subtracting(oldSelection.applicationTokens)
                    // 2026-12-13: an app that still has a saved rule (list erased earlier) is not new: a pending save would replace
                    // that rule without the tighter-or-equal check.
                    let ruled = AppBlockingRulesStore.shared.loadAll()
                    var pendingNow = pendingBefore.union(newlyAdded.filter { ruled[$0] == nil }.map { self.tokenB64($0) })
                    let removedCats = oldSelection.categoryTokens.subtracting(pickerResult.categoryTokens)
                    let blockedRemoval = !canEdit && (!removedApps.isEmpty || !removedCats.isEmpty)
                    if blockedRemoval {
                        finalSelection.applicationTokens = pickerResult.applicationTokens.union(removedApps)
                        finalSelection.categoryTokens = pickerResult.categoryTokens.union(removedCats)
                    }
                    // Forget pending marks for apps that are no longer selected at all.
                    let keptB64 = Set(finalSelection.applicationTokens.map { self.tokenB64($0) })
                    pendingNow = pendingNow.intersection(keptB64)
                    self.savePending(pendingNow)
                    self.saveSelection(finalSelection)
                    self.applyShield(finalSelection)
                    self.pruneRulesToSelection(finalSelection)
                    ShieldReconciler.reconcile(self.store)
                    let allowedRemoval = canEdit && (!removedApps.isEmpty || !removedCats.isEmpty)
                    vc.dismiss(animated: true) {
                        // Adding apps is tightening — never logged, see logChange's own comment.
                        if allowedRemoval {
                            let n = removedApps.count + removedCats.count
                            _ = n; self.logChange("rule_change", "app_removed.looser")  // code only, no names or counts
                        }
                        self.presentRuleEditor(from: vc, canEdit: canEdit, layerLocking: layerLocking) { _ in
                            completion(true, finalSelection.applicationTokens.count + finalSelection.categoryTokens.count, nil)
                        }
                    }
                },
                onCancel: {
                    vc.dismiss(animated: true) {
                        completion(false, 0, nil)
                    }
                }
            )
            let hosting = UIHostingController(rootView: picker)
            vc.present(hosting, animated: true)
        }
    }

    /// Presents the native per-app rule editor (unlock windows -> budget -> cooldown ->
    /// session limit, in that exact order — see AppBlockingRules.swift) for whatever apps
    /// are currently selected. Has to be native SwiftUI, not the web app: Label(token) is
    /// the only thing that can show a real name/icon for an opaque ApplicationToken, and
    /// that capability doesn't exist outside Apple's own frameworks. canEdit is passed
    /// straight through to AppRuleEditView, which does the actual tighten/loosen
    /// enforcement per edit (see its own commit()).
    func presentRuleEditor(from vc: UIViewController, canEdit: Bool, layerLocking: Bool = false, completion: @escaping (Bool) -> Void) {
        let selection = loadSelection()
        guard !selection.applicationTokens.isEmpty else { completion(true); return }
        let editor = AppRuleListView(
            tokens: Array(selection.applicationTokens),
            canEdit: canEdit,
            layerLocking: layerLocking,
            pendingTokens: Set(selection.applicationTokens.filter { isPending($0) }),
            unlockNow: { [weak self] reply in
                guard let self else { reply(false); return }
                self.askUnlockNow(reply)
            },
            onConfirm: { [weak self] token, rule in
                // Save / Full block tapped on a newly added app: NOW it gets its rule and shield.
                guard let self else { return }
                self.applyRule(rule, for: token)
                self.confirmPending(token)
                self.logChange("rule_change", "app_added.tighter")   // logged once at commit, not at pick time
                LocationRuleMonitor.shared.sync()
            },
            onSave: { [weak self] token, rule in
                guard let self else { return }
                let old = AppBlockingRulesStore.shared.rule(for: token)
                self.applyRule(rule, for: token)
                LocationRuleMonitor.shared.sync()
                // AppRuleEditView already only lets a loosening edit through when
                // canEdit is true (reverting it otherwise) — this just decides whether
                // what DID land is worth telling the partner about.
                // 2026-11-16: detail now carries the real before/after numbers (e.g.
                // "daily budget 60 to 90 min") instead of always being empty — the app's
                // NAME still can never be included (ApplicationToken is Apple-opaque,
                // no API anywhere resolves it back to "Instagram"), but the actual
                // numbers changed are available right here and were simply never passed
                // through before.
                // 2026-11-28: log BOTH directions as strict codes, once per kind of setting per Save.
                for code in ruleChangeCodes(from: old, to: rule) { self.logChange("rule_change", code) }
            },
            onDone: {
                vc.dismiss(animated: true) { completion(true) }
            }
        )
        let hosting = UIHostingController(rootView: editor)
        hosting.isModalInPresentation = true   // no swipe-down: leaving goes through Back / Done, which asks about unsaved changes
        vc.present(hosting, animated: true)
    }

    /// Drops any saved rule (and stops its monitoring) for a token no longer in the
    /// current selection — otherwise a removed app's old schedule would keep firing
    /// against a token nothing shields anymore.
    private func pruneRulesToSelection(_ selection: FamilyActivitySelection) {
        let kept = selection.applicationTokens
        var all = AppBlockingRulesStore.shared.loadAll()
        for token in all.keys where !kept.contains(token) {
            stopMonitoring(for: token)
            all.removeValue(forKey: token)
        }
        AppBlockingRulesStore.shared.saveAll(all)
    }

    private func tokenB64(_ token: ApplicationToken) -> String {
        (try? JSONEncoder().encode(token))?.base64EncodedString() ?? "x"
    }

    private func activityName(_ kind: String, token: ApplicationToken, index: Int = 0) -> DeviceActivityName {
        DeviceActivityName(kind + "|" + tokenB64(token) + "|" + String(index))
    }

    private func stopMonitoring(for token: ApplicationToken) {
        let mine = center.activities.filter { $0.rawValue.contains("|" + tokenB64(token) + "|") }
        if !mine.isEmpty { center.stopMonitoring(mine) }
    }

    /// The real enforcement wiring for one app's rule — see MonitorExtension.swift for
    /// what actually responds to the schedules/events registered here, and its header
    /// comment for the honest limits of mapping cooldown/session concepts onto
    /// DeviceActivity's cumulative-usage/calendar-interval primitives. Starts the app
    /// shielded unconditionally (matches "blocked by default"); a schedule only ever
    /// LIFTS that default, never the other way around, which keeps the fallback state
    /// always on the safe (blocked) side if anything here fails to register.
    func applyRule(_ rule: AppBlockRule, for token: ApplicationToken) {
        AppBlockingRulesStore.shared.setRule(rule, for: token)
        defer { ShieldReconciler.reconcile(store) }   // 2026-11-29: apply the right state NOW, not at the next boundary
        stopMonitoring(for: token)

        var apps = store.shield.applications ?? []
        apps.insert(token)
        if !AppBlockingPause.on { store.shield.applications = apps }

        guard !rule.isFullyBlocked else { return }

        for (i, window) in rule.unlockWindows.enumerated() {
            let schedule = DeviceActivitySchedule(
                intervalStart: DateComponents(hour: window.startMinute / 60, minute: window.startMinute % 60),
                intervalEnd: DateComponents(hour: window.endMinute / 60, minute: window.endMinute % 60),
                repeats: true
            )
            try? center.startMonitoring(activityName("window", token: token, index: i), during: schedule, events: [:])
            // A window that ends at 23:59 includes 23:59, so also wake at 00:00 to close it (the end event alone would fire inside the window).
            if window.endMinute >= 1439 {
                let midnight = DeviceActivitySchedule(intervalStart: DateComponents(hour: 0, minute: 0), intervalEnd: DateComponents(hour: 0, minute: 1), repeats: true)
                try? center.startMonitoring(activityName("window", token: token, index: 1000 + i), during: midnight, events: [:])
            }
        }

        guard let budget = rule.budgetMinutes else { return }
        // Week-period budgets use a weekday-bounded interval (Sunday through Saturday)
        // instead of a plain daily repeat — this is the single most uncertain piece of
        // scheduling logic in this whole feature and needs real device verification
        // before trusting it resets exactly on the week boundary as intended.
        let span: DeviceActivitySchedule = rule.budgetPeriod == .week
            ? DeviceActivitySchedule(intervalStart: DateComponents(hour: 0, minute: 0, weekday: 1),
                                      intervalEnd: DateComponents(hour: 23, minute: 59, weekday: 7), repeats: true)
            : DeviceActivitySchedule(intervalStart: DateComponents(hour: 0, minute: 0),
                                      intervalEnd: DateComponents(hour: 23, minute: 59), repeats: true)
        var events: [DeviceActivityEvent.Name: DeviceActivityEvent] = [
            DeviceActivityEvent.Name("budget"): DeviceActivityEvent(applications: [token], threshold: DateComponents(minute: budget))
        ]
        if let session = rule.sessionLimitMinutes {
            events[DeviceActivityEvent.Name("session")] = DeviceActivityEvent(applications: [token], threshold: DateComponents(minute: session))
        }
        try? center.startMonitoring(activityName("budget", token: token), during: span, events: events)
    }

    /// 2026-12-13 (UNCOMPILED), Kanyon: turning app blocking off must disable, never delete. Pausing loosens, so it asks the
    /// same partner / place gate as the rule editor (fails closed). Turning back on only tightens, so it needs no gate.
    func setPaused(_ paused: Bool, completion: @escaping (Bool, String?) -> Void) {
        if paused {
            askUnlockNow { [weak self] ok in
                guard let self else { return }
                guard ok else { completion(false, "App blocking stays on. Get your partner's approval (or be at an approved place) first."); return }
                AppBlockingPause.set(true)
                self.applyShield(self.loadSelection())
                completion(true, nil)
            }
            return
        }
        Task { @MainActor in
            guard await ensureAuthorized() else { completion(false, "Screen Time permission was not granted."); return }
            AppBlockingPause.set(false)
            reapplySavedShield()
            completion(true, nil)
        }
    }

    /// Older builds' "turn off entirely" removed the selection key but left the rules, which are keyed by the same app tokens.
    /// Put those apps back on the list. Only when the key is missing: an empty list saved by the picker is left alone.
    /// Apps that never had a rule, and picked categories, cannot be recovered.
    private func recoverClearedSelection() {
        guard UserDefaults.standard.data(forKey: defaultsKey) == nil else { return }
        let rules = AppBlockingRulesStore.shared.loadAll()
        guard !rules.isEmpty else { return }
        var selection = FamilyActivitySelection()
        selection.applicationTokens = Set(rules.keys)
        saveSelection(selection)
    }

    /// (isActive, count) — count is apps + categories selected, not resolvable to names
    /// (see the opaque-token note above), just enough for the page to show "N blocked."
    func status() -> (Bool, Int) {
        let selection = loadSelection()
        let count = selection.applicationTokens.count + selection.categoryTokens.count
        return (count > 0, count)
    }
}

private struct AppBlockPickerView: View {
    @State var selection: FamilyActivitySelection
    let onDone: (FamilyActivitySelection) -> Void
    let onCancel: () -> Void

    init(initial: FamilyActivitySelection, onDone: @escaping (FamilyActivitySelection) -> Void, onCancel: @escaping () -> Void) {
        _selection = State(initialValue: initial)
        self.onDone = onDone
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationView {
            FamilyActivityPicker(selection: $selection)
                .navigationTitle("Choose apps to block")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { onCancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { onDone(selection) }
                    }
                }
        }
    }
}
