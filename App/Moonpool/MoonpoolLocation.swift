import CoreLocation
import Foundation
import RiptideCore

/// Resolves approximate on-device coordinates for Moonpool's solar cycle.
/// Defaults to the device time zone with zero prompts; optionally upgrades to
/// one-shot coarse CoreLocation (~3 km) when the user opts in from Appearance settings.
@MainActor @Observable
final class MoonpoolLocation: NSObject, CLLocationManagerDelegate {
    static let shared = MoonpoolLocation()

    private enum Key {
        static let enabled = "moonpool.location.enabled"
        static let latitude = "moonpool.location.latitude"
        static let longitude = "moonpool.location.longitude"
        static let updatedAt = "moonpool.location.updatedAt"
    }

    private static let refreshInterval: TimeInterval = 6 * 3600

    private let defaults = UserDefaults.standard
    private let manager = CLLocationManager()
    @ObservationIgnored private var requesting = false
    @ObservationIgnored var onUpdate: (() -> Void)?

    private(set) var isEnabled: Bool
    private(set) var authorizationStatus: CLAuthorizationStatus
    private(set) var cachedCoordinates: SolarCoordinates?
    private(set) var deniedNotice = false

    private override init() {
        let enabled = defaults.bool(forKey: Key.enabled)
        self.isEnabled = enabled
        self.authorizationStatus = manager.authorizationStatus
        if defaults.object(forKey: Key.latitude) != nil && defaults.object(forKey: Key.longitude) != nil {
            let lat = defaults.double(forKey: Key.latitude)
            let lon = defaults.double(forKey: Key.longitude)
            if lat.isFinite && lon.isFinite {
                self.cachedCoordinates = SolarCoordinates(latitude: lat, longitude: lon)
            }
        }
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    var usingDeviceLocation: Bool {
        isEnabled && isAuthorized && cachedCoordinates != nil
    }

    var activeCoordinates: SolarCoordinates {
        if usingDeviceLocation, let cachedCoordinates {
            return cachedCoordinates
        }
        return SolarCoordinates.approximate(for: .autoupdatingCurrent)
    }

    func setEnabled(_ enabled: Bool) {
        deniedNotice = false
        guard enabled else {
            isEnabled = false
            defaults.set(false, forKey: Key.enabled)
            onUpdate?()
            return
        }

        switch manager.authorizationStatus {
        case .notDetermined:
            isEnabled = true
            defaults.set(true, forKey: Key.enabled)
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            isEnabled = true
            defaults.set(true, forKey: Key.enabled)
            requestCoarseFix(force: true)
            onUpdate?()
        case .denied, .restricted:
            isEnabled = false
            defaults.set(false, forKey: Key.enabled)
            deniedNotice = true
            onUpdate?()
        @unknown default:
            isEnabled = false
            defaults.set(false, forKey: Key.enabled)
            onUpdate?()
        }
    }

    func refreshIfNeeded() {
        guard isEnabled, isAuthorized else { return }
        let updatedAt = defaults.double(forKey: Key.updatedAt)
        let stale = cachedCoordinates == nil || Date.now.timeIntervalSince1970 - updatedAt > Self.refreshInterval
        if stale {
            requestCoarseFix(force: false)
        }
    }

    private func requestCoarseFix(force: Bool) {
        guard !requesting else { return }
        if !force, cachedCoordinates != nil {
            let updatedAt = defaults.double(forKey: Key.updatedAt)
            if Date.now.timeIntervalSince1970 - updatedAt <= Self.refreshInterval { return }
        }
        requesting = true
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.requestLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            guard self.isEnabled else { return }
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                self.deniedNotice = false
                self.requestCoarseFix(force: true)
            case .denied, .restricted:
                self.isEnabled = false
                self.defaults.set(false, forKey: Key.enabled)
                self.deniedNotice = true
                self.onUpdate?()
            case .notDetermined:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let coordinate = locations.last?.coordinate
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.requesting = false
            guard let coordinate, coordinate.latitude.isFinite, coordinate.longitude.isFinite else { return }
            // Round to ~0.05° (~5 km) to avoid storing precise location while keeping solar times accurate to ~15s.
            let lat = (coordinate.latitude * 20).rounded() / 20
            let lon = (coordinate.longitude * 20).rounded() / 20
            self.defaults.set(lat, forKey: Key.latitude)
            self.defaults.set(lon, forKey: Key.longitude)
            self.defaults.set(Date.now.timeIntervalSince1970, forKey: Key.updatedAt)
            self.cachedCoordinates = SolarCoordinates(latitude: lat, longitude: lon)
            self.onUpdate?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.requesting = false
        }
    }
}
