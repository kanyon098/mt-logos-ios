import CoreLocation
import FamilyControls
import ManagedSettings
import MapKit
import SwiftUI

/* Per-app conditional blocking rules - the UI half of AppBlockingRules.swift. Native,
   not web, because Label(token) (Apple's own SwiftUI view for rendering a real app
   icon/name from an otherwise-opaque ApplicationToken) only exists in this framework;
   the web app never receives anything readable enough to build this screen itself. */

struct AppRuleListView: View {
    let tokens: [ApplicationToken]
    /// 2026-10-30, Kanyon: "you should be able to make any blocking more tight while
    /// the block is active, but not less tight unless the partner unlocks it." When
    /// false, AppRuleEditView still lets every tightening edit through - it only
    /// reverts (and warns about) an edit that would loosen the rule below what it
    /// already was. See appBlockRuleIsTighterOrEqual() in AppBlockingRules.swift.
    let canEdit: Bool
    /// 2026-11-28: true when layer locking is on (an accepted partner exists). Tightening changes then ask "Lock this in?" first.
    let layerLocking: Bool
    /// 2026-11-24: apps that were just added and are NOT blocked yet. They show "Not blocked yet" and
    /// only get a rule (and a shield) when Save or Full block is confirmed in their editor.
    let pendingTokens: Set<ApplicationToken>
    let onConfirm: (ApplicationToken, AppBlockRule) -> Void
    let onSave: (ApplicationToken, AppBlockRule) -> Void
    let onDone: () -> Void
    @State private var rules: [ApplicationToken: AppBlockRule] = AppBlockingRulesStore.shared.loadAll()
    @State private var stillPending: Set<ApplicationToken> = []

    var body: some View {
        NavigationView {
            List(tokens, id: \.self) { token in
                NavigationLink(destination: AppRuleEditView(
                    rule: rules[token] ?? AppBlockRule(),
                    canEdit: canEdit,
                    layerLocking: layerLocking,
                    isPending: stillPending.contains(token),
                    reasonText: { RuleDecision.text(RuleDecision.nowReason(token: token, rule: AppBlockingRulesStore.shared.rule(for: token))) },
                    onConfirm: { confirmed in
                        rules[token] = confirmed
                        stillPending.remove(token)
                        onConfirm(token, confirmed)
                    },
                    onChange: { newRule in
                        rules[token] = newRule
                        onSave(token, newRule)
                    }
                )) {
                    HStack {
                        Label(token)
                        Spacer()
                        Text(summary(for: rules[token] ?? AppBlockRule(), token: token))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .onAppear { if stillPending.isEmpty { stillPending = pendingTokens } }
            .navigationTitle("Blocking rules")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onDone() }
                }
            }
        }
    }

    private func summary(for rule: AppBlockRule, token: ApplicationToken? = nil) -> String {
        if let token, stillPending.contains(token) { return "Not blocked yet" }
        if rule.isFullyBlocked { return "Blocked" }
        if rule.location == nil && rule.unlockWindows.isEmpty { return "Rules off" }
        if rule.location != nil { return rule.unlockWindows.isEmpty ? "Location only" : "Scheduled + location" }
        if rule.sessionLimitMinutes != nil { return "Scheduled, limited" }
        if rule.cooldownMinutes != nil { return "Scheduled, cooldown" }
        if rule.budgetMinutes != nil { return "Scheduled, budget" }
        return "Scheduled"
    }
}

/// The four tiers, always in this order, each only enabled once the one above it is on
/// - Kanyon's exact spec: "default is fully block and then from there you can say
/// unlock at these times. Then... total time allotted per day or per week. And
/// then... how much time between opens. And then... how long a session can be."
struct AppRuleEditView: View {
    @State var rule: AppBlockRule
    let canEdit: Bool
    let layerLocking: Bool
    /// True for an app that was just added and is not blocked yet. In that mode nothing is applied
    /// while he edits (commit() does not call onChange); Save / Full block calls onConfirm once.
    let onConfirm: (AppBlockRule) -> Void
    let onChange: (AppBlockRule) -> Void
    @State private var isPending: Bool

    /// The last rule that was actually either tighter-or-equal, or explicitly allowed
    /// because canEdit was true at the time - what an invalid (loosening, !canEdit)
    /// edit reverts back to. See commit() below.
    @State private var lastGoodRule: AppBlockRule
    @State private var warning: String? = nil

    @State private var hasWindows: Bool
    @State private var hasBudget: Bool
    @State private var hasCooldown: Bool
    @State private var hasSessionLimit: Bool
    // 2026-11-26: per-app location rule (see LocationRule in AppBlockingRules.swift).
    @State private var hasLocation: Bool
    @State private var distanceText: String? = nil
    // 2026-11-28: "Lock this in?" confirmations while layer locking is on (tightening can not be undone without the partner).
    @State private var showSaveConfirm = false
    @State private var showTighten = false
    @State private var tightenPending: AppBlockRule? = nil
    @State private var tightenTitle = "Lock this in?"
    // 2026-12-05, Kanyon: with layer locking on, turning on a number limit used to lock the default (60 / 15 / 10)
    // before the person could choose. Now the toggle opens a draft value first; "Lock in" asks to confirm THAT value.
    @State private var draftBudget: Int? = nil
    @State private var draftPeriod: BudgetPeriod = .day
    @State private var draftCooldown: Int? = nil
    @State private var draftSession: Int? = nil
    private var pickFirst: Bool { layerLocking && !isPending }
    // 2026-12-08, Kanyon: the same for unlock times and the place. With layer locking on, nothing is applied (so nothing
    // can be locked) until "Lock in ..." is tapped: before, turning on the place locked wherever the phone was.
    @State private var draftWindows: [TimeWindow]? = nil
    @State private var draftLocation: LocationRule? = nil
    private var shownWindows: [TimeWindow] { draftWindows ?? rule.unlockWindows }
    private var shownLocation: LocationRule? { draftLocation ?? rule.location }

    /// 2026-12-02: plain "why is this app blocked right now" line (nil for an app that is not blocked yet).
    let reasonText: (() -> String)?

    init(rule: AppBlockRule, canEdit: Bool, layerLocking: Bool = false, isPending: Bool = false, reasonText: (() -> String)? = nil, onConfirm: @escaping (AppBlockRule) -> Void = { _ in }, onChange: @escaping (AppBlockRule) -> Void) {
        self.reasonText = reasonText
        // 2026-12-06: a brand-new (pending) app starts with NOTHING chosen: Full block is off until he turns it on, so Save
        // stays disabled until he picks Full block, times or a place.
        // An older saved rule (no switch stored yet) becomes explicit here with the same meaning it always had.
        var start = rule
        if isPending { start.fullBlockFlag = false } else if start.fullBlockFlag == nil { start.fullBlockFlag = start.isFullyBlocked }
        _rule = State(initialValue: start)
        self.canEdit = canEdit
        self.layerLocking = layerLocking
        _isPending = State(initialValue: isPending)
        self.onConfirm = onConfirm
        self.onChange = onChange
        _lastGoodRule = State(initialValue: start)
        _hasWindows = State(initialValue: !rule.unlockWindows.isEmpty)
        _hasBudget = State(initialValue: rule.budgetMinutes != nil)
        _hasCooldown = State(initialValue: rule.cooldownMinutes != nil)
        _hasSessionLimit = State(initialValue: rule.sessionLimitMinutes != nil)
        _hasLocation = State(initialValue: rule.location != nil)
    }

    var body: some View {
        Form {
            if let warning {
                Section { Text(warning).font(.caption).foregroundColor(.red) }
            }
            if !isPending, let reasonText {
                Section(footer: Text(DecisionLog.lines.last.map { "Last check: " + $0 } ?? "")) {
                    Text(reasonText()).font(.subheadline.weight(.semibold))
                }
            }
            // 2026-12-06, Kanyon: Full block is its own switch for every app. Order of checks (first match blocks): clock changed,
            // Full block, unlock times (if on), place (if on), time limit. A switch that is OFF never blocks anything.
            Section(footer: Text("On: this app is blocked all day, every day, and the settings below are ignored. Off: the times and place below decide, and any you leave off do not block.")) {
                Toggle("Full block", isOn: Binding(
                    get: { rule.isFullyBlocked },
                    set: { on in rule.fullBlockFlag = on; commit() }
                ))
            }
            if isPending {
                Section(footer: Text("Not blocked yet. Turn on Full block, or set times or a place below, then tap Save. Nothing is restricted until you do.")) {
                    Button("Save") {
                        if layerLocking { showSaveConfirm = true } else { savePending() }
                    }
                    .disabled(!(rule.isFullyBlocked || hasWindows || rule.location != nil))
                }
            }
            // 2026-12-08, Kanyon: the unlock windows belong to this switch, so they sit directly under it.
            Section(footer: Text("On: the app opens only during the times you set below. Off: times do not block it.")) {
                Toggle("Unlock at specific times", isOn: $hasWindows.animation())
                    .onChange(of: hasWindows) { on in
                        if on {
                            if pickFirst {
                                // 8:00 to 20:00 is only a suggestion until "Lock in these times".
                                if rule.unlockWindows.isEmpty && draftWindows == nil { draftWindows = [TimeWindow(startMinute: 8*60, endMinute: 20*60)] }
                                return
                            }
                            if rule.unlockWindows.isEmpty { rule.unlockWindows = [TimeWindow(startMinute: 8*60, endMinute: 20*60)] }
                            rule.fullBlockFlag = false   // choosing times means the app is meant to open at them
                            commit()
                            return
                        }
                        /* 2026-10-12 audit: turning a tier off resets every deeper switch too, not just the next one,
                           so none can read "on" for a limit that is no longer saved. */
                        draftWindows = nil; hasBudget = false; hasCooldown = false; hasSessionLimit = false
                        if pickFirst && rule.unlockWindows.isEmpty { return }
                        rule.unlockWindows = []
                        commit()
                    }
                if hasWindows {
                    ForEach(shownWindows.indices, id: \.self) { i in
                        TimeWindowRow(window: windowBinding(i), onChange: { if !pickFirst { commit() } })
                    }
                    .onDelete { idx in
                        var list = shownWindows
                        list.remove(atOffsets: idx)
                        if pickFirst && !list.isEmpty { draftWindows = list; return }
                        draftWindows = nil
                        if list.isEmpty { hasBudget = false; hasCooldown = false; hasSessionLimit = false }
                        if pickFirst && rule.unlockWindows.isEmpty { hasWindows = false; return }
                        rule.unlockWindows = list
                        if list.isEmpty { hasWindows = false }   // same cascade as the switch above
                        commit()
                    }
                    Button("+ Add another window") {
                        let more = TimeWindow(startMinute: 8*60, endMinute: 20*60)
                        if pickFirst { draftWindows = shownWindows + [more] } else { rule.unlockWindows.append(more); commit() }
                    }
                    if pickFirst, let d = draftWindows, d != rule.unlockWindows {
                        Text("Not saved yet.").font(.caption).foregroundColor(.secondary)
                        Button("Lock in these times") {
                            var r = rule; r.unlockWindows = d; r.fullBlockFlag = false
                            draftWindows = nil
                            lockIn(r, title: "Lock in unlock times \(Self.windowsText(d))?")
                        }
                        Button("Cancel", role: .cancel) { cancelDraft { draftWindows = nil; if rule.unlockWindows.isEmpty { hasWindows = false } } }
                    }
                }
            }

            // 2026-11-26, Kanyon: a map rule per app. COMBINES with the times above as AND: the app opens only when the
            // time rule allows AND the location rule allows. No times set = no time limit, location alone decides.
            Section(footer: Text(locationFooter)) {
                Toggle("Location rule", isOn: $hasLocation.animation())
                    .onChange(of: hasLocation) { on in
                        if on {
                            // A saved pin stays where it is. Otherwise the current spot is offered (setPin keeps it a draft).
                            if shownLocation == nil { useMyLocation(onlyIfEmpty: true) }
                        } else {
                            draftLocation = nil
                            distanceText = nil
                            if rule.location != nil { rule.location = nil; commit() }
                        }
                    }
            }
            if hasLocation {
                Section("Location") {
                    Picker("Inside the circle", selection: Binding(
                        get: { shownLocation?.allowInside ?? true },
                        set: { v in if var l = shownLocation { l.allowInside = v; if pickFirst { draftLocation = l } else { rule.location = l; commit() } } }
                    )) {
                        Text("App allowed").tag(true)
                        Text("App blocked").tag(false)
                    }.pickerStyle(.segmented)
                    RuleMapPicker(
                        coordinate: shownLocation.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) },
                        radius: shownLocation?.radiusMeters ?? 500,
                        onPick: { c in setPin(c) }
                    )
                    .frame(height: 220)
                    .listRowInsets(EdgeInsets())
                    Button("Use my current location") { useMyLocation() }
                    if let loc = shownLocation {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Radius: \(Self.radiusText(loc.radiusMeters))")
                            Slider(value: Binding(
                                get: { loc.radiusMeters },
                                set: { v in if var l = shownLocation { l.radiusMeters = v; if pickFirst { draftLocation = l } else { rule.location = l } } }
                            ), in: LocationRule.minRadiusMeters...5000, step: 5, onEditingChanged: { editing in if !editing && !pickFirst { commit() } })
                        }
                        if let distanceText { Text(distanceText).font(.caption).foregroundColor(.secondary) }
                    } else {
                        Text("Press and hold on the map to drop a pin.").font(.caption).foregroundColor(.secondary)
                    }
                    if pickFirst, let d = draftLocation, d != rule.location {
                        Text("Not saved yet. Press and hold on the map to move the pin.").font(.caption).foregroundColor(.secondary)
                        Button("Lock in this place") {
                            var r = rule; r.location = d; r.fullBlockFlag = false
                            draftLocation = nil
                            lockIn(r, title: "Lock in: app \(d.allowInside ? "allowed" : "blocked") inside \(Self.radiusText(d.radiusMeters)) of this pin?")
                        }
                        Button("Cancel", role: .cancel) { cancelDraft { draftLocation = nil; if rule.location == nil { hasLocation = false }; refreshDistance() } }
                    }
                }
            }

            // 2026-11-29: the website follows the app. Same schedule, limits and location rule; turning it off is a loosening.
            // 2026-12-05, Kanyon: this card was moved to the top.
            // 2026-12-08, Kanyon: times (with their windows) and the place come first, so it sits below them.
            Section(footer: Text(websiteFooter)) {
                NavigationLink(destination: KnownSitePicker(selected: Binding(
                    get: { rule.siteId },
                    set: { id in rule.siteId = id; rule.alsoWebsite = (id != nil) ? true : nil; commit() }
                ))) {
                    HStack {
                        Text("Which site is this?")
                        Spacer()
                        Text(KnownSites.site(rule.siteId)?.name ?? "Other / none").foregroundColor(.secondary)
                    }
                }
                if rule.siteId != nil {
                    Toggle("Also apply to the website", isOn: Binding(
                        get: { rule.alsoWebsite == true },
                        set: { on in rule.alsoWebsite = on; commit() }
                    ))
                }
            }
            if hasWindows && !rule.unlockWindows.isEmpty {
                Section(footer: Text("Total time this app can be open, within your unlock windows.")) {
                    Toggle("Limit total time", isOn: $hasBudget.animation())
                        .onChange(of: hasBudget) { on in
                            if on, rule.budgetMinutes == nil {
                                // Layer locking: pick the amount first (60 is only a suggestion); "Lock in" confirms it.
                                if pickFirst { draftBudget = 60; draftPeriod = rule.budgetPeriod; return }
                                rule.budgetMinutes = 60
                            }
                            // Same cascade-reset fix as hasWindows above.
                            if !on { draftBudget = nil; draftCooldown = nil; draftSession = nil; rule.budgetMinutes = nil; hasCooldown = false; hasSessionLimit = false }
                            commit()
                        }
                }

                if hasBudget {
                    Section("Time budget") {
                        Stepper("\(pickFirst ? (draftBudget ?? rule.budgetMinutes ?? 60) : (rule.budgetMinutes ?? 60)) minutes", value: Binding(
                            get: { pickFirst ? (draftBudget ?? rule.budgetMinutes ?? 60) : (rule.budgetMinutes ?? 60) },
                            set: { v in
                                if pickFirst { if draftBudget == nil { draftPeriod = rule.budgetPeriod }; draftBudget = v }
                                else { rule.budgetMinutes = v; commit() }
                            }
                        ), in: 5...600, step: 5)
                        Picker("Per", selection: Binding(
                            get: { pickFirst && draftBudget != nil ? draftPeriod : rule.budgetPeriod },
                            set: { p in
                                if pickFirst { if draftBudget == nil { draftBudget = rule.budgetMinutes ?? 60 }; draftPeriod = p }
                                else { rule.budgetPeriod = p; commit() }
                            }
                        )) {
                            Text("Day").tag(BudgetPeriod.day)
                            Text("Week").tag(BudgetPeriod.week)
                        }.pickerStyle(.segmented)
                        if pickFirst, let d = draftBudget, d != rule.budgetMinutes || draftPeriod != rule.budgetPeriod {
                            Button("Lock in \(d) minutes a \(draftPeriod == .day ? "day" : "week")") {
                                var r = rule; r.budgetMinutes = d; r.budgetPeriod = draftPeriod
                                lockIn(r, title: "Lock in \(d) minutes a \(draftPeriod == .day ? "day" : "week")?")
                            }
                            Button("Cancel", role: .cancel) { cancelDraft { draftBudget = nil; if rule.budgetMinutes == nil { hasBudget = false } } }
                        }
                    }

                    if rule.budgetMinutes != nil {
                    Section(footer: Text("How long to wait after closing it before it can be opened again.")) {
                        Toggle("Require a gap between opens", isOn: $hasCooldown.animation())
                            .onChange(of: hasCooldown) { on in
                                if on, rule.cooldownMinutes == nil {
                                    if pickFirst { draftCooldown = 15; return }
                                    rule.cooldownMinutes = 15
                                }
                                if !on { draftCooldown = nil; draftSession = nil; rule.cooldownMinutes = nil; hasSessionLimit = false }
                                commit()
                            }
                    }

                    if hasCooldown {
                        Section("Cooldown") {
                            Stepper("\(pickFirst ? (draftCooldown ?? rule.cooldownMinutes ?? 15) : (rule.cooldownMinutes ?? 15)) minutes between opens", value: Binding(
                                get: { pickFirst ? (draftCooldown ?? rule.cooldownMinutes ?? 15) : (rule.cooldownMinutes ?? 15) },
                                set: { v in if pickFirst { draftCooldown = v } else { rule.cooldownMinutes = v; commit() } }
                            ), in: 1...240, step: 1)
                            if pickFirst, let d = draftCooldown, d != rule.cooldownMinutes {
                                Button("Lock in \(d) minutes between opens") {
                                    var r = rule; r.cooldownMinutes = d
                                    lockIn(r, title: "Lock in \(d) minutes between opens?")
                                }
                                Button("Cancel", role: .cancel) { cancelDraft { draftCooldown = nil; if rule.cooldownMinutes == nil { hasCooldown = false } } }
                            }
                        }

                        if rule.cooldownMinutes != nil {
                        Section(footer: Text("Locks the app automatically after this many minutes in one sitting, to break up long scrolling sessions.")) {
                            Toggle("Limit session length", isOn: $hasSessionLimit.animation())
                                .onChange(of: hasSessionLimit) { on in
                                    if on, rule.sessionLimitMinutes == nil {
                                        if pickFirst { draftSession = 10; return }
                                        rule.sessionLimitMinutes = 10
                                    }
                                    if !on { draftSession = nil; rule.sessionLimitMinutes = nil }
                                    commit()
                                }
                        }

                        if hasSessionLimit {
                            Section("Session limit") {
                                Stepper("\(pickFirst ? (draftSession ?? rule.sessionLimitMinutes ?? 10) : (rule.sessionLimitMinutes ?? 10)) minutes per sitting", value: Binding(
                                    get: { pickFirst ? (draftSession ?? rule.sessionLimitMinutes ?? 10) : (rule.sessionLimitMinutes ?? 10) },
                                    set: { v in if pickFirst { draftSession = v } else { rule.sessionLimitMinutes = v; commit() } }
                                ), in: 1...120, step: 1)
                                if pickFirst, let d = draftSession, d != rule.sessionLimitMinutes {
                                    Button("Lock in \(d) minutes per sitting") {
                                        var r = rule; r.sessionLimitMinutes = d
                                        lockIn(r, title: "Lock in \(d) minutes per sitting?")
                                    }
                                    Button("Cancel", role: .cancel) { cancelDraft { draftSession = nil; if rule.sessionLimitMinutes == nil { hasSessionLimit = false } } }
                                }
                            }
                        }
                        }
                    }
                    }
                }
            }
        }
        .navigationTitle("App rules")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Block this app?", isPresented: $showSaveConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Confirm") { savePending() }
        } message: {
            Text("Layer locking is on. Once you save this, you will not be able to loosen it without your partner's approval, or during your Scheduled unlock.")
        }
        .alert(tightenTitle, isPresented: $showTighten) {
            Button("Cancel", role: .cancel) { tightenPending = nil; tightenTitle = "Lock this in?" }
            Button("Confirm") {
                tightenTitle = "Lock this in?"
                if let r = tightenPending {
                    rule = r
                    lastGoodRule = r
                    syncTogglesToRule()
                    warning = nil
                    onChange(r)
                }
                tightenPending = nil
            }
        } message: {
            Text("Layer locking is on. Once you make this rule stricter, you will not be able to loosen it again without your partner's approval, or during your Scheduled unlock.")
        }
    }

    /// 2026-12-05: applies a value picked in a draft (layer locking on). commit() decides as before: stricter asks
    /// "Lock in ...?", looser is refused unless canEdit. No change to the locking rules themselves.
    private func lockIn(_ r: AppBlockRule, title: String) {
        draftBudget = nil; draftCooldown = nil; draftSession = nil
        tightenTitle = title
        rule = r
        commit()
        if !showTighten { tightenTitle = "Lock this in?" }
    }

    private func cancelDraft(_ reset: () -> Void) {
        reset()
        warning = nil
    }

    private func savePending() {
        rule.normalize()
        onConfirm(rule)
        lastGoodRule = rule
        isPending = false
    }

    private var websiteFooter: String {
        if rule.websiteOn, !isPending, !WebDomainBlocker.lastApplyOk {
            return "The website part is not active right now. The app rule still works."
        }
        return rule.websiteOn ? "Also blocks this site in Safari and other browsers whenever the app is blocked." : "Pick the site to block it in browsers too."
    }

    private var locationFooter: String {
        var s = "Pick a place and a radius: inside it this app is either allowed or blocked. It works together with the times above: when both are on, the app opens only when BOTH allow. Off: the place does not block. Smallest circle is about 50 ft; below about 330 ft your phone is checked by GPS when you open Switchback or move near the place, so keep Location on Always."
        if !LocationRuleMonitor.shared.hasAlwaysAccess {
            s += " To work while Switchback is closed, set Location to Always in iPhone Settings > Switchback > Location. Until then the app stays blocked."
        }
        return s
    }

    private static func radiusText(_ meters: Double) -> String {
        let feet = meters * 3.28084
        if feet < 1000 { return "\(Int((feet / 10).rounded()) * 10) ft" }
        return String(format: "%.1f mi", meters / 1609.34)
    }

    private func windowBinding(_ i: Int) -> Binding<TimeWindow> {
        Binding(
            get: { shownWindows.indices.contains(i) ? shownWindows[i] : TimeWindow(startMinute: 8*60, endMinute: 20*60) },
            set: { w in
                var list = shownWindows
                guard list.indices.contains(i) else { return }
                list[i] = w
                if pickFirst { draftWindows = list } else { rule.unlockWindows = list }
            }
        )
    }

    private static func windowsText(_ list: [TimeWindow]) -> String {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
        let at = { (m: Int) -> String in f.string(from: Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()) }
        return list.map { at($0.startMinute) + " to " + at($0.endMinute) }.joined(separator: ", ")
    }

    private func setPin(_ c: CLLocationCoordinate2D) {
        guard hasLocation else { return }   // switched off while the phone was still finding itself
        var l = shownLocation ?? LocationRule(lat: c.latitude, lng: c.longitude, radiusMeters: 500, allowInside: true)
        l.lat = c.latitude
        l.lng = c.longitude
        if pickFirst { draftLocation = l; refreshDistance(); return }
        rule.location = l
        rule.fullBlockFlag = false   // choosing a place means the app is meant to open there
        commit()
        refreshDistance()
    }

    private func useMyLocation(onlyIfEmpty: Bool = false) {
        Task { @MainActor in
            if let here = await BlockLocation.shared.currentCoordinate() {
                // A pin chosen while we were waiting wins over the current spot.
                if onlyIfEmpty && shownLocation != nil { return }
                setPin(CLLocationCoordinate2D(latitude: here.lat, longitude: here.lng))
            }
        }
    }

    private func refreshDistance() {
        guard let loc = shownLocation else { distanceText = nil; return }
        Task { @MainActor in
            if let mi = await BlockLocation.shared.distanceMiles(toLat: loc.lat, lng: loc.lng) {
                distanceText = mi < 0.1 ? "You are at this pin." : String(format: "You are %.1f mi from this pin.", mi)
            } else {
                distanceText = nil
            }
        }
    }

    /// 2026-10-30, Kanyon: "you should be able to make any blocking more tight while
    /// the block is active, but not less tight unless the partner unlocks it." Every
    /// control above already mutates `rule` (and the matching has* flag) before
    /// calling this - if the result loosens anything relative to lastGoodRule and
    /// canEdit is false, it's reverted right back (UI snaps to where it was, with a
    /// reason) instead of silently taking effect.
    private func commit() {
        rule.normalize()
        // Newly added app: a brand-new app has nothing to loosen, and nothing is applied until Save.
        if isPending { warning = nil; return }
        if !canEdit && !appBlockRuleIsTighterOrEqual(from: lastGoodRule, to: rule) {
            warning = "That loosens this app's rule. Ask your accountability partner for the usual 10 minutes first."
            rule = lastGoodRule
            syncTogglesToRule()
            return
        }
        // 2026-11-28: a change that makes the rule stricter, while layer locking is on, asks first (the loosening case is
        // handled above, or allowed because the person is currently unlocked). Cancel leaves the old rule in place.
        if layerLocking && rule != lastGoodRule && appBlockRuleIsTighterOrEqual(from: lastGoodRule, to: rule) {
            tightenPending = rule
            rule = lastGoodRule
            syncTogglesToRule()
            showTighten = true
            return
        }
        warning = nil
        lastGoodRule = rule
        onChange(rule)
    }

    /// Keeps the four progressive-disclosure toggles in sync after commit() reverts
    /// `rule` - otherwise a toggle could keep reading "on" with a value the struct no
    /// longer actually has, the exact stale-flag bug already fixed once in this file
    /// (see the "Unlock at specific times" toggle's own 2026-10-12 comment below).
    private func syncTogglesToRule() {
        hasWindows = !rule.unlockWindows.isEmpty || draftWindows != nil
        hasBudget = rule.budgetMinutes != nil
        hasCooldown = rule.cooldownMinutes != nil
        hasSessionLimit = rule.sessionLimitMinutes != nil
        hasLocation = rule.location != nil || draftLocation != nil
    }
}

/// Small MapKit picker: press and hold drops the pin, a circle shows the radius. Plain Apple MapKit, no paid service.
private struct RuleMapPicker: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D?
    let radius: Double
    let onPick: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pressed(_:)))
        press.minimumPressDuration = 0.4
        map.addGestureRecognizer(press)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onPick = onPick
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })
        guard let c = coordinate else { return }
        let pin = MKPointAnnotation()
        pin.coordinate = c
        map.addAnnotation(pin)
        map.addOverlay(MKCircle(center: c, radius: radius))
        if !context.coordinator.didCenter || context.coordinator.lastCenter.map({ abs($0.latitude - c.latitude) > 1e-6 || abs($0.longitude - c.longitude) > 1e-6 }) ?? true {
            let span = max(radius * 4, 800)
            map.setRegion(MKCoordinateRegion(center: c, latitudinalMeters: span, longitudinalMeters: span), animated: false)
            context.coordinator.didCenter = true
            context.coordinator.lastCenter = c
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onPick: (CLLocationCoordinate2D) -> Void
        var didCenter = false
        var lastCenter: CLLocationCoordinate2D?
        init(onPick: @escaping (CLLocationCoordinate2D) -> Void) { self.onPick = onPick }

        @objc func pressed(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let map = g.view as? MKMapView else { return }
            onPick(map.convert(g.location(in: map), toCoordinateFrom: map))
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let circle = overlay as? MKCircle else { return MKOverlayRenderer(overlay: overlay) }
            let r = MKCircleRenderer(circle: circle)
            r.strokeColor = UIColor.systemGreen
            r.fillColor = UIColor.systemGreen.withAlphaComponent(0.15)
            r.lineWidth = 2
            return r
        }
    }
}

private struct TimeWindowRow: View {
    @Binding var window: TimeWindow
    let onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                /// 2026-10-12, real self-lock bug found in a security audit:
                /// AppBlockingRules.swift's own comment states the invariant
                /// "endMinute must be > startMinute; overnight windows aren't
                /// supported in v1," but nothing here ever enforced it - nothing
                /// stopped someone from setting "To" earlier than "From" (a very
                /// plausible real action for anyone trying an overnight window like
                /// "unlock 10pm-6am," since nothing in the UI hints that isn't
                /// supported). That malformed window reaches
                /// AppBlocking.applyRule()'s `try? center.startMonitoring(...)`,
                /// which silently fails or registers a degenerate interval - either
                /// way the app stays shielded by default (the documented fallback)
                /// with no schedule that ever actually lifts it, while the rule list
                /// still shows "Scheduled" as if it worked. Fixed by clamping
                /// instead of just documenting the invariant: setting either end of
                /// the window now keeps End > Start automatically, same-day only,
                /// so the invalid state this bug depended on can no longer be saved.
                DatePicker("From", selection: Binding(
                    get: { Self.date(fromMinute: window.startMinute) },
                    set: { newDate in
                        let newStart = Self.minute(from: newDate)
                        window.startMinute = newStart
                        if window.endMinute <= newStart { window.endMinute = min(newStart + 1, 23*60+59) }
                        onChange()
                    }
                ), displayedComponents: .hourAndMinute).labelsHidden()
                Text("to")
                DatePicker("To", selection: Binding(
                    get: { Self.date(fromMinute: window.endMinute) },
                    set: { newDate in
                        var newEnd = Self.minute(from: newDate)
                        if newEnd <= window.startMinute { newEnd = min(window.startMinute + 1, 23*60+59) }
                        window.endMinute = newEnd
                        onChange()
                    }
                ), displayedComponents: .hourAndMinute).labelsHidden()
            }
            Text("Each window must end by 23:59.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private static func date(fromMinute m: Int) -> Date {
        Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
    }
    private static func minute(from date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }
}

/// Searchable "Which site is this?" list (2026-11-29). "Other / none" clears it: apps not in the list simply have no
/// website part (the app rule still applies).
private struct KnownSitePicker: View {
    @Binding var selected: String?
    @State private var query = ""
    @Environment(\.presentationMode) private var presentation

    private var filtered: [KnownSite] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? KnownSites.all : KnownSites.all.filter { $0.name.lowercased().contains(q) || $0.domains.contains { $0.contains(q) } }
    }

    var body: some View {
        List {
            Button("Other / none") { selected = nil; presentation.wrappedValue.dismiss() }
            ForEach(filtered) { site in
                Button {
                    selected = site.id
                    presentation.wrappedValue.dismiss()
                } label: {
                    HStack {
                        Text(site.name).foregroundColor(.primary)
                        Spacer()
                        if selected == site.id { Image(systemName: "checkmark") }
                    }
                }
            }
        }
        .searchable(text: $query)
        .navigationTitle("Which site is this?")
        .navigationBarTitleDisplayMode(.inline)
    }
}