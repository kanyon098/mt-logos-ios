// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import BackgroundTasks
import UIKit
import WebKit
import UserNotifications

/* Native push registration for the wrapped App Store app — see the "APNs"
   module in worker/src/index.js for why this exists at all: a plain
   WKWebView has never implemented the Web Push API, so push_subscriptions
   (Web Push) can never reach this build regardless of anything the page's
   own JS does. This is the real-APNs half, requested by Kanyon after
   noticing no notifications were ever showing up in the App Store build's
   Notification Center.

   SwiftUI's App protocol has no direct hook for
   application(_:didRegisterForRemoteNotificationsWithDeviceToken:) — that's
   a plain UIApplicationDelegate callback, so this class exists purely to
   receive it (via @UIApplicationDelegateAdaptor in MtLogosApp.swift) and
   hand the result back to the one thing that actually needs it: the web
   page's own JS. `webView` is set by ContentView's onAppear (WebView.swift)
   once the WebViewStore that owns it exists — this class is created before
   that, so it can't just reach in and grab it up front. */
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var shared: AppDelegate?
    weak var webView: WKWebView?

    func application(_ application: UIApplication,
                      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        AppDelegate.shared = self
        UNUserNotificationCenter.current().delegate = self
        application.applicationIconBadgeNumber = 0
        // 2026-12-04 DNS guard: background DNS check (iOS decides when; asked for every 15 minutes).
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.dnsTaskId, using: nil) { task in
            Self.scheduleDnsCheck()
            AppBlocking.shared.checkDnsGuard { task.setTaskCompleted(success: true) }
        }
        Self.scheduleDnsCheck()
        // 2026-12-27: when iOS relaunches Switchback in the background for a location-rule ring, the location manager and its
        // delegate must exist right here (no screen is built on a background launch), or the event is lost.
        if launchOptions?[.location] != nil { LocationRuleMonitor.shared.sync() } else { _ = LocationRuleMonitor.shared }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Self.scheduleDnsCheck()
        }
        return true
    }

    static let dnsTaskId = "com.mtlogos.app.dnscheck"
    static func scheduleDnsCheck() {
        let r = BGAppRefreshTaskRequest(identifier: dnsTaskId)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    // The server side of this (bumpBadgeCount / pending_badge_count reset in
    // worker/src/index.js) only decides what NUMBER the next push should show —
    // it can't touch what's already sitting on the Home Screen icon, since
    // iOS badges are sticky client-side until something local clears them.
    // This is that local clear: fires on every return to the app, not just a
    // cold launch, so reopening from the background after a pile of
    // notifications also zeroes it, same as Kanyon described.
    func applicationDidBecomeActive(_ application: UIApplication) {
        application.applicationIconBadgeNumber = 0
        AppBlocking.shared.reconcileShields()   // 2026-11-29: shield state always matches the rules on foreground
    }

    // requestApnsToken() in mtλapp.html is waiting on exactly one of these two
    // JS calls landing — see its 10-second timeout for what happens if neither
    // ever does (a broken/slow round trip, not just an outright permission
    // denial, which is handled before registerForRemoteNotifications() is even
    // called — see WebView.swift's "apnsRegister" message handler).
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        webView?.evaluateJavaScript("window.__apnsTokenReceived && window.__apnsTokenReceived('\(hex)')")
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        webView?.evaluateJavaScript("window.__apnsTokenFailed && window.__apnsTokenFailed()")
    }

    // Without this, a push that arrives while the app is already open (e.g.
    // testing an accountability poke with the app in the foreground) is
    // received but never actually shown — WKWebView has no concept of "handle
    // this the way Safari would," so it has to be told explicitly to still
    // present the banner/sound rather than swallowing it silently.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                 willPresent notification: UNNotification,
                                 withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
