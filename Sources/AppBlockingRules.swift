// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import FamilyControls
import Foundation
// ApplicationToken (used throughout this file as a dictionary key) is actually defined
// in ManagedSettings, not FamilyControls — FamilyControls only re-exports it indirectly
// through FamilyActivitySelection's own properties. Missing this import is exactly what
// broke the 2026-10-11 CI build (confirmed via the real compiler error: "cannot find
// type 'ApplicationToken' in scope"), caught only once a real build actually ran.
import ManagedSettings

/* Conditional app-blocking rules (2026-10-11) — Kanyon's exact spec, in his own words:
   default is fully blocked; from there, progressively deeper OPT-IN tiers, always in
   this order:
     1. Unlock at specific times of day (otherwise blocked all day)
     2. + Total time allotted per day OR per week
     3. + Minimum time between opens (cooldown)
     4. + Max session length (auto-lock after N minutes, breaks up long scroll sessions)
   Each tier only means anything once the shallower ones are set — there's no "cooldown
   with no unlock windows" state, matching how he described it ("one layer deeper").

   This file is compiled into BOTH the main app target and MonitorExtension (see
   project.yml's `sources` list for MonitorExtension) — it's the one shared language
   between "the screen where you set the rule" (main app, SwiftUI) and "the code that
   actually enforces it in the background" (the extension, woken by Apple's system on
   its own schedule, independent of whether MtLogos.app is even running). Persisted via
   an App Group rather than plain UserDefaults specifically so both sides see the same
   data — a plain UserDefaults is sandboxed per-target and the extension could never see
   anything the main app saved otherwise. */

struct TimeWindow: Codable, Hashable {
    var startMinute: Int   // minutes since midnight, 0...1439
    var endMinute: Int     // must be > startMinute; overnight windows aren't supported in v1
    /// 2026-11-30: a window that ends at 23:59 covers 23:59 itself (the end is otherwise exclusive).
    func contains(minuteOfDay m: Int) -> Bool { startMinute <= m && (m < endMinute || (endMinute >= 1439 && m == 1439)) }
}

enum BudgetPeriod: String, Codable {
    case day, week
}

/// 2026-11-26, Kanyon: a per-app location rule. `allowInside == true`: the app can only be used while this phone is
/// inside the circle. `false`: the app is blocked while inside the circle. Only a pin (lat/lng), a radius and a mode;
/// no place name is ever stored here. COMBINES WITH THE TIME RULE AS "AND": the app opens only when the time rule allows
/// AND the location rule allows. With no unlock windows set, the time rule imposes no limit (it does not mean "blocked
/// all day" any more once a location rule exists). Unknown location (permission off, no fix yet) = stays blocked.
struct LocationRule: Codable, Hashable {
    var lat: Double
    var lng: Double
    var radiusMeters: Double      // 15...5000 by the editor (15 m is about 50 ft)
    var allowInside: Bool
    /// 2026-12-06, Kanyon: zones down to 50 ft. iOS region monitoring (the background wake-up) is not reliable below about
    /// 100 m, so the wake-up ring never goes under regionFloorMeters; a zone smaller than that is decided by a fresh GPS fix.
    static let minRadiusMeters: Double = 15
    static let regionFloorMeters: Double = 100
    var isSmall: Bool { radiusMeters < LocationRule.regionFloorMeters }
}

struct AppBlockRule: Codable, Hashable {
    /// Optional location rule (see LocationRule). Old saved rules simply decode with nil.
    var location: LocationRule? = nil
    /// Whether this rule allows use right now as far as LOCATION goes. `inside` is the stored last-known state
    /// (nil = never determined = not allowed, fail closed).
    func locationAllows(inside: Bool?) -> Bool {
        guard let loc = location else { return true }
        guard let inside else { return false }
        return inside == loc.allowInside
    }
    /// Tier 1. Empty = fully blocked all day, every day (the default — nothing else
    /// below means anything until this has at least one window in it).
    var unlockWindows: [TimeWindow] = []
    /// Tier 2. Only meaningful once unlockWindows is non-empty.
    var budgetMinutes: Int? = nil
    var budgetPeriod: BudgetPeriod = .day
    /// Tier 3. Only meaningful once budgetMinutes is set.
    var cooldownMinutes: Int? = nil
    /// Tier 4. Only meaningful once cooldownMinutes is set.
    var sessionLimitMinutes: Int? = nil

    /// 2026-11-29: which known site this app belongs to, and whether the rule also applies to that site's web domains.
    var siteId: String? = nil
    var alsoWebsite: Bool? = nil
    var websiteOn: Bool { alsoWebsite == true && siteId != nil }

    /// 2026-12-06, Kanyon: "a disabled rule must never block". Full block is its own switch. nil = a rule saved before this
    /// switch existed: it counted as fully blocked when it had no times and no place, so it still does. Once the editor
    /// saves it, the switch is explicit: turning times and place OFF no longer means "blocked all day"; only Full block does.
    var fullBlockFlag: Bool? = nil
    var isFullyBlocked: Bool { fullBlockFlag ?? (unlockWindows.isEmpty && location == nil) }

    /// Clears any tier whose prerequisite tier is no longer set — keeps a rule from
    /// ending up with e.g. a session limit but no cooldown, which the UI's progressive
    /// disclosure shouldn't allow but a rule loaded from an older save might.
    mutating func normalize() {
        if unlockWindows.isEmpty { budgetMinutes = nil }
        if budgetMinutes == nil { cooldownMinutes = nil }
        if cooldownMinutes == nil { sessionLimitMinutes = nil }
    }
}

/// Total minutes covered by a set of windows — used below to catch "same number of
/// windows, but wider" as a loosening even when each individual window still fits
/// inside where an old one used to be.
private func windowsCoverMinutes(_ windows: [TimeWindow]) -> Int {
    windows.reduce(0) { $0 + max(0, $1.endMinute - $1.startMinute) }
}
/// A new window only counts as "not looser" if it sits entirely inside ONE old window —
/// allowing it to be stitched together from the gap between two old windows would let
/// genuinely new unlocked time sneak in disguised as "still inside the old windows."
private func windowContainedInUnion(_ w: TimeWindow, _ oldWindows: [TimeWindow]) -> Bool {
    oldWindows.contains { $0.startMinute <= w.startMinute && w.endMinute <= $0.endMinute }
}
/// Whether `new` is at least as strict as `old`, tier by tier — Kanyon (2026-10-30):
/// "you should be able to make any blocking more tight while the block is active, but
/// not less tight unless the partner unlocks it." Used by AppRuleEditView (commit())
/// and AppBlocking.presentRuleEditor()/presentPicker() to decide whether a change can
/// just happen, or needs the same partner-approval gate as everything else here.
/// Short-circuits the moment either side is "fully blocked" (unlockWindows empty) —
/// that's the tightest possible state regardless of what any deeper tier says, so
/// nothing past tier 1 is a meaningful comparison once that's true on either side.
/// Location part of "is this change at least as strict" (2026-11-26). Conservative on purpose: anything it cannot prove
/// is stricter counts as a loosening, so it goes through the same partner-approval gate as every other loosening.
private func locationIsTighterOrEqual(old: AppBlockRule, new: AppBlockRule) -> Bool {
    switch (old.location, new.location) {
    case (nil, nil): return true
    case (nil, .some): return true          // adding a location rule on top of time windows only restricts further
    case (.some, nil): return false         // removing a location rule is a loosening
    case (.some(let o), .some(let n)):
        if o == n { return true }
        guard abs(o.lat - n.lat) < 1e-6, abs(o.lng - n.lng) < 1e-6, o.allowInside == n.allowInside else { return false }
        return o.allowInside ? n.radiusMeters <= o.radiusMeters : n.radiusMeters >= o.radiusMeters
    }
}

/// Weekly total of a time budget, so Day and Week budgets can be compared (2026-12-05).
func budgetWeeklyMinutes(_ minutes: Int, _ period: BudgetPeriod) -> Int { period == .day ? minutes * 7 : minutes }

func appBlockRuleIsTighterOrEqual(from old: AppBlockRule, to new: AppBlockRule) -> Bool {
    // 2026-11-29: turning the website part off, or switching it to a different site, is a loosening.
    if old.websiteOn && (!new.websiteOn || old.siteId != new.siteId) { return false }
    if new.isFullyBlocked { return true }    // going fully blocked is always fine
    if old.isFullyBlocked { return false }    // had nothing, now has something — a loosening
    guard locationIsTighterOrEqual(old: old, new: new) else { return false }
    if new.unlockWindows.isEmpty { return old.unlockWindows.isEmpty }   // dropping the time limit is a loosening
    if old.unlockWindows.isEmpty { return true }                        // adding a time limit to a location-only rule is stricter
    guard new.unlockWindows.allSatisfy({ windowContainedInUnion($0, old.unlockWindows) }) else { return false }
    guard windowsCoverMinutes(new.unlockWindows) <= windowsCoverMinutes(old.unlockWindows) else { return false }
    // Budget (tier 2): nil = no cap = loosest; a smaller cap is tighter.
    switch (old.budgetMinutes, new.budgetMinutes) {
    case (.some, nil): return false
    // 2026-12-05, Kanyon: compare the real effect across periods (weekly totals): 60/day = 420/week, so Week to Day
    // with the same minutes is a loosening; Day to Week is stricter.
    case (.some(let o), .some(let n)):
        if budgetWeeklyMinutes(n, new.budgetPeriod) > budgetWeeklyMinutes(o, old.budgetPeriod) { return false }
    default: break
    }
    // Cooldown (tier 3): nil = no required gap = loosest; a LARGER cooldown is tighter.
    switch (old.cooldownMinutes, new.cooldownMinutes) {
    case (.some, nil): return false
    case (.some(let o), .some(let n)): if n < o { return false }
    default: break
    }
    // Session limit (tier 4): nil = no limit = loosest; a smaller limit is tighter.
    switch (old.sessionLimitMinutes, new.sessionLimitMinutes) {
    case (.some, nil): return false
    case (.some(let o), .some(let n)): if n > o { return false }
    default: break
    }
    return true
}

/// Plain-English detail string for the partner's follow-up email (2026-11-16) — the
/// app's NAME is never knowable (see this file's own header comment), but exactly which
/// number changed and by how much always is, and was simply never surfaced before. Only
/// called once the caller already knows this edit loosened something, so this only has
/// to find and describe whichever tier(s) actually moved; never returns an empty string
/// in that case since at least one of the checks below is guaranteed to fire.
func describeRuleLoosening(from old: AppBlockRule, to new: AppBlockRule) -> String {
    var parts: [String] = []
    if old.unlockWindows.isEmpty && !new.unlockWindows.isEmpty {
        parts.append("added an unlock window (was blocked all day)")
    } else if !new.unlockWindows.allSatisfy({ windowContainedInUnion($0, old.unlockWindows) })
        || windowsCoverMinutes(new.unlockWindows) > windowsCoverMinutes(old.unlockWindows) {
        parts.append("widened the unlock window")
    }
    switch (old.budgetMinutes, new.budgetMinutes) {
    case (.some(let o), nil): parts.append("removed the \(o)min daily limit")
    case (.some(let o), .some(let n)) where budgetWeeklyMinutes(n, new.budgetPeriod) > budgetWeeklyMinutes(o, old.budgetPeriod):
        parts.append("time limit \(o) min a \(old.budgetPeriod == .day ? "day" : "week") to \(n) min a \(new.budgetPeriod == .day ? "day" : "week")")
    default: break
    }
    switch (old.cooldownMinutes, new.cooldownMinutes) {
    case (.some(let o), nil): parts.append("removed the \(o)min cooldown")
    case (.some(let o), .some(let n)) where n < o: parts.append("cooldown \(o) to \(n) min")
    default: break
    }
    switch (old.sessionLimitMinutes, new.sessionLimitMinutes) {
    case (.some(let o), nil): parts.append("removed the \(o)min session limit")
    case (.some(let o), .some(let n)) where n > o: parts.append("session limit \(o) to \(n) min")
    default: break
    }
    // Action wording only: never a place name or coordinates (2026-11-26).
    if old.location != new.location { parts.append("changed a location rule") }
    return parts.isEmpty ? "loosened a limit" : parts.joined(separator: "; ")
}

/// Partner activity log codes (2026-11-28). Strict allow-listed codes only, never an app name,
/// place name, coordinates or free text. One code per kind of setting that changed in one Save:
/// "time_limit" (daily limit / cooldown / session limit), "unlock_window", "location_rule",
/// each with ".tighter" or ".looser". Direction is judged per field by applying only that
/// field's change to the old rule and asking the existing tighter-or-equal check.
func ruleChangeCodes(from old: AppBlockRule, to new: AppBlockRule) -> [String] {
    var codes: [String] = []
    func dir(_ hybrid: AppBlockRule) -> String { appBlockRuleIsTighterOrEqual(from: old, to: hybrid) ? "tighter" : "looser" }
    if old.unlockWindows != new.unlockWindows || old.isFullyBlocked != new.isFullyBlocked {
        var h = old; h.unlockWindows = new.unlockWindows; h.fullBlockFlag = new.fullBlockFlag
        codes.append("unlock_window." + dir(h))
    }
    if old.budgetMinutes != new.budgetMinutes || old.budgetPeriod != new.budgetPeriod
        || old.cooldownMinutes != new.cooldownMinutes || old.sessionLimitMinutes != new.sessionLimitMinutes {
        var h = old
        h.budgetMinutes = new.budgetMinutes; h.budgetPeriod = new.budgetPeriod
        h.cooldownMinutes = new.cooldownMinutes; h.sessionLimitMinutes = new.sessionLimitMinutes
        codes.append("time_limit." + dir(h))
    }
    if old.location != new.location {
        var h = old; h.location = new.location
        codes.append("location_rule." + dir(h))
    }
    if old.siteId != new.siteId || old.alsoWebsite != new.alsoWebsite {
        var h = old; h.siteId = new.siteId; h.alsoWebsite = new.alsoWebsite
        codes.append("website_rule." + dir(h))
    }
    return codes
}
/// Keyed by ApplicationToken — Apple's own opaque, Codable, Hashable identifier for a
/// selected app. Never resolvable back to a bundle id or readable name from app code
/// (by Apple's design, see AppBlocking.swift's header comment); the native rule-editor
/// screen renders a real name/icon for the person editing via SwiftUI's own Label(token),
/// which Apple provides specifically for this situation, but this code never sees that
/// string itself.
final class AppBlockingRulesStore {
    static let shared = AppBlockingRulesStore()
    private let suiteName = "group.com.mtlogos.app"
    private let key = "mtlogos.appBlockingRules"
    private var defaults: UserDefaults? { UserDefaults(suiteName: suiteName) }

    func loadAll() -> [ApplicationToken: AppBlockRule] {
        guard let data = defaults?.data(forKey: key),
              let decoded = try? JSONDecoder().decode([ApplicationToken: AppBlockRule].self, from: data)
        else { return [:] }
        return decoded
    }

    func saveAll(_ rules: [ApplicationToken: AppBlockRule]) {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        defaults?.set(data, forKey: key)
    }

    func rule(for token: ApplicationToken) -> AppBlockRule {
        loadAll()[token] ?? AppBlockRule()
    }

    func setRule(_ rule: AppBlockRule, for token: ApplicationToken) {
        var all = loadAll()
        var normalized = rule
        normalized.normalize()
        all[token] = normalized
        saveAll(all)
    }

    /// Last known inside/outside state for an app's location rule, written by the main app's LocationRuleMonitor and
    /// read by the monitor extension before it lifts a shield. nil = unknown = treated as NOT allowed.
    func locationInside(for token: ApplicationToken) -> Bool? {
        defaults?.object(forKey: "mtlogos.locInside." + tokenKey(token)) as? Bool
    }

    func setLocationInside(_ inside: Bool?, for token: ApplicationToken) {
        let k = "mtlogos.locInside." + tokenKey(token)
        if let inside { defaults?.set(inside, forKey: k) } else { defaults?.removeObject(forKey: k) }
    }

    /// 2026-12-30 (Kanyon: "in the right time window ... and yet the block has not lifted"): when and how the place answer was last
    /// decided, so the rule screen can say it plainly. On this phone only; numbers only (time, reading error in metres, source), no position.
    /// source: "gps" (a sharp reading), "rough" (a reading too rough to tell), "ring" (iOS's rough area alert).
    func setPlaceNote(source: String, accuracy: Double?, for token: ApplicationToken, at now: Date = Date()) {
        var d: [String: Any] = ["src": source, "t": now.timeIntervalSince1970]
        if let accuracy { d["acc"] = accuracy }
        defaults?.set(d, forKey: "mtlogos.locNote." + tokenKey(token))
    }
    func placeNote(for token: ApplicationToken) -> (source: String, at: Date, accuracy: Double?)? {
        guard let d = defaults?.dictionary(forKey: "mtlogos.locNote." + tokenKey(token)), let s = d["src"] as? String, let t = d["t"] as? Double else { return nil }
        return (s, Date(timeIntervalSince1970: t), d["acc"] as? Double)
    }

    func removeRule(for token: ApplicationToken) {
        var all = loadAll()
        all.removeValue(forKey: token)
        saveAll(all)
    }

    /// Last time each app's shield was lifted — used by the extension to enforce
    /// cooldownMinutes (tier 3), since DeviceActivityMonitor's own primitives are
    /// cumulative-usage thresholds and fixed calendar intervals, not a direct
    /// "time since last open" concept. See MonitorExtension.swift's header comment
    /// for the honest limits of this approximation.
    func lastUnshieldTime(for token: ApplicationToken) -> Date? {
        guard let data = defaults?.data(forKey: "mtlogos.lastUnshield." + tokenKey(token)) else { return nil }
        return try? JSONDecoder().decode(Date.self, from: data)
    }

    func setLastUnshieldTime(_ date: Date, for token: ApplicationToken) {
        guard let data = try? JSONEncoder().encode(date) else { return }
        defaults?.set(data, forKey: "mtlogos.lastUnshield." + tokenKey(token))
    }

    /// 2026-10-12, real bug found in a security audit: MonitorExtension's tryUnshield()
    /// only ever checked clock-tamper and cooldown before lifting a shield — it had no
    /// idea whether THIS period's budget or session threshold had already fired. A rule
    /// with two unlock windows in the same day (the data model explicitly allows this)
    /// could exhaust its budget in the first window, get correctly re-shielded by
    /// eventDidReachThreshold, and then have that shield silently undone the moment the
    /// SECOND window's own intervalDidStart fired — budget/session enforcement bypassed
    /// for the rest of the period just by having more than one window. Recording which
    /// day/week period a threshold fired in (and checking it before ever lifting a
    /// shield again) closes that: a later window in the SAME period can no longer undo
    /// an already-earned shield, while a new day/week naturally clears it just by the
    /// period key changing, with no explicit reset step needed.
    func thresholdFiredPeriodKey(for token: ApplicationToken) -> String? {
        defaults?.string(forKey: "mtlogos.thresholdFired." + tokenKey(token))
    }

    func setThresholdFiredPeriodKey(_ key: String, for token: ApplicationToken) {
        // 2026-12-19: a later day mark must not shorten a used-up week mark that is still running.
        if thresholdFiredPeriodKey(for: token) == AppBlockingRulesStore.periodKey(for: .week) { return }
        defaults?.set(key, forKey: "mtlogos.thresholdFired." + tokenKey(token))
    }

    /// A stable string identifying "which day" or "which week" a moment in time falls
    /// in, matching whichever BudgetPeriod a rule actually uses — the key changing is
    /// what lets a threshold-fired record naturally expire at the real period boundary
    /// with no separate cleanup/reset code needed.
    static func periodKey(for period: BudgetPeriod, at date: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        switch period {
        case .day:
            let c = cal.dateComponents([.year, .month, .day], from: date)
            return "d\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
        case .week:
            let c = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            return "w\(c.yearForWeekOfYear ?? 0)-\(c.weekOfYear ?? 0)"
        }
    }

    /// 2026-12-19: a used-up mark holds until ITS OWN day or week ends, whatever the rule says now. Comparing only with the
    /// rule's current period let a Day/Week switch (which needs no approval when it is stricter) lift a used-up limit.
    func limitStillFired(for token: ApplicationToken, at date: Date = Date()) -> Bool {
        guard let fired = thresholdFiredPeriodKey(for: token) else { return false }
        return fired == AppBlockingRulesStore.periodKey(for: .day, at: date) || fired == AppBlockingRulesStore.periodKey(for: .week, at: date)
    }

    private func tokenKey(_ token: ApplicationToken) -> String {
        guard let data = try? JSONEncoder().encode(token) else { return "unknown" }
        return data.base64EncodedString()
    }
}

/* "Prevent time change" (2026-10-11, Kanyon: "a toggle that blocks the user from
   changing the time bypassing the blocking"). Real talk, stated plainly rather than
   oversold: no sandboxed, non-MDM-supervised app can actually PREVENT someone from
   opening Settings and changing the system clock — that's a hard iOS restriction, not
   a gap in this code. What a real app CAN do is DETECT when the clock looks like it
   jumped in a way real elapsed time can't explain, and respond defensively (stay
   blocked rather than trust a suspicious clock) — that's what this does. Not
   foolproof, same honest limit as every other accountability feature in this app;
   catches the common case (someone winds the clock forward/back to dodge an unlock
   window or reset a budget) rather than a truly determined, technically sophisticated
   attempt. */
struct ClockIntegrityGuard {
    private static let suiteName = "group.com.mtlogos.app"
    private static let wallKey = "mtlogos.clockCheck.wall"
    private static let uptimeKey = "mtlogos.clockCheck.uptime"
    // 2026-11-25: the baseline now uses a clock that KEEPS COUNTING WHILE THE PHONE SLEEPS (see
    // continuousUptime()). The old ProcessInfo.systemUptime stops while the phone is asleep, so any
    // time the phone was locked for more than 5 minutes made wall-clock time look like it had jumped
    // ahead of "uptime" and set the tampered flag for no reason (the red "Looked tampered with").
    // Separate key so an old baseline from the previous clock is never compared with the new one.
    private static let cuptimeKey = "mtlogos.clockCheck.cuptime"
    private static let tamperedAtKey = "mtlogos.clockCheck.tamperedAt"
    private static func continuousUptime() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000.0
    }
    private static let tamperedKey = "mtlogos.clockCheck.tampered"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: suiteName) }

    /// Call on every app launch and every time the monitor extension fires. Compares
    /// wall-clock time elapsed since the last check against ProcessInfo's systemUptime
    /// (monotonic — unaffected by the user changing the wall clock, only reset by an
    /// actual reboot). A real device reboot also resets uptime, which would otherwise
    /// look identical to "clock wound backward" — guarded against separately below.
    /// Returns true if this check found the clock looking tampered with.
    @discardableResult
    static func checkAndRecord() -> Bool {
        let now = Date().timeIntervalSince1970
        let uptime = continuousUptime()
        defer { defaults?.set(now, forKey: wallKey); defaults?.set(uptime, forKey: cuptimeKey) }
        guard let lastWall = defaults?.double(forKey: wallKey), lastWall > 0,
              defaults?.object(forKey: cuptimeKey) != nil,
              let lastUptime = defaults?.double(forKey: cuptimeKey) else { return false }
        let wallDelta = now - lastWall
        let uptimeDelta = uptime - lastUptime
        guard uptimeDelta >= 0 else {
            /* 2026-10-12, real gap found in a security audit: a reboot used to be
               treated as "nothing to check" — the easiest real evasion of this whole
               guard is change the clock, then reboot, which lands here every time and
               walks away clean, with the new (tampered) time becoming the trusted
               baseline for every future check with no record it ever happened. A
               local reboot can forge the monotonic-uptime signal this guard otherwise
               relies on, but it can't forge what time the real server thinks it is.
               Fires a best-effort, fire-and-forget cross-check against the server's
               own clock (the Date header any HTTPS response already carries — no new
               server route needed) specifically for this case. Async, so it can't
               change this function's synchronous return value for this call; it sets
               the same tamperedKey flag retroactively if the server disagrees. */
            verifyAgainstServerTime()
            return false
        }
        let drift = abs(wallDelta - uptimeDelta)
        let tampered = drift > 300   // 5-minute tolerance for normal NTP/timezone edge cases
        if tampered {
            defaults?.set(true, forKey: tamperedKey)
            defaults?.set(now, forKey: tamperedAtKey)
        } else if defaults?.bool(forKey: tamperedKey) == true {
            // The flag still keeps shields from lifting while it is set. With the visible Dismiss link gone,
            // it clears itself once the clock has read clean for an hour (stricter than the old instant Dismiss).
            let at = defaults?.double(forKey: tamperedAtKey) ?? 0
            if at == 0 || now - at > 3600 { defaults?.set(false, forKey: tamperedKey) }
        }
        return tampered
    }

    /// Best-effort async cross-check against the server's own clock — not something a
    /// local reboot can forge, unlike ProcessInfo.systemUptime. See checkAndRecord()'s
    /// reboot branch above for why this exists. Silently does nothing if the network
    /// is unreachable; that's the same honest limit as the rest of this guard (a
    /// deliberately offline device is already outside what any client-side check
    /// alone can ever catch).
    private static func verifyAgainstServerTime() {
        guard let url = URL(string: "https://mtlogos.com/manifest.webmanifest") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { _, response, _ in
            guard let http = response as? HTTPURLResponse,
                  let dateString = http.value(forHTTPHeaderField: "Date") else { return }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let serverDate = formatter.date(from: dateString) else { return }
            let drift = abs(Date().timeIntervalSince1970 - serverDate.timeIntervalSince1970)
            if drift > 300 {
                defaults?.set(true, forKey: tamperedKey)
                defaults?.set(Date().timeIntervalSince1970, forKey: tamperedAtKey)
            }
        }.resume()
    }

    /// Whether the most recent check (from either the main app or the extension) found
    /// tampering — surfaced to the web UI so the person (and eventually their
    /// accountability partner) can see it happened, rather than it being silent.
    static func wasTamperedRecently() -> Bool {
        if !DesiredProtection.clockGuardOn { return false }   // the person (through layer locking when it is on) turned the clock check off
        return defaults?.bool(forKey: tamperedKey) ?? false
    }

    /// 2026-11-23, real report: "the toggle won't stay on and keeps giving red error" —
    /// dismissing used to only clear tamperedKey, never the wall/uptime baseline that
    /// caused the flag in the first place. The very next checkAndRecord() call (from
    /// either the app or the extension, often seconds later) re-compared against that
    /// SAME stale baseline, got the SAME drift, and re-flagged tampered immediately —
    /// dismiss could never actually stick. A dismiss is the person saying "that reading
    /// was wrong, start over" — so it now also re-stamps wallKey/uptimeKey to right now,
    /// the same reset checkAndRecord() itself does on every real check, so the NEXT
    /// check measures fresh elapsed time instead of re-litigating the same old gap.
    static func clearTamperFlag() {
        defaults?.set(false, forKey: tamperedKey)
        defaults?.set(Date().timeIntervalSince1970, forKey: wallKey)
        defaults?.set(continuousUptime(), forKey: cuptimeKey)
    }
}

/// Shield reconciler (2026-11-29). Root cause of "unlocked window, shield still up": time-only rules were only
/// ever lifted by the monitor extension's intervalDidStart at the window START boundary, and applyRule() /
/// reapplySavedShield() re-shield an app unconditionally. A rule saved, or the app opened, after the boundary
/// therefore left the shield up until the next day's start. This computes, from the saved rules and the current
/// time, what every app's shield should be right now and applies it. Called on app foreground, launch, after
/// every rule save, and on every monitor extension wake. It lifts ONLY when every condition allows (not
/// fully blocked, no clock-tamper flag, inside a window, location allows or no location rule, this period's
/// budget/session threshold not fired, cooldown elapsed). Anything else shields.
/// 2026-12-13 (UNCOMPILED): "Turn off app blocking" only PAUSES. The saved apps, pending marks and rules are never touched.
/// In the App Group so the monitor extension sees it too. The DNS guard and every adult / website-list block ignore it.
enum AppBlockingPause {
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    static var on: Bool { group?.bool(forKey: "mtlogos.appBlockingPaused") ?? false }
    static func set(_ v: Bool) { group?.set(v, forKey: "mtlogos.appBlockingPaused") }
}

enum ShieldReconciler {
    static func reconcile(_ store: ManagedSettingsStore = ManagedSettingsStore(), now: Date = Date()) {
        let rulesStore = AppBlockingRulesStore.shared
        let tampered = ClockIntegrityGuard.wasTamperedRecently()
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        let minuteOfDay = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        let paused = AppBlockingPause.on
        var apps = store.shield.applications ?? []
        let before = apps
        if paused { apps = []; store.shield.applicationCategories = nil }
        var reasonCounts: [String: Int] = [:]
        for (token, rule) in rulesStore.loadAll() where !paused {
            // 2026-12-02: ONE pure decision (RuleDecision) shared with the editor's "why is this blocked" line and mirrored by the offline tests.
            let limitFired = rulesStore.limitStillFired(for: token, at: now)
            let reason = RuleDecision.evaluate(rule, minuteOfDay: minuteOfDay, locationInside: rulesStore.locationInside(for: token), tampered: tampered, limitFired: limitFired)
            reasonCounts[reason.rawValue, default: 0] += 1
            let allowed = (reason == .allowed)
            if !allowed {
                apps.insert(token)
            } else if apps.contains(token) {
                // Lifting a shield that is up: honor the cooldown gap like tryUnshield does.
                if let cooldown = rule.cooldownMinutes, let last = rulesStore.lastUnshieldTime(for: token),
                   now.timeIntervalSince(last) < Double(cooldown) * 60 { continue }
                apps.remove(token)
                rulesStore.setLastUnshieldTime(now, for: token)
            }
        }
        if apps != before { store.shield.applications = apps.isEmpty ? nil : apps }
        DecisionLog.record(reasonCounts, now: now)
        // 2026-11-29: the website follows the app. A site's domains are blocked exactly while that app's shield is up.
        var domains = CustomSites.hosts   // the person's own list is always blocked
        for (token, rule) in rulesStore.loadAll() where rule.websiteOn && apps.contains(token) {
            if let site = KnownSites.site(rule.siteId) { site.hosts.forEach { domains.insert($0) } }
        }
        WebDomainBlocker.apply(domains, adult: DesiredProtection.adultContent, store)
    }
}

/// Applies the website half of app rules through ManagedSettings webContent (string-built domains; WebDomain tokens
/// cannot be built from strings). SAFE FAILURE: if the block cannot be confirmed after writing it, the app rule still
/// works and lastApplyOk reads false so the editor can say plainly that the website part is not active.
enum WebDomainBlocker {
    private static let okKey = "mtlogos.webBlockApplyOk"
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    /// False only when the last apply wanted domains blocked but readback did not match.
    static var lastApplyOk: Bool { group?.object(forKey: okKey) as? Bool ?? true }
    /// 2026-12-01: .auto() is the Screen Time adult-content filter (works in Safari); .specific() only blocks the listed
    /// domains and is reported not to apply in Safari, so it is used only when the adult filter is off. The readback
    /// decides lastApplyOk, so a block that did not stick is reported, never assumed.
    /// 2026-12-04: search loopholes Apple's adult filter does not treat as adult (Yandex and its own names, the same ones on the
    /// Switchback DNS list), blocked by Apple's filter itself so they stay blocked with DNS off and the app closed.
    /// 2026-12-07: the built-in list moved to its own file, BypassDomains.swift (search engines with weak SafeSearch, web proxies, cache and
    /// archive copies, translate and AMP proxies). The person's own sites now come FIRST and the built-ins fill what is left.
    /// Apple's limit: 50 domains for the filter list. Source: Apple's WebContentSettings.FilterPolicy.all(except:) page says "up to 50 web
    /// domains"; the .auto page itself could not be fetched when this was written, so the limit is one constant here and the readback in
    /// apply() decides (lastApplyOk reads false if Apple stored fewer than asked).
    /// Build 81: the 50 is split 35 built-in (BypassDomains.primary35, highest risk) + 15 for the person's own sites (BypassDomains.reservedForOwn).
    /// The arithmetic below already gives exactly that: own sites go in first, built-ins fill what is left, so fewer than 15 own sites means more
    /// built-ins (no slot is left empty), and more than 15 own sites means the lowest-ranked built-ins make room (own sites are never dropped
    /// for a built-in). Built-ins that do not fit are tried in the overflow store, so none is ever removed from the list.
    static let appleMax = 50
    private static let userDroppedKey = "mtlogos.web.userDropped", builtInDroppedKey = "mtlogos.web.builtInDropped"
    /// How many of the person's own sites did not fit in the 50 (they are NOT blocked), and how many built-ins were left out to make room.
    static var userSitesDropped: Int { group?.integer(forKey: userDroppedKey) ?? 0 }
    static var builtInsDropped: Int { group?.integer(forKey: builtInDroppedKey) ?? 0 }
    /// 2026-12-06 (UNCOMPILED, see liam\STRONG-SITE-BLOCKING.md): Apple forum reports say .specific() does NOT apply in Safari on
    /// iOS 26 (it does in other apps' web views), while .auto() does. So when the person has their own blocked sites but Block adult
    /// content is off, the sites are carried by .auto(domains) too. Honest side effect: .auto also switches on Apple's adult filter.
    /// Set to false to go back to .specific (then Safari may not honor the list, other browsers do).
    static let useAutoCarrierForCustomSites = true
    /// True when the Screen Time web block is really in the store (readback) and something is meant to be blocked by it.
    /// Used for the "DNS is off, Screen Time blocking is still active" notice and the partner alert text.
    static var screenTimeWebActive: Bool { (DesiredProtection.adultContent || !CustomSites.hosts.isEmpty) && lastApplyOk }
    static func apply(_ requested: Set<String>, adult: Bool, _ store: ManagedSettingsStore) {
        let carrierAuto = adult || (useAutoCarrierForCustomSites && !requested.isEmpty)   // .auto carries the list
        // 2026-12-07: the person's own sites have priority. Count them first (cap 50), then add the built-in bypass list (only while
        // Block adult content is on) into whatever room is left, cut from the bottom. What did not fit is recorded so the page can say so.
        let own = requested.sorted()
        let ownKept = Array(own.prefix(appleMax))
        var domains = Set(ownKept)
        var builtInLeftOut = 0
        var leftover: [String] = []   // build 80: built-ins past the 50, tried in a SECOND named store (see below)
        if adult {
            let extra = BypassDomains.builtIn.filter { !domains.contains($0) }
            let kept = extra.prefix(max(0, appleMax - ownKept.count))
            domains.formUnion(kept)
            builtInLeftOut = extra.count - kept.count
            leftover = Array(extra.dropFirst(kept.count))
        }
        group?.set(own.count - ownKept.count, forKey: userDroppedKey)
        group?.set(builtInLeftOut, forKey: builtInDroppedKey)
        let wd = Set(domains.map { WebDomain(domain: $0) })
        func matches() -> Bool {
            switch store.webContent.blockedByFilter {
            case .auto(let s, _)?: return carrierAuto && Set(s.compactMap { $0.domain }) == domains
            case .specific(let s)?: return !carrierAuto && Set(s.compactMap { $0.domain }) == domains
            case nil: return !carrierAuto && domains.isEmpty
            default: return false
            }
        }
        if !matches() {
            if carrierAuto { store.webContent.blockedByFilter = .auto(wd, except: []) }
            else { store.webContent.blockedByFilter = domains.isEmpty ? nil : .specific(wd) }
        }
        // Build 80 (UNCOMPILED, UNVERIFIED ON A DEVICE): Apple documents 50 for one list; it does not say whether a second named store adds more.
        // Best effort, strengthen only: whatever did not fit goes to its own named store as another .auto list; the main store and lastApplyOk are
        // untouched. Cleared when Block adult content is off or nothing is left over.
        let ov = ManagedSettingsStore(named: ManagedSettingsStore.Name("mtlogos.webOverflow"))
        if adult && !leftover.isEmpty {
            var same = false
            if case .auto(let cur, _)? = ov.webContent.blockedByFilter { same = Set(cur.compactMap { $0.domain }) == Set(leftover) }
            if !same { ov.webContent.blockedByFilter = .auto(Set(leftover.map { WebDomain(domain: $0) }), except: []) }
        } else if ov.webContent.blockedByFilter != nil {
            ov.webContent.blockedByFilter = nil
        }
        group?.set(matches(), forKey: okKey)
    }
}

/// Desired-state protection (2026-11-29). The person's choice to "Block uninstalling apps" is stored in the App Group
/// (readable by the monitor extension too) and is NEVER cleared by a status read, a launch, a rules reset or an
/// authorization hiccup. Only an explicit, approved turn-off through setDeletionBlocked(false) clears it. Everything
/// that can re-apply (launch, foreground, every monitor wake, authorization settling, a status read) calls
/// reapply(), which only ever writes denyAppRemoval = true.
enum DesiredProtection {
    private static let key = "mtlogos.desired.denyRemoval"
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    /// Pulls an older standard-defaults flag (builds before this one) into the shared store, once.
    static func migrate(legacyFlag: Bool) {
        if legacyFlag, group?.object(forKey: key) == nil { group?.set(true, forKey: key) }
    }
    static var deletionBlocked: Bool { group?.bool(forKey: key) ?? false }
    /// 2026-12-01: Block changing time settings. ON by default (it always was). Only the in-app switch changes it.
    static var clockGuardOn: Bool { group?.object(forKey: "mtlogos.clockGuard.on") as? Bool ?? true }
    static func setClockGuard(_ on: Bool) { group?.set(on, forKey: "mtlogos.clockGuard.on") }
    /// 2026-12-01: Block adult content, kept in the App Group like the uninstall block. Applied through the Screen Time
    /// web filter (WebContentSettings .auto), which iOS Settings cannot switch off without removing Screen Time access.
    static var adultContent: Bool { group?.bool(forKey: "mtlogos.desired.adultContent") ?? false }
    static func setAdultContent(_ on: Bool) { group?.set(on, forKey: "mtlogos.desired.adultContent") }
    static func setDeletionBlocked(_ on: Bool) { group?.set(on, forKey: key) }
    static func reapply(_ store: ManagedSettingsStore = ManagedSettingsStore()) {
        if deletionBlocked, store.application.denyAppRemoval != true { store.application.denyAppRemoval = true }
    }
}

/// DNS guard (2026-12-03). Apple gives apps NO way to lock the DNS choice in Settings (no ManagedSettings DNS/network setting;
/// the DNS profile's "Prohibit disablement" is MDM only). Substitute: while Block adult content is on and Switchback DNS was set
/// up but is not selected, the main browsers are blocked (hidden) through Screen Time, in their OWN named store so clearing it
/// never touches any other block. Apple's adult web filter (.auto) stays on either way. Only the main app reads the DNS state
/// (dnsOff); the monitor extension only re-applies what was stored. Never includes this app, Phone, Messages, Maps or Settings.
enum DnsGuard {
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    static let storeName = ManagedSettingsStore.Name("mtlogos.dnsGuard")
    static let browsers = ["com.apple.mobilesafari", "com.google.chrome.ios", "org.mozilla.ios.Firefox", "org.mozilla.ios.Focus",
                           "com.microsoft.msedge", "com.brave.ios.browser", "com.duckduckgo.mobile.ios"]
    /// The person's switch. ON by default; turning it off is a loosening (partner gate in the page).
    static var on: Bool { group?.object(forKey: "mtlogos.dnsGuard.on") as? Bool ?? true }
    static func setOn(_ v: Bool) { group?.set(v, forKey: "mtlogos.dnsGuard.on") }
    /// Last DNS reading by the main app: Switchback DNS set up (or was on) but not selected now.
    static var dnsOff: Bool { group?.bool(forKey: "mtlogos.dnsGuard.dnsOff") ?? false }
    static func setDnsOff(_ v: Bool) { group?.set(v, forKey: "mtlogos.dnsGuard.dnsOff") }
    static var wanted: Bool { DesiredProtection.adultContent && on && dnsOff }
    /// True when the browser block is really in the store (readback), not just wanted.
    static var applied: Bool { ManagedSettingsStore(named: storeName).application.blockedApplications?.isEmpty == false }
    static func apply() {
        let s = ManagedSettingsStore(named: storeName)
        if wanted {
            let want = Set(browsers.map { Application(bundleIdentifier: $0) })
            if s.application.blockedApplications != want { s.application.blockedApplications = want }
            // Every app with a rule is shielded too, even inside its unlock time or place, until DNS is back.
            let apps = Set(AppBlockingRulesStore.shared.loadAll().keys)
            let shieldWant: Set<ApplicationToken>? = apps.isEmpty ? nil : apps
            if s.shield.applications != shieldWant { s.shield.applications = shieldWant }
        } else {
            if s.application.blockedApplications != nil { s.application.blockedApplications = nil }
            if s.shield.applications != nil { s.shield.applications = nil }
        }
    }
}

/// The person's own "Blocked websites" list (2026-11-30), kept in the App Group so the monitor extension can apply it
/// too. It is blocked on the device with the Screen Time website block, so it works with Content blocking OFF.
enum CustomSites {
    private static let key = "mtlogos.customSites"
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    static var domains: [String] { group?.stringArray(forKey: key) ?? [] }
    static func set(_ list: [String]) {
        let ok = list.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && $0.contains(".") && !$0.contains("/") }
        group?.set(Array(Set(ok)).sorted(), forKey: key)
    }
    static var hosts: Set<String> { Set(domains.flatMap { [$0, "www." + $0] }) }
}

/// Screen Time access watch (2026-12-01). iOS lets the user remove an app's Screen Time access in iPhone Settings, and no app can
/// stop that. What we can do: notice it (status not approved, or a wanted block that will not stay applied), remember it in the
/// App Group (the monitor extension can set it too), tell the server so the partner log shows it (once per event), and re-apply
/// everything as soon as access is back. The status API can read "approved" for a while after a revoke, so the readback checks count too.
enum ScreenTimeWatch {
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    private static let lostKey = "mtlogos.screenTime.lost", reportedKey = "mtlogos.screenTime.reported"
    static var lost: Bool { group?.bool(forKey: lostKey) ?? false }
    static var reported: Bool { group?.bool(forKey: reportedKey) ?? false }
    static func markReported() { group?.set(true, forKey: reportedKey) }
    /// Returns true when protection is wanted but Screen Time is not really in effect right now.
    @discardableResult
    static func check(_ store: ManagedSettingsStore = ManagedSettingsStore()) -> Bool {
        let wanted = DesiredProtection.adultContent || DesiredProtection.deletionBlocked || !AppBlockingRulesStore.shared.loadAll().isEmpty || !CustomSites.hosts.isEmpty   // 2026-12-07: the person's own blocked sites count too
        var bad = false
        if wanted {
            bad = AuthorizationCenter.shared.authorizationStatus != .approved
            if !bad && (DesiredProtection.adultContent || !CustomSites.hosts.isEmpty) && !WebDomainBlocker.lastApplyOk { bad = true }
            if !bad && DesiredProtection.deletionBlocked && store.application.denyAppRemoval != true { bad = true }
        }
        if bad { if !lost { group?.set(true, forKey: lostKey); group?.set(false, forKey: reportedKey) } }
        else { group?.set(false, forKey: lostKey); group?.set(false, forKey: reportedKey); group?.set(false, forKey: "mtlogos.st.pingedLost") }
        return bad
    }
}

/// Phone check-in (2026-12-01). The phone tells the server "I am alive, protection is on/off" with a secret ping id (no cookie, no IP stored by us,
/// no device id), so the server can notice a phone that went quiet (app deleted, phone off). Called from the app on foreground and from the
/// monitor extension on its wakes (best effort: iOS may end the extension before the request finishes). At most once per 6 hours.
enum PhoneCheckIn {
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    private static let tokenKey = "mtlogos.hb.token", lastKey = "mtlogos.hb.last"
    static var token: String? { group?.string(forKey: tokenKey) }
    static func setToken(_ t: String) { group?.set(t, forKey: tokenKey) }
    static func ping(force: Bool = false) {
        guard let tok = token, tok.count == 32 else { return }
        let last = group?.double(forKey: lastKey) ?? 0
        // 2026-12-07 (UNCOMPILED): when Screen Time access was just revoked, tell the server on THIS ping even if the 6-hour wait has not passed
        // and even if the app is closed (the monitor extension pings too), so the partner is told without waiting for the next app open. Sent once per
        // event (st=1 only on the first successful ping after the loss); the server de-duplicates against the app's own report.
        let lostNow = ScreenTimeWatch.lost
        let stFlag = lostNow && !(group?.bool(forKey: "mtlogos.st.pingedLost") ?? false)
        if !force, !stFlag, Date().timeIntervalSince1970 - last < 6 * 3600 { return }
        let protect = DesiredProtection.adultContent || DesiredProtection.deletionBlocked || !AppBlockingRulesStore.shared.loadAll().isEmpty
        guard let url = URL(string: "https://mtlogos.com/api/blocking/ping/\(tok)?p=\(protect ? 1 : 0)\(stFlag ? "&st=1" : "")") else { return }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "GET"
        group?.set(Date().timeIntervalSince1970, forKey: lastKey)
        let g = group
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            if stFlag, (resp as? HTTPURLResponse)?.statusCode == 200 { g?.set(true, forKey: "mtlogos.st.pingedLost") }
        }.resume()
    }
}

/// Why an app is blocked or allowed right now (2026-12-02). PURE: no stores, no clock, no location; everything comes in as arguments, so it is easy to
/// mirror in the offline tests (worker/test-rule-evaluator.mjs). Rule: times AND place must both allow; a time limit that is used up also blocks.
enum RuleBlockReason: String { case allowed, fullBlock, clockTamper, outsideTimes, outsidePlace, inBlockedPlace, unknownPlace, limitReached }
enum RuleDecision {
    static func evaluate(_ rule: AppBlockRule, minuteOfDay: Int, locationInside: Bool?, tampered: Bool, limitFired: Bool) -> RuleBlockReason {
        if tampered { return .clockTamper }
        if rule.isFullyBlocked { return .fullBlock }
        if !rule.unlockWindows.isEmpty, !rule.unlockWindows.contains(where: { $0.contains(minuteOfDay: minuteOfDay) }) { return .outsideTimes }
        if let loc = rule.location, !rule.locationAllows(inside: locationInside) {
            if locationInside == nil { return .unknownPlace }
            return loc.allowInside ? .outsidePlace : .inBlockedPlace
        }
        // 2026-12-19 (UNCOMPILED): a used-up mark only counts while the rule still has a time limit, so turning the limit off really lifts it.
        if limitFired && rule.budgetMinutes != nil { return .limitReached }
        return .allowed
    }
    static func text(_ r: RuleBlockReason) -> String {
        switch r {
        case .allowed: return "Allowed now"
        case .fullBlock: return "Blocked now: full block"
        case .clockTamper: return "Blocked now: your clock looked changed"
        case .outsideTimes: return "Blocked now: outside your unlock times"
        case .outsidePlace: return "Blocked now: outside the allowed place"
        case .inBlockedPlace: return "Blocked now: you are in a blocked place"
        case .unknownPlace: return "Blocked now: your place is not known yet"
        case .limitReached: return "Blocked now: your time limit is used up"
        }
    }
    /// 2026-12-30: one short "what to do" line for the rule screen (nil when there is nothing to do).
    static func fix(_ r: RuleBlockReason) -> String? {
        switch r {
        case .outsidePlace: return "Opens inside the circle. Already there? Tap Check my place."
        case .unknownPlace: return "Tap Check my place. Needs Location: Always, Precise on."
        case .inBlockedPlace: return "Opens once you leave the circle."
        default: return nil
        }
    }
    /// The same decision for one saved rule, read from the stores right now (used by the rule screen).
    static func nowReason(token: ApplicationToken, rule: AppBlockRule, now: Date = Date()) -> RuleBlockReason {
        let rs = AppBlockingRulesStore.shared
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        let limitFired = rs.limitStillFired(for: token, at: now)
        return evaluate(rule, minuteOfDay: (c.hour ?? 0) * 60 + (c.minute ?? 0), locationInside: rs.locationInside(for: token), tampered: ClockIntegrityGuard.wasTamperedRecently(), limitFired: limitFired)
    }
}

/// Small local diagnostic log (App Group, last 30 lines, counts only: no coordinates, no app names). One line per change of outcome.
enum DecisionLog {
    private static var group: UserDefaults? { UserDefaults(suiteName: "group.com.mtlogos.app") }
    private static let key = "mtlogos.decision.log"
    static var lines: [String] { group?.stringArray(forKey: key) ?? [] }
    static func record(_ counts: [String: Int], now: Date = Date()) {
        guard !counts.isEmpty else { return }
        let body = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        var l = lines
        if let last = l.last, last.hasSuffix(body) { return }
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        l.append(String(format: "%02d:%02d ", c.hour ?? 0, c.minute ?? 0) + body)
        group?.set(Array(l.suffix(30)), forKey: key)
    }
}