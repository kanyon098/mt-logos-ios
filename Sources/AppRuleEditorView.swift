// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import CoreLocation
import FamilyControls
import ManagedSettings
import MapKit
import SwiftUI
import UIKit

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
    /// 2026-12-08: asks the page whether loosening is allowed right now.
    let unlockNow: (@escaping (Bool) -> Void) -> Void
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
                    nowReason: { RuleDecision.nowReason(token: token, rule: AppBlockingRulesStore.shared.rule(for: token)) },
                    placeNote: { AppBlockingRulesStore.shared.placeNote(for: token) },
                    unlockNow: unlockNow,
                    savedRule: { AppBlockingRulesStore.shared.rule(for: token) },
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

/// One app's rule screen. 2026-12-08, Kanyon: "it doesnt save anything until you click done on the app you are editing".
/// Every control only changes `rule`, a draft on this screen. The saved rule stays enforced until Done, which saves once
/// or not at all. Leaving without Done (or the app being closed) saves nothing.
struct AppRuleEditView: View {
    @State var rule: AppBlockRule
    /// What the page said when the editor opened. Used only when layer locking is off.
    let canEdit: Bool
    let layerLocking: Bool
    /// Asks the page, at the moment of saving, whether loosening is allowed right now (an unlock can run out mid-edit).
    let unlockNow: (@escaping (Bool) -> Void) -> Void
    /// The rule that is really saved and enforced.
    let savedRule: () -> AppBlockRule
    /// True for an app that was just added and is not blocked yet: Done calls onConfirm once.
    let onConfirm: (AppBlockRule) -> Void
    let onChange: (AppBlockRule) -> Void
    @State private var isPending: Bool
    /// The draft as the screen opened: anything different is "not saved yet".
    @State private var initial: AppBlockRule

    @State private var locationOn: Bool
    @State private var distanceText: String? = nil
    @State private var notice: String? = nil
    @State private var showNotice = false
    @State private var showSaveConfirm = false
    @State private var showTighten = false
    @State private var showDiscard = false
    @State private var checking = false
    /// 2026-12-28, Kanyon: each block type's description lives in its "i" bubble, not on the screen.
    @State private var info: RuleInfo? = nil
    /// 2026-12-29: re-read when Switchback comes back from Settings, so the Precise Location line goes away once it is on.
    @State private var needsPrecise = LocationRuleMonitor.shared.needsPreciseLocation
    @Environment(\.presentationMode) private var presentation

    /// 2026-12-02: plain "why is this app blocked right now" line (nil for an app that is not blocked yet).
    /// 2026-12-30: the reason itself, so the screen can also say which half (times or place) blocks and what to do.
    let nowReason: (() -> RuleBlockReason)?
    /// 2026-12-30: when and how the place answer was last decided (AppBlockingRulesStore.placeNote).
    let placeNote: (() -> (source: String, at: Date, accuracy: Double?)?)?
    /// 2026-12-30: redraws the "why" lines when a place reading lands; true while Check my place waits.
    @State private var placeTick = 0
    @State private var checkingPlace = false
    @State private var checkRun = 0
    private let refreshTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    init(rule: AppBlockRule, canEdit: Bool, layerLocking: Bool = false, isPending: Bool = false, nowReason: (() -> RuleBlockReason)? = nil,
         placeNote: (() -> (source: String, at: Date, accuracy: Double?)?)? = nil,
         unlockNow: @escaping (@escaping (Bool) -> Void) -> Void, savedRule: @escaping () -> AppBlockRule,
         onConfirm: @escaping (AppBlockRule) -> Void = { _ in }, onChange: @escaping (AppBlockRule) -> Void) {
        self.nowReason = nowReason
        self.placeNote = placeNote
        // 2026-12-06: a brand-new (pending) app starts with NOTHING chosen: Full block is off until he turns it on.
        var start = Self.explicit(rule)
        if isPending { start.fullBlockFlag = false }
        _rule = State(initialValue: start)
        _initial = State(initialValue: start)
        self.canEdit = canEdit
        self.layerLocking = layerLocking
        self.unlockNow = unlockNow
        self.savedRule = savedRule
        _isPending = State(initialValue: isPending)
        self.onConfirm = onConfirm
        self.onChange = onChange
        _locationOn = State(initialValue: rule.location != nil)
    }

    /// An older saved rule (no Full block switch stored yet) becomes explicit with the meaning it always had.
    private static func explicit(_ r: AppBlockRule) -> AppBlockRule {
        var x = r
        if x.fullBlockFlag == nil { x.fullBlockFlag = x.isFullyBlocked }
        x.normalize()
        return x
    }

    private var dirty: Bool { rule != initial }
    private var chosen: Bool { rule.isFullyBlocked || !rule.unlockWindows.isEmpty || rule.location != nil }

    var body: some View {
        Form {
            statusSections
            fullBlockSection
            timesSection
            locationSections
            websiteSection
            limitSections
        }
        .disabled(checking)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            needsPrecise = LocationRuleMonitor.shared.needsPreciseLocation
            placeTick += 1
        }
        // 2026-12-30: a place reading finished: redraw the reason and the place lines.
        .onReceive(NotificationCenter.default.publisher(for: .mtPlaceChecked)) { _ in
            placeTick += 1
            checkingPlace = false
        }
        // Keeps "Times: open/closed now" and the reason current while the screen stays open (window edges like 8:00 and 8:30 PM).
        .onReceive(refreshTimer) { _ in placeTick += 1 }
        // 2026-12-30: opening a saved place rule reads the place now and shows how far the pin is (was only shown after moving the pin).
        .onAppear {
            if !isPending, savedRule().location != nil { checkPlace() }
        }
        .navigationTitle("App rules")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("Back") { if dirty { showDiscard = true } else { close() } }.disabled(checking)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { done() }.disabled(checking)
            }
        }
        .alert("Discard changes?", isPresented: $showDiscard) {
            Button("Keep editing", role: .cancel) { }
            Button("Discard", role: .destructive) { close() }
        } message: {
            Text("Nothing on this screen has been saved.")
        }
        .alert("Not saved", isPresented: $showNotice) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(notice ?? "")
        }
        .alert("Block this app?", isPresented: $showSaveConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Confirm") { savePending() }
        } message: {
            Text("Layer locking is on. Once you save this, you will not be able to loosen it without your partner's approval, or during your Scheduled unlock.\n\n" + lockSummary(from: nil))
        }
        .alert("Lock this in?", isPresented: $showTighten) {
            Button("Cancel", role: .cancel) { }
            Button("Confirm") { finish(confirmed: true) }
        } message: {
            Text("Layer locking is on. Once you make this rule stricter, you will not be able to loosen it again without your partner's approval, or during your Scheduled unlock.\n\n" + lockSummary(from: Self.explicit(savedRule())))
        }
        .sheet(item: $info) { item in
            NavigationView {
                ScrollView {
                    Text(item.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle(item.id)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { info = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    // MARK: info bubbles

    /// Small "i" next to a block type's title; tapping it shows that type's description. Tap area 44 x 44,
    /// negative padding (inside a row only, `compact`) so the row does not grow.
    private func infoButton(_ title: String, _ text: String, compact: Bool = true) -> some View {
        Button {
            info = RuleInfo(id: title, text: text)
        } label: {
            Image(systemName: "info.circle")
                .foregroundColor(.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .padding(.vertical, compact ? -11 : 0)
        .accessibilityLabel("About \(title)")
    }

    /// A block type's switch: title, its "i" bubble, then the switch.
    private func ruleToggle(_ title: String, info text: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 0) {
            Text(title)
            infoButton(title, text)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).labelsHidden()
        }
    }

    // MARK: sections

    @ViewBuilder private var statusSections: some View {
        if dirty {
            Section { Text("Not saved yet. Nothing changes until you tap Done.").font(.caption).foregroundColor(.orange) }
        }
        if !isPending, let nowReason {
            // 2026-12-30 (Kanyon: "in the right time window ... and yet the block has not lifted"): say which half blocks and what to do.
            let _ = placeTick
            let reason = nowReason()
            let saved = savedRule()
            Section {
                Text(RuleDecision.text(reason)).font(.subheadline.weight(.semibold))
                if !saved.isFullyBlocked, !saved.unlockWindows.isEmpty {
                    Text(timesNowText(saved)).font(.caption)
                }
                if !saved.isFullyBlocked, let loc = saved.location {
                    Text(placeNowText(loc)).font(.caption)
                    if let far = distanceNowText(loc) { Text(far).font(.caption) }
                    if let checked = placeCheckedText() { Text(checked).font(.caption).foregroundColor(.secondary) }
                }
                if let fix = RuleDecision.fix(reason) { Text(fix).font(.caption) }
                // 2026-12-30 (Kanyon: "when the user sets unlock times that app is unlocked, that full block turns off"): a rule saved with both on.
                if saved.isFullyBlocked, !saved.unlockWindows.isEmpty || saved.location != nil {
                    Text("Full block is on, so the settings below are ignored. Turn it off to use them.").font(.caption)
                }
                if !saved.isFullyBlocked, saved.location != nil {
                    Button(checkingPlace ? "Checking your place..." : "Check my place") { checkPlace() }
                        .disabled(checkingPlace)
                }
            }
        }
        if isPending {
            // 2026-12-28: shortened to one line; Done without a choice still explains it in full.
            Section { Text("Not blocked yet. Choose a rule, then tap Done.").font(.caption) }
        }
    }

    // 2026-12-06, Kanyon: Full block is its own switch for every app. Order of checks (first match blocks): clock changed,
    // Full block, unlock times (if on), place (if on), time limit. A switch that is OFF never blocks anything.
    private var fullBlockSection: some View {
        Section {
            ruleToggle("Full block", info: "On: this app is blocked all day, every day, and the settings below are ignored. Setting unlock times or a place turns it off. Off: the times and place below decide, and any you leave off do not block.",
                       isOn: Binding(get: { rule.isFullyBlocked }, set: { on in rule.fullBlockFlag = on }))
        }
    }

    // 2026-12-08, Kanyon: the unlock windows belong to this switch, so they sit directly under it.
    private var timesSection: some View {
        Section {
            ruleToggle("Unlock at specific times", info: "On: the app opens only during the times you set below, and Full block turns off. Off: times do not block it.",
                       isOn: Binding(get: { !rule.unlockWindows.isEmpty }, set: { on in setTimes(on) }).animation())
            if !rule.unlockWindows.isEmpty {
                ForEach(rule.unlockWindows.indices, id: \.self) { i in
                    TimeWindowRow(window: windowBinding(i), onChange: { })
                }
                .onDelete { idx in
                    var list = rule.unlockWindows
                    list.remove(atOffsets: idx)
                    if list.isEmpty { setTimes(false) } else { rule.unlockWindows = list }
                }
                Text("Each window must end by 23:59.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Button("+ Add another window") {
                    rule.unlockWindows.append(TimeWindow(startMinute: 8*60, endMinute: 20*60))
                    rule.fullBlockFlag = false   // 2026-12-30: setting unlock times means the app is meant to open at them
                }
            }
        }
    }

    // 2026-11-26, Kanyon: a map rule per app. COMBINES with the times above as AND: the app opens only when the
    // time rule allows AND the location rule allows. No times set = no time limit, location alone decides.
    @ViewBuilder private var locationSections: some View {
        Section(footer: Group {
            // Short live status only; the full how-to is in the bubble.
            // 2026-12-29: Precise Location off = every place rule stays blocked (AppLocationRules.swift), so say so and offer Settings.
            if locationOn && needsPrecise {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Turn on Precise Location for Switchback so place rules work.")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            } else if locationOn && !LocationRuleMonitor.shared.hasAlwaysAccess { Text("Set Location to Always so this works while closed.") }
        }) {
            ruleToggle("Location rule", info: locationInfo,
                       isOn: Binding(get: { locationOn }, set: { on in setLocation(on) }).animation())
        }
        if locationOn {
            Section("Location") {
                Picker("Inside the circle", selection: Binding(
                    get: { rule.location?.allowInside ?? true },
                    set: { v in if var l = rule.location, l.allowInside != v { l.allowInside = v; rule.location = l; rule.fullBlockFlag = false } }
                )) {
                    Text("App allowed").tag(true)
                    Text("App blocked").tag(false)
                }.pickerStyle(.segmented)
                // 2026-12-28, Kanyon: search a place to drop the pin (Apple MapKit search, no key).
                NavigationLink(destination: PlaceSearchView(
                    near: rule.location.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) },
                    onPick: { c in setPin(c) }
                )) {
                    Label("Search for a place", systemImage: "magnifyingglass")
                }
                RuleMapPicker(
                    coordinate: rule.location.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) },
                    radius: rule.location?.radiusMeters ?? 500,
                    onPick: { c in setPin(c) }
                )
                .frame(height: 220)
                .listRowInsets(EdgeInsets())
                Button("Use my current location") { useMyLocation() }
                if let loc = rule.location {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Radius: \(Self.radiusText(loc.radiusMeters))")
                        Slider(value: Binding(
                            get: { rule.location?.radiusMeters ?? loc.radiusMeters },
                            set: { v in if var l = rule.location, l.radiusMeters != v { l.radiusMeters = v; rule.location = l; rule.fullBlockFlag = false } }
                        ), in: LocationRule.minRadiusMeters...5000, step: 5)
                    }
                    // 2026-12-30: the status card at the top already shows the distance to the saved pin; here only for a new or moved pin.
                    if let distanceText, isPending || savedRule().isFullyBlocked || savedRule().location != rule.location {
                        Text(distanceText).font(.caption).foregroundColor(.secondary)
                    }
                } else {
                    Text("Press and hold on the map to drop a pin.").font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    // 2026-11-29: the website follows the app. Same schedule, limits and location rule; turning it off is a loosening.
    private var websiteSection: some View {
        Section(header: HStack(spacing: 0) {
            Text("Website")
            infoButton("Website", "Pick the site to block it in browsers too. With Also apply to the website on, it also blocks this site in Safari and other browsers whenever the app is blocked.", compact: false)
        }.textCase(nil), footer: Group {
            if let s = websiteStatus { Text(s) }
        }) {
            NavigationLink(destination: KnownSitePicker(selected: Binding(
                get: { rule.siteId },
                set: { id in rule.siteId = id; rule.alsoWebsite = (id != nil) ? true : nil }
            ))) {
                HStack {
                    Text("Which site is this?")
                    Spacer()
                    Text(KnownSites.site(rule.siteId)?.name ?? "Other / none").foregroundColor(.secondary)
                }
            }
            if rule.siteId != nil {
                Toggle("Also apply to the website", isOn: Binding(get: { rule.alsoWebsite == true }, set: { on in rule.alsoWebsite = on }))
            }
        }
    }

    @ViewBuilder private var limitSections: some View {
        if !rule.unlockWindows.isEmpty {
            Section {
                ruleToggle("Limit total time", info: "Total time this app can be open, within your unlock windows.", isOn: Binding(
                    get: { rule.budgetMinutes != nil },
                    set: { on in rule.budgetMinutes = on ? (initial.budgetMinutes ?? 60) : nil; rule.normalize() }
                ).animation())
            }
            if rule.budgetMinutes != nil {
                Section("Time budget") {
                    DurationWheel(minutes: Binding(get: { rule.budgetMinutes ?? 60 }, set: { v in rule.budgetMinutes = v }), range: 5...600)
                    Picker("Per", selection: Binding(get: { rule.budgetPeriod }, set: { p in rule.budgetPeriod = p })) {
                        Text("Day").tag(BudgetPeriod.day)
                        Text("Week").tag(BudgetPeriod.week)
                    }.pickerStyle(.segmented)
                }
                cooldownSections
            }
        }
    }

    @ViewBuilder private var cooldownSections: some View {
        Section {
            ruleToggle("Require a gap between opens", info: "How long to wait after closing it before it can be opened again.", isOn: Binding(
                get: { rule.cooldownMinutes != nil },
                set: { on in rule.cooldownMinutes = on ? (initial.cooldownMinutes ?? 15) : nil; rule.normalize() }
            ).animation())
        }
        if rule.cooldownMinutes != nil {
            Section("Cooldown") {
                DurationWheel(minutes: Binding(get: { rule.cooldownMinutes ?? 15 }, set: { v in rule.cooldownMinutes = v }), range: 1...240)
            }
            Section {
                ruleToggle("Limit session length", info: "Locks the app automatically after this many minutes in one sitting, to break up long scrolling sessions.", isOn: Binding(
                    get: { rule.sessionLimitMinutes != nil },
                    set: { on in rule.sessionLimitMinutes = on ? (initial.sessionLimitMinutes ?? 10) : nil }
                ).animation())
            }
            if rule.sessionLimitMinutes != nil {
                Section("Session limit") {
                    DurationWheel(minutes: Binding(get: { rule.sessionLimitMinutes ?? 10 }, set: { v in rule.sessionLimitMinutes = v }), range: 1...120)
                }
            }
        }
    }

    // MARK: draft changes (nothing here saves)

    private func setTimes(_ on: Bool) {
        if on {
            rule.unlockWindows = initial.unlockWindows.isEmpty ? [TimeWindow(startMinute: 8*60, endMinute: 20*60)] : initial.unlockWindows
            rule.fullBlockFlag = false   // choosing times means the app is meant to open at them
        } else {
            rule.unlockWindows = []
            rule.normalize()             // also clears every limit that depends on the times
            restoreFullBlock()
        }
    }

    private func setLocation(_ on: Bool) {
        locationOn = on
        if on {
            // A saved pin comes back where it was. Otherwise the current spot is offered; it is only a draft.
            if let saved = initial.location { rule.location = saved; rule.fullBlockFlag = false; refreshDistance() }
            else { useMyLocation(onlyIfEmpty: true) }
        } else {
            rule.location = nil
            distanceText = nil
            restoreFullBlock()
        }
    }

    /// Switching times or the place back off puts Full block back if that is how the screen opened.
    private func restoreFullBlock() {
        if !isPending, initial.isFullyBlocked, rule.unlockWindows.isEmpty, rule.location == nil { rule.fullBlockFlag = true }
    }

    private func windowBinding(_ i: Int) -> Binding<TimeWindow> {
        Binding(
            get: { rule.unlockWindows.indices.contains(i) ? rule.unlockWindows[i] : TimeWindow(startMinute: 8*60, endMinute: 20*60) },
            // 2026-12-30: a real edit of a window turns Full block off (a write of the same value changes nothing).
            set: { w in if rule.unlockWindows.indices.contains(i), rule.unlockWindows[i] != w { rule.unlockWindows[i] = w; rule.fullBlockFlag = false } }
        )
    }

    private func setPin(_ c: CLLocationCoordinate2D) {
        guard locationOn else { return }   // switched off while the phone was still finding itself
        var l = rule.location ?? LocationRule(lat: c.latitude, lng: c.longitude, radiusMeters: 500, allowInside: true)
        l.lat = c.latitude
        l.lng = c.longitude
        rule.location = l
        rule.fullBlockFlag = false   // choosing a place means the app is meant to open there
        refreshDistance()
    }

    private func useMyLocation(onlyIfEmpty: Bool = false) {
        Task { @MainActor in
            if let here = await BlockLocation.shared.currentCoordinate() {
                // 2026-12-29: an approximate spot can be a kilometre off: no pin, show the Precise Location line instead.
                if LocationRuleMonitor.shared.isReducedAccuracy { needsPrecise = true; return }
                // A pin chosen while we were waiting wins over the current spot.
                if onlyIfEmpty && rule.location != nil { return }
                setPin(CLLocationCoordinate2D(latitude: here.lat, longitude: here.lng))
            }
        }
    }

    // MARK: why lines (2026-12-30)

    /// Asks for a fresh place reading (the place monitor decides and stores it) and a fresh distance to the pin.
    private func checkPlace() {
        checkingPlace = true
        checkRun += 1
        let run = checkRun
        LocationRuleMonitor.shared.sync()
        refreshDistance()
        // No answer in 15 s: stop waiting (only for this check, not a later one).
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if run == checkRun { checkingPlace = false; placeTick += 1 } }
    }

    private func timesNowText(_ r: AppBlockRule) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return r.unlockWindows.contains { $0.contains(minuteOfDay: m) } ? "Times: open now." : "Times: closed now."
    }

    private func placeNowText(_ loc: LocationRule) -> String {
        "Place: " + (loc.allowInside ? "allowed within " : "blocked within ") + Self.exactText(loc.radiusMeters) + "."
    }
    /// Same units as the distance line (feet under 1,000 ft, else miles with two decimals), so the two can be compared.
    private static func exactText(_ meters: Double) -> String {
        let feet = meters * 3.28084
        if feet < 1000 { return "\(Int((feet / 10).rounded()) * 10) ft" }
        return String(format: "%.2f mi", meters / 1609.34)
    }
    /// The live distance is for the pin on screen; only shown while that is still the saved pin.
    private func distanceNowText(_ loc: LocationRule) -> String? {
        guard let d = distanceText, rule.location?.lat == loc.lat, rule.location?.lng == loc.lng else { return nil }
        return d
    }

    private func placeCheckedText() -> String? {
        guard let n = placeNote?() else { return nil }
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = Calendar.current.isDateInToday(n.at) ? .none : .short
        let when = f.string(from: n.at)
        switch n.source {
        case "rough": return "Checked \(when): reading too rough (\(n.accuracy.map { "±" + Self.radiusText($0) } ?? "?"))."
        case "ring": return "Checked \(when) by area alert; a GPS check follows."
        default: return "Checked \(when)" + (n.accuracy.map { " (±" + Self.radiusText($0) + ")." } ?? ".")
        }
    }

    private func refreshDistance() {
        guard let loc = rule.location else { distanceText = nil; return }
        Task { @MainActor in
            if let mi = await BlockLocation.shared.distanceMiles(toLat: loc.lat, lng: loc.lng) {
                // 2026-12-30: feet up close and two decimals for miles, so it never reads "at this pin" or "0.3 mi" while outside a 0.3 mi circle.
                distanceText = "You are " + Self.exactText(mi * 1609.34) + " from this pin."
            } else {
                distanceText = nil
            }
        }
    }

    // MARK: Done

    private func close() { presentation.wrappedValue.dismiss() }

    private func refuse(_ text: String) {
        notice = text
        showNotice = true
    }

    private func done() {
        rule.normalize()
        if isPending {
            guard chosen else { refuse("Turn on Full block, or set times or a place, then tap Done. Tap Back to leave this app unblocked."); return }
            if layerLocking { showSaveConfirm = true } else { savePending() }
            return
        }
        if !dirty { close(); return }
        finish(confirmed: false)
    }

    /// Judged against the SAVED rule, with the unlock state of this moment. Saves the whole draft or nothing.
    /// Called again from "Confirm", so an unlock that ran out while the question was open still blocks loosening.
    private func finish(confirmed: Bool) {
        let draft = rule
        let decide: (Bool) -> Void = { mayLoosen in
            checking = false
            let saved = Self.explicit(savedRule())
            if draft == saved { close(); return }
            if !appBlockRuleIsTighterOrEqual(from: saved, to: draft) && !mayLoosen {
                refuse("That loosens this app's rule. Ask your accountability partner for the usual 10 minutes first.")
                return
            }
            // Something got stricter (the saved rule is not at least as strict as the draft): ask once.
            if layerLocking && !confirmed && !appBlockRuleIsTighterOrEqual(from: draft, to: saved) {
                showTighten = true
                return
            }
            onChange(draft)
            close()
        }
        if appBlockRuleIsTighterOrEqual(from: Self.explicit(savedRule()), to: draft) { decide(false) }
        else if !layerLocking { decide(canEdit) }
        else { checking = true; unlockNow(decide) }
    }

    private func savePending() {
        rule.normalize()
        onConfirm(rule)
        initial = rule
        isPending = false
        close()
    }

    /// What the question is about, one line per setting that changes (everything chosen, for a new app).
    private func lockSummary(from old: AppBlockRule?) -> String {
        var lines: [String] = []
        let r = rule
        if r.isFullyBlocked {
            lines.append("Blocked all day, every day")
        } else {
            if old == nil || old?.isFullyBlocked == true || old?.unlockWindows != r.unlockWindows {
                if !r.unlockWindows.isEmpty { lines.append("Opens only " + Self.windowsText(r.unlockWindows)) }
                else if old?.unlockWindows.isEmpty == false { lines.append("No time rule") }
            }
            if old == nil || old?.isFullyBlocked == true || old?.location != r.location {
                if let l = r.location { lines.append("App \(l.allowInside ? "allowed" : "blocked") inside \(Self.radiusText(l.radiusMeters)) of the pin") }
                else if old?.location != nil { lines.append("No place rule") }
            }
            if let m = r.budgetMinutes, old == nil || old?.budgetMinutes != m || old?.budgetPeriod != r.budgetPeriod {
                lines.append("\(m) minutes a \(r.budgetPeriod == .day ? "day" : "week")")
            }
            if let m = r.cooldownMinutes, old == nil || old?.cooldownMinutes != m { lines.append("\(m) minutes between opens") }
            if let m = r.sessionLimitMinutes, old == nil || old?.sessionLimitMinutes != m { lines.append("\(m) minutes per sitting") }
        }
        if r.websiteOn, old == nil || old?.websiteOn != true || old?.siteId != r.siteId {
            lines.append("Website too: " + (KnownSites.site(r.siteId)?.name ?? "chosen site"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: text

    /// Live status only (the description is in the Website bubble). Nil = nothing shown.
    private var websiteStatus: String? {
        if rule.websiteOn, !isPending, !dirty, !WebDomainBlocker.lastApplyOk {
            return "Website part not active now. App rule still works."
        }
        return nil
    }

    private var locationInfo: String {
        // 2026-12-27: background wake-ups are back (AppLocationRules.swift); the text says what Always does and how to turn it on.
        // 2026-12-28: shown in the Location rule bubble, no longer under the switch.
        return "Pick a place and a radius: inside it this app is either allowed or blocked. It works together with the times above: when both are on, the app opens only when BOTH allow. Off: the place does not block. Smallest circle is about 50 ft. With Location set to Always, the rule updates when you arrive or leave, even while Switchback is closed; circles under about 330 ft are exact only when you open Switchback. An allowed place opens the app only on a sharp reading inside the circle. A blocked place unlocks only when, even allowing for the reading's error, you are clearly outside it. Until your location is known, the app stays blocked."
        + "\n\nTo make it work while Switchback is closed, go to iPhone Settings > Privacy & Security > Location Services > Switchback and choose Always."
        + "\n\nTo set the pin: search for a place, press and hold on the map, or use your current location."
    }
    private static func radiusText(_ meters: Double) -> String {
        let feet = meters * 3.28084
        if feet < 1000 { return "\(Int((feet / 10).rounded()) * 10) ft" }
        return String(format: "%.1f mi", meters / 1609.34)
    }

    private static func windowsText(_ list: [TimeWindow]) -> String {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
        let at = { (m: Int) -> String in f.string(from: Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()) }
        return list.map { at($0.startMinute) + " to " + at($0.endMinute) }.joined(separator: ", ")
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

/// Odometer-style length picker (build 82): scroll to the hours and minutes wanted. It only edits the draft; the editor's one Save (with its one
/// lock question and, for a looser value, the same partner check as before) confirms the final number. The value is held inside `range`.
private struct DurationWheel: View {
    @Binding var minutes: Int
    let range: ClosedRange<Int>
    // The wheels have their own state so that a clamped value can be pushed BACK to them: without it, scrolling to 10 h 30 m (clamped to 10 h) or
    // to 0 m (clamped to the minimum) would leave the wheel showing a number that is not the one in the draft.
    @State private var hours: Int
    @State private var mins: Int

    init(minutes: Binding<Int>, range: ClosedRange<Int>) {
        _minutes = minutes
        self.range = range
        _hours = State(initialValue: minutes.wrappedValue / 60)
        _mins = State(initialValue: minutes.wrappedValue % 60)
    }

    private func picked(_ h: Int, _ m: Int) {
        let v = min(max(h * 60 + m, range.lowerBound), range.upperBound)
        if minutes != v { minutes = v }
        show(v)
    }

    private func show(_ v: Int) {
        if hours != v / 60 { hours = v / 60 }
        if mins != v % 60 { mins = v % 60 }
    }

    var body: some View {
        HStack(spacing: 0) {
            Picker("Hours", selection: $hours) {
                ForEach(0...(range.upperBound / 60), id: \.self) { h in Text("\(h) h").tag(h) }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
            .compositingGroup()
            .clipped()
            .contentShape(Rectangle())
            Picker("Minutes", selection: $mins) {
                ForEach(0..<60, id: \.self) { m in Text("\(m) min").tag(m) }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
            .compositingGroup()
            .clipped()
            .contentShape(Rectangle())
        }
        .frame(height: 140)
        .onChange(of: hours) { h in picked(h, mins) }
        .onChange(of: mins) { m in picked(hours, m) }
        .onChange(of: minutes) { v in show(v) }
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

/// One "i" bubble: id is the block type's title, text its description (2026-12-28).
private struct RuleInfo: Identifiable {
    let id: String
    let text: String
}

/// 2026-12-28, Kanyon: "can we make it so you can search locations? Might help the user pin". Apple MapKit search only
/// (no key, no other service, no new permission). Picking a result calls the same setPin a long press uses, so the
/// radius, inside/outside choice and every other rule stay as they are. A separate page so the results are never
/// hidden under the keyboard and typing does not redraw the map.
private struct PlaceSearchView: View {
    let near: CLLocationCoordinate2D?
    let onPick: (CLLocationCoordinate2D) -> Void
    @StateObject private var search = PlaceSearch()
    @State private var query = ""
    @State private var looking = false
    @State private var failed: String? = nil
    @Environment(\.presentationMode) private var presentation

    var body: some View {
        List {
            if let failed {
                Text(failed).font(.caption).foregroundColor(.orange)
            }
            if search.unavailable {
                Text("Search is not available right now.").font(.caption).foregroundColor(.orange)
            }
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Type an address or a place name.").font(.caption).foregroundColor(.secondary)
            }
            ForEach(search.results, id: \.self) { r in
                Button {
                    pick(r)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).foregroundColor(.primary)
                        if !r.subtitle.isEmpty {
                            Text(r.subtitle).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .disabled(looking)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Address or place")
        .onChange(of: query) { q in
            failed = nil
            search.update(q)
        }
        .onAppear { search.setNear(near) }
        .navigationTitle("Search for a place")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func pick(_ c: MKLocalSearchCompletion) {
        looking = true
        let lookup = MKLocalSearch(request: MKLocalSearch.Request(completion: c))
        search.running = lookup   // held until it answers (Commander review, Dec 28)
        lookup.start { response, _ in
            looking = false
            search.running = nil
            guard let coord = response?.mapItems.first?.placemark.coordinate, CLLocationCoordinate2DIsValid(coord) else {
                failed = "Could not find that place. Try another result, or press and hold on the map."
                return
            }
            onPick(coord)
            presentation.wrappedValue.dismiss()
        }
    }
}

/// Type-ahead suggestions from Apple's MKLocalSearchCompleter (addresses and places only).
private final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    /// True when Apple's suggestions failed for the current text (offline, for example).
    @Published var unavailable = false
    /// The place lookup in progress, kept alive until it answers.
    var running: MKLocalSearch?
    private let completer = MKLocalSearchCompleter()
    private var active = ""

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    /// Prefer results near the current pin (about 50 km around it).
    func setNear(_ c: CLLocationCoordinate2D?) {
        guard let c else { return }
        completer.region = MKCoordinateRegion(center: c, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
    }

    func update(_ q: String) {
        active = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if active.isEmpty {
            completer.cancel()
            results = []
            unavailable = false
            return
        }
        completer.queryFragment = active
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard !active.isEmpty else { results = []; return }   // a late answer after the field was cleared
        unavailable = false
        results = Array(completer.results.prefix(15))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        results = []
        unavailable = !active.isEmpty
    }
}