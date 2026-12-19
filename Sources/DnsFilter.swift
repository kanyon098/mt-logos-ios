// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import NetworkExtension

/* Content blocking (2026-10-08) — see worker/src/index.js's "/dns-query" route for
   the server half and its own long comment for why DNS, specifically, is the one
   mechanism that works on a normal personal iPhone: no Family Controls picker (which
   would force exposing the block list to whoever picks), no Network Extension content
   filter (which Apple restricts to supervised/managed devices, never a personal one).

   NEDNSSettingsManager needs no special entitlement — it's the same public API real
   shipped DNS-filter apps (AdGuard DNS, NextDNS, Cloudflare's own 1.1.1.1 app) use.
   Turning it on shows the person ONE system "Allow DNS Settings" prompt (not a
   Screen Time passcode) and from then on every DNS lookup this phone makes — every
   browser, every app, every search engine — goes through mtlogos.com/dns-query
   first. The actual block list never leaves the server; this just points the phone
   at the resolver that checks it. */
final class DnsFilter {
    /// 2026-10-12, real bug found in a security audit: this used to report whether the
    /// loadFromPreferences CALL ITSELF succeeded, not whether this app's DNS config is
    /// actually the one active on the device. If someone goes to iOS Settings -> General
    /// -> VPN & Device Management and turns off or deletes the Mt. Logos DNS config
    /// directly (a path Apple always exposes and this app has no way to block — see
    /// disable()'s own comment on that honest limit), the load call still succeeds fine
    /// with error == nil, so this kept reporting "protected" while every adult-content
    /// domain was resolving normally. NEDNSSettingsManager exposes a real isEnabled
    /// property for exactly this distinction; now actually reads it.
    static func isEnabled(completion: @escaping (Bool) -> Void) {
        NEDNSSettingsManager.shared().loadFromPreferences { error in
            // 2026-10-12, real bug found in a fresh audit pass: unlike enable()/disable()
            // just below, this completion was never dispatched to the main thread.
            // loadFromPreferences's callback queue isn't documented/guaranteed to be
            // main, and the only caller (WebView.swift's dnsFilter bridge) feeds this
            // straight into evaluateJavaScript(), which REQUIRES the main thread —
            // calling it off-thread is undefined behavior (most often a silent no-op).
            // renderBlockingSettings() calls this on nearly every Accountability-tab
            // render, so the "protected" indicator could nondeterministically fail to
            // update on a real, frequently-hit path, not just an edge case.
            let on = error == nil && NEDNSSettingsManager.shared().isEnabled
            DispatchQueue.main.async { completion(on) }
        }
    }

    /// 2026-12-02: whether a Switchback DNS setting is SAVED, and whether iOS has it ENABLED (chosen in Settings). Reported separately from the
    /// Screen Time filter, which is what the Block adult content switch follows.
    static func state(completion: @escaping (Bool, Bool) -> Void) {
        let manager = NEDNSSettingsManager.shared()
        manager.loadFromPreferences { error in
            let saved = error == nil && manager.dnsSettings != nil
            let enabled = error == nil && manager.isEnabled
            DispatchQueue.main.async { completion(saved, enabled) }
        }
    }

    /// Prompts the system "Allow DNS Settings" dialog and, once approved, routes the
    /// device's DNS through mtlogos.com/dns-query. DoH (DNS-over-HTTPS) — the same
    /// transport the server route already speaks — rather than DoT, since it's a plain
    /// HTTPS POST and needs no extra port/protocol allowances.
    ///
    /// `token` (2026-11-09) — this account's own dns_tokens value, fetched by the web
    /// page (GET /api/dns-token) and passed down through WebView.swift's "dnsFilter"
    /// bridge. Baked right into the resolver URL itself, exactly the way a real
    /// DNS-filter app would scope a shared resolver to one subscriber — it's what lets
    /// /dns-query tell this phone's queries apart from everyone else's, so a person's
    /// own added sites (see user_block_domains in worker/src/index.js) only ever block
    /// for THEM, never globally. Optional and backward compatible on purpose: nil just
    /// means "global list only," the exact behavior this had before the per-user list
    /// existed, so a failed token fetch never blocks turning protection on at all.
    /// 2026-11-22, REAL BUG, reported live: "Block adult content" showed a real
    /// system error, "configuration is unchanged," and refused to turn on.
    /// Root cause: this called saveToPreferences on a `NEDNSSettingsManager`
    /// that had never loaded the device's current preferences first. This is
    /// a well-known NEDNSSettingsManager gotcha, not specific to this app —
    /// the manager has no baseline to diff the new settings against until
    /// loadFromPreferences has run at least once, so a save can be refused as
    /// a no-op ("unchanged") even when nothing was ever actually turned on.
    /// Fix: always loadFromPreferences first, build and assign the new
    /// settings inside that completion, then save — same pattern
    /// isEnabled() above already uses correctly.
    ///
    /// 2026-11-25, REAL BUG, reported again live ("configuration is unchanged" under the Block
    /// adult content toggle, protection Off): the load-first fix above is not enough on a phone
    /// that already has this app's DNS configuration saved. If that saved configuration is
    /// identical to the one being saved (the normal case when someone switched it off in iPhone
    /// Settings, or it was never fully enabled), iOS refuses the save with an "unchanged" error
    /// and the filter stays OFF while the page shows that raw message. Now: (1) already enabled
    /// with this same server = success, nothing to do; (2) an "unchanged" refusal is not shown as
    /// an error: re-read the real state, and if it is on, success; (3) if it is still off, remove
    /// the stale saved configuration and save a fresh one (this brings back the single system
    /// "Allow DNS Settings" prompt); (4) only if iOS still refuses, a plain instruction. Every path
    /// only ever turns protection ON; nothing here loosens anything.
    static func enable(token: String?, completion: @escaping (Bool, String?) -> Void) {
        let manager = NEDNSSettingsManager.shared()
        let base = "https://mtlogos.com/dns-query"
        let urlString: String
        if let token, !token.isEmpty { urlString = base + "/" + token } else { urlString = base }
        func finish(_ ok: Bool, _ message: String?) { DispatchQueue.main.async { completion(ok, message) } }
        /// 2026-12-01: the real system error with its domain, code and the manager's enabled flag, so a failure can be read back exactly.
        func describe(_ error: Error, _ m: NEDNSSettingsManager) -> String {
            let n = error as NSError
            return "\(error.localizedDescription) [\(n.domain) \(n.code), enabled=\(m.isEnabled ? 1 : 0)]"
        }
        func isUnchanged(_ error: Error) -> Bool { error.localizedDescription.lowercased().contains("unchanged") }
        func freshSettings() -> NEDNSOverHTTPSSettings {
            let settings = NEDNSOverHTTPSSettings(servers: [])
            settings.serverURL = URL(string: urlString)
            return settings
        }
        manager.loadFromPreferences { _ in
            if manager.isEnabled,
               let current = manager.dnsSettings as? NEDNSOverHTTPSSettings,
               current.serverURL?.absoluteString == urlString {
                finish(true, nil)
                return
            }
            manager.dnsSettings = freshSettings()
            manager.saveToPreferences { error in
                guard let error = error else { finish(true, nil); return }
                guard isUnchanged(error) else { finish(false, describe(error, manager)); return }
                manager.loadFromPreferences { _ in
                    if manager.isEnabled { finish(true, nil); return }
                    manager.removeFromPreferences { _ in
                        manager.loadFromPreferences { _ in
                            manager.dnsSettings = freshSettings()
                            manager.saveToPreferences { error2 in
                                if let error2 = error2 {
                                    finish(false, isUnchanged(error2)
                                           ? "Turn it on in iPhone Settings > General > VPN & Device Management > DNS."
                                           : describe(error2, manager))
                                } else {
                                    finish(true, nil)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Reverses enable() — hands DNS back to whatever the device/network normally uses.
    /// Deliberately a real, working "turn it off" path: the accountability model here is
    /// the partner-approval flow around editing settings (see block_edit_* in
    /// worker/src/index.js), not technically preventing removal — same honest limit
    /// every phone-based blocker has, acknowledged directly to Kanyon already.
    /// Threads the real system error back (2026-10-11 fix) — this used to collapse any
    /// failure to a bare false, which is why the page could only ever show a generic
    /// "Something went wrong." with no way to tell what actually happened on the device.
    static func disable(completion: @escaping (Bool, String?) -> Void) {
        // Same loadFromPreferences-first discipline as enable() above, applied
        // here too even though removeFromPreferences hasn't been reported
        // broken — it's the correct way to use this manager either direction,
        // and there's no reason to leave the same class of bug half-fixed.
        let manager = NEDNSSettingsManager.shared()
        manager.loadFromPreferences { _ in
            manager.removeFromPreferences { error in
                DispatchQueue.main.async {
                    if let error = error {
                        completion(false, error.localizedDescription)
                    } else {
                        completion(true, nil)
                    }
                }
            }
        }
    }
}
