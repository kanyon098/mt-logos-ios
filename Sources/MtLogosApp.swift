// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import SwiftUI

@main
struct MtLogosApp: App {
    // AppDelegate (Push.swift) exists purely to receive
    // didRegisterForRemoteNotificationsWithDeviceToken — a plain
    // UIApplicationDelegate callback SwiftUI's App protocol has no direct hook
    // for. @UIApplicationDelegateAdaptor is the supported bridge between them.
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
