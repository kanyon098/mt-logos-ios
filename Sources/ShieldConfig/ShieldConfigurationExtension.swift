// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import ManagedSettings
import ManagedSettingsUI
import UIKit

/* Shield Configuration Extension (2026-11-16) — real request, with a reference
   screenshot of a competitor's own shield screen: "when an app is blocked, it
   needs a block screen like screenzen has, so just do a black screen with the
   mt. logos logo on it." Without this extension, a shielded app shows iOS's
   own generic default screen — there was never any Mt. Logos branding on it
   at all before now, regardless of anything AppBlocking.swift already did.

   This is its own small, separate binary (an app extension, same shape as
   MonitorExtension — see project.yml) that Apple's system calls to ask "what
   should the shield for this app/category/web domain look like?" It has no UI
   of its own beyond that answer; ManagedSettingsUI renders the actual screen
   from the ShieldConfiguration returned below. */
class ShieldConfigurationExtension: ShieldConfigurationDataSource {
    override func configuration(shielding application: Application) -> ShieldConfiguration {
        mtLogosShieldConfiguration(app: true)
    }
    override func configuration(shielding application: Application, in category: ActivityCategory) -> ShieldConfiguration {
        mtLogosShieldConfiguration(app: true)
    }
    override func configuration(shielding webDomain: WebDomain) -> ShieldConfiguration {
        mtLogosShieldConfiguration()
    }
    override func configuration(shielding webDomain: WebDomain, in category: ActivityCategory) -> ShieldConfiguration {
        mtLogosShieldConfiguration()
    }
}

/* Plain black background + the logo mark, nothing else — deliberately no title/
   subtitle text per "just a black screen with the logo." Button labels/colors
   are left unset so iOS's own default ("Close") still applies; only the
   background and icon are actually being customized here. */
private func mtLogosShieldConfiguration(app: Bool = false) -> ShieldConfiguration {
    // 2026-12-03 DNS guard: while Switchback DNS is off (and the guard is on), say how to turn it back on.
    let g = UserDefaults(suiteName: "group.com.mtlogos.app")
    if g?.bool(forKey: "mtlogos.dnsGuard.dnsOff") == true, g?.bool(forKey: "mtlogos.desired.adultContent") == true,
       (g?.object(forKey: "mtlogos.dnsGuard.on") as? Bool ?? true) {
        return ShieldConfiguration(
            backgroundColor: .black,
            icon: UIImage(named: "ShieldLogo"),
            title: ShieldConfiguration.Label(text: "Switchback DNS is off", color: .white),
            subtitle: ShieldConfiguration.Label(text: "Turn it back on: Settings > General > VPN & Device Management > DNS > Switchback. Then open Switchback.", color: .lightGray)
        )
    }
    // 2026-12-30 (Kanyon's report: Instagram stayed blocked in its time window and the screen did not say why): one fixed line on
    // app shields pointing to the screen that does say why (times vs place). Fixed text only: this extension has no App Group
    // entitlement (project.yml ShieldConfig), so it cannot read the per-app reason. Changes the Nov 16 "logo only" look; undo = drop it.
    if app {
        return ShieldConfiguration(
            backgroundColor: .black,
            icon: UIImage(named: "ShieldLogo"),
            title: ShieldConfiguration.Label(text: "Blocked by your Switchback rule", color: .white),
            subtitle: ShieldConfiguration.Label(text: "Open Switchback > App rules to see if it is the time or the place.", color: .lightGray)
        )
    }
    return ShieldConfiguration(
        backgroundColor: .black,
        icon: UIImage(named: "ShieldLogo")
    )
}
