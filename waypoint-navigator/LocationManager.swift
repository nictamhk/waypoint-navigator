import CoreLocation
import Observation

/// Owns the CLLocationManager: asks for permission and publishes the user's position.
/// It knows nothing about maps or waypoints.
@MainActor
@Observable
final class LocationManager: NSObject, CLLocationManagerDelegate {

    /// Latest known position of the user (nil until the first GPS fix).
    private(set) var userCoordinate: CLLocationCoordinate2D?
    private(set) var latestFix: CLLocation?
    private(set) var compassHeading: CLLocationDirection?

    /// Current permission state.
    private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy

    var hasFix: Bool { userCoordinate != nil }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    private let manager = CLLocationManager()
    private var isUpdatingHeading = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 10 // metres; avoids a flood of tiny updates
    }

    /// Call once when the screen appears.
    func start() {
        handleAuthorizationChange(manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
    }

    func requestWhenInUseAuthorization() {
        guard manager.authorizationStatus == .notDetermined else {
            start()
            return
        }
        manager.requestWhenInUseAuthorization()
    }

    func setCompassActive(_ active: Bool) {
        let shouldUpdate = active && CLLocationManager.headingAvailable()
        guard shouldUpdate != isUpdatingHeading else { return }
        isUpdatingHeading = shouldUpdate
        if shouldUpdate {
            manager.startUpdatingHeading()
        } else {
            manager.stopUpdatingHeading()
            compassHeading = nil
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization) {
        if accuracyAuthorization != accuracy || (status != .authorizedWhenInUse && status != .authorizedAlways) {
            latestFix = nil
            userCoordinate = nil
        }
        authorizationStatus = status
        accuracyAuthorization = accuracy
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            manager.stopUpdatingLocation()
        }
    }

    // MARK: - CLLocationManagerDelegate
    // These callbacks arrive on a system queue, so they hop back to the main actor.

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            self.handleAuthorizationChange(status, accuracy: accuracy)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last else { return }
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            guard self.isAuthorized, self.accuracyAuthorization == accuracy else { return }
            self.latestFix = fix
            self.userCoordinate = fix.coordinate
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading heading: CLHeading) {
        guard heading.headingAccuracy >= 0, heading.trueHeading >= 0 else { return }
        let direction = heading.trueHeading
        Task { @MainActor in
            guard self.isUpdatingHeading else { return }
            self.compassHeading = direction
        }
    }
}
