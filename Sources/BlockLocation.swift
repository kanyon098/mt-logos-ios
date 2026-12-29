// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import CoreLocation
import WebKit

/* Second unlock condition for Screen Time blocking (2026-10-29). Kanyon: "I want
   to add two conditions to unlock. Including location... the radius should be
   like a half mile." Applies to both DnsFilter.disable() and AppBlocking's
   editing/clear — see renderBlockingSettings()/renderAppBlockingSettings() in
   mtλapp.html, which call this through the "blockLocation" bridge (WebView.swift)
   and will only show the "turn it off" controls once this reports atLocation.

   "When In Use" authorization only, checked on demand right when the web page
   asks (never continuous background tracking) — that keeps this to the lighter,
   one-time-prompt permission tier instead of "Always," a much bigger privacy/App-
   Review ask for an app that's already had three Guideline 3.1.1 rejections this
   month. This can move to continuous tracking later if a live "X mi to go"
   countdown is ever actually wanted.

   Location itself never reaches the server in either direction: this fetches the
   saved PLACES list (lat/lng/radius only, no address — see migrate-blocking-
   locations.sql) from /api/blocking/locations using the same cookie-pull trick
   IAPManager.fetchAccountToken() already uses, gets ONE current fix via
   CLLocationManager, and does the whole distance comparison right here,
   on-device. */
final class BlockLocation: NSObject, CLLocationManagerDelegate {
    static let shared = BlockLocation()

    private let manager = CLLocationManager()
    private var authContinuation: CheckedContinuation<Bool, Never>?
    private var locationContinuation: CheckedContinuation<CLLocation?, Never>?

    private override init() {
        super.init()
        manager.delegate = self
        // 2026-12-03: places can be as small as 50 ft, so ask for the best fix. The check is a
        // short burst (at most 6 s, stops early on a good fix), never continuous tracking.
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    struct CheckResult {
        let atLocation: Bool
        let nearestLabel: String?
        let nearestMiles: Double?
        let error: String?
        /// 2026-11-24, Kanyon: miles from the phone to the CENTRE of every saved place, so the web page
        /// can show "1.4 mi to go" / "You are here" on each approved place card. Only ids and miles
        /// cross the bridge, never coordinates. Empty on any error.
        var distances: [PlaceDistance] = []
    }
    struct PlaceDistance { let id: Int; let miles: Double }

    func check() async -> CheckResult {
        guard await ensureAuthorized() else {
            return CheckResult(atLocation: false, nearestLabel: nil, nearestMiles: nil,
                                error: "No location permission — turn it on in iPhone Settings \u{2192} Switchback \u{2192} Location.")
        }
        async let locationTask = currentLocation()
        async let placesTask = fetchPlaces()
        let (location, places) = await (locationTask, placesTask)
        guard let location else {
            return CheckResult(atLocation: false, nearestLabel: nil, nearestMiles: nil, error: "Could not get your location — try again.")
        }
        // 2026-12-29: Precise Location off. An approximate fix can be off by kilometres, so it never counts as being at a place
        // (it would loosen a lock). Checked after the fix, so a switch-off while the fix was being read is caught too.
        if manager.accuracyAuthorization == .reducedAccuracy {
            return CheckResult(atLocation: false, nearestLabel: nil, nearestMiles: nil,
                               error: "Turn on Precise Location for Switchback so place rules work (iPhone Settings \u{2192} Switchback \u{2192} Location).")
        }
        guard !places.isEmpty else {
            return CheckResult(atLocation: false, nearestLabel: nil, nearestMiles: nil, error: nil)
        }
        var nearestLabel: String?
        var nearestMiles: Double?
        var atLocation = false
        var distances: [PlaceDistance] = []
        for place in places {
            let meters = location.distance(from: CLLocation(latitude: place.lat, longitude: place.lng))
            let miles = meters / 1609.34
            distances.append(PlaceDistance(id: place.id, miles: miles))
            if nearestMiles == nil || miles < nearestMiles! { nearestLabel = place.label; nearestMiles = miles }
            // 2026-12-03: an unlock place works like an ALLOWED zone, so GPS error counts in the user's favor
            // (standing on the pin is never refused because of noise), capped at 50 m so a bad fix cannot unlock far away.
            let slack = min(max(location.horizontalAccuracy, 0), 50)
            // 2026-12-29: a fix rougher than the place (or than 100 m for small places, so 50 ft places still work indoors) never
            // unlocks. Approximate fixes are about a kilometre or worse, so one read just before Precise Location came back is refused.
            let roughLimit = max(place.radiusMiles * 1609.34, 100)
            if location.horizontalAccuracy <= roughLimit, meters <= place.radiusMiles * 1609.34 + slack { atLocation = true }
        }
        if !atLocation, location.horizontalAccuracy > 50 {
            let feet = Int(location.horizontalAccuracy * 3.28084)
            return CheckResult(atLocation: false, nearestLabel: nearestLabel, nearestMiles: nearestMiles,
                               error: "Your location is only exact to about \(feet) ft right now. Step near a window or outside and try again.",
                               distances: distances)
        }
        return CheckResult(atLocation: atLocation, nearestLabel: nearestLabel, nearestMiles: nearestMiles, error: nil, distances: distances)
    }

    /// 2026-11-26: the phone's current position, for the app-rule map ("Use my location", "you are 1.4 mi from this pin").
    /// Reuses the same On-demand When In Use check as everything else in this file; nothing is stored.
    func currentCoordinate() async -> (lat: Double, lng: Double)? {
        guard await ensureAuthorized(), let here = await currentLocation() else { return nil }
        return (here.coordinate.latitude, here.coordinate.longitude)
    }

    func distanceMiles(toLat lat: Double, lng: Double) async -> Double? {
        guard await ensureAuthorized(), let here = await currentLocation() else { return nil }
        return here.distance(from: CLLocation(latitude: lat, longitude: lng)) / 1609.34
    }

    private func ensureAuthorized() async -> Bool {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                authContinuation = continuation
                manager.requestWhenInUseAuthorization()
            }
        @unknown default:
            return false
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard let continuation = authContinuation else { return }
        authContinuation = nil
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: continuation.resume(returning: true)
        default: continuation.resume(returning: false)
        }
    }

    // 2026-12-03: collect fixes for up to 6 s (stop early at 15 m or better) and return the most exact one.
    private var samples: [CLLocation] = []
    private var sampleRun = 0

    private func currentLocation() async -> CLLocation? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                if let old = self.locationContinuation { self.locationContinuation = nil; old.resume(returning: nil) }
                self.locationContinuation = continuation
                self.samples = []
                self.sampleRun += 1
                let run = self.sampleRun
                self.manager.startUpdatingLocation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if run == self.sampleRun { self.finishSampling() } }
            }
        }
    }

    private func finishSampling() {
        manager.stopUpdatingLocation()
        guard let continuation = locationContinuation else { return }
        locationContinuation = nil
        sampleRun += 1
        continuation.resume(returning: samples.min(by: { $0.horizontalAccuracy < $1.horizontalAccuracy }))
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        DispatchQueue.main.async {
            guard self.locationContinuation != nil else { return }
            self.samples += locations.filter { $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSinceNow) < 30 }
            if let best = self.samples.map(\.horizontalAccuracy).min(), best <= 15 { self.finishSampling() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async {
            // "Location unknown" is temporary; keep waiting until the 6 s deadline. Anything else ends the burst.
            if (error as? CLError)?.code == .locationUnknown { return }
            self.finishSampling()
        }
    }

    private struct Place: Decodable { let id: Int; let label: String; let lat: Double; let lng: Double; let radiusMiles: Double }
    private struct PlacesResponse: Decodable { let locations: [Place] }

    private func fetchPlaces() async -> [Place] {
        guard let url = URL(string: "https://mtlogos.com/api/blocking/locations") else { return [] }
        let cookies = await allWebViewCookies()
        guard let sid = cookies.first(where: { $0.name == "sid" && $0.domain.contains("mtlogos.com") }) else { return [] }
        var request = URLRequest(url: url)
        request.setValue("\(sid.name)=\(sid.value)", forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return [] }
            return try JSONDecoder().decode(PlacesResponse.self, from: data).locations
        } catch {
            return []
        }
    }

    private func allWebViewCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }
}
