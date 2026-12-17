import CoreLocation
import Foundation
import NavigationCore
import Network
import OSLog
import SwiftUI
import UIKit

@MainActor
final class OSMCachePrefetcher {
    static let shared = OSMCachePrefetcher()
    nonisolated static let cacheChanged = Notification.Name("WaypointOSMCacheChanged")
    private let log = Logger(subsystem: "WaypointNavigator", category: "OSMCache")
    private let network = NWPathMonitor()
    private enum Connection: Sendable { case offline, unmetered, mobile }

    private var connection = Connection.offline
    private var isActive = false
    private var target: GeoCoordinate?
    private var check: Task<Void, Never>?
    private var shouldRecheck = false
    private var clearedThisActivation = false
    private var isClearing = false

    private init() {
        network.pathUpdateHandler = { [weak self] path in
            let connection: Connection
            if path.status != .satisfied || path.isConstrained {
                connection = .offline
            } else if path.isExpensive || path.usesInterfaceType(.cellular) {
                connection = .mobile
            } else {
                connection = .unmetered
            }
            Task { @MainActor [weak self] in
                guard let self, self.connection != connection else { return }
                self.connection = connection
                shouldRecheck = false
                check?.cancel()
                schedule()
            }
        }
        network.start(queue: DispatchQueue(label: "WaypointNavigator.OSMCacheNetwork"))
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            clearedThisActivation = false
            Task {
                await Task.detached(priority: .utility) { OSMCache.prune() }.value
                notifyCacheChanged()
            }
        } else {
            target = nil
            shouldRecheck = false
            // An in-progress download may finish during the short background task.
        }
    }

    func checkNearby(_ coordinate: GeoCoordinate) {
        if let target, target != coordinate { check?.cancel() }
        target = coordinate
        schedule()
    }

    func locationUnavailable() {
        target = nil
        shouldRecheck = false
        check?.cancel()
    }

    func clear() async throws {
        isClearing = true
        clearedThisActivation = true
        shouldRecheck = false
        check?.cancel()
        defer {
            isClearing = false
            notifyCacheChanged()
            schedule()
        }
        try await Task.detached(priority: .utility) { try OSMCache.clear() }.value
    }

    private func schedule() {
        guard isActive, !isClearing, !clearedThisActivation, connection != .offline, let target else { return }
        guard check == nil else {
            shouldRecheck = true
            return
        }
        let allowsMobileData = connection == .mobile
        check = Task(priority: .utility) {
            defer {
                notifyCacheChanged()
                check = nil
                if shouldRecheck {
                    shouldRecheck = false
                    schedule()
                }
            }
            guard !Task.isCancelled else { return }
            await download(near: target, allowsMobileData: allowsMobileData)
        }
    }

    private func download(near target: GeoCoordinate, allowsMobileData: Bool) async {
        let background = UIApplication.shared.beginBackgroundTask(withName: "Nearby OpenStreetMap cache") { [weak self] in
            self?.check?.cancel()
        }
        defer {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            let bytes = try await OpenPlanetData.cacheNearby(target, allowsMobileData: allowsMobileData)
            if bytes > 0 {
                log.info("OpenPlanetData cached nearby areas after transferring \(bytes, privacy: .public) bytes.")
            }
        } catch OpenPlanetData.ImportError.mobileLimitReached {
            log.info("OpenStreetMap automatic downloads reached the mobile data limit.")
        } catch {
            if !Task.isCancelled {
                log.error("OpenPlanetData import failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func notifyCacheChanged() {
        NotificationCenter.default.post(name: Self.cacheChanged, object: nil)
    }
}

struct OSMCacheOnOpen: ViewModifier {
    let locationManager: LocationManager
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(OnboardingCity.preferenceKey) private var cityID = ""
    @State private var checked: Source?

    private enum Source: Equatable { case device(CLAccuracyAuthorization), city(String) }

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .background {
                    checked = nil
                    OSMCachePrefetcher.shared.setActive(false)
                } else if phase == .active {
                    OSMCachePrefetcher.shared.setActive(true)
                    check()
                }
            }
            .onChange(of: locationManager.latestFix) { _, _ in check() }
            .onChange(of: locationManager.isAuthorized) { _, _ in check() }
            .onChange(of: locationManager.accuracyAuthorization) { _, _ in check() }
            .onChange(of: cityID) { _, _ in check() }
    }

    private func check() {
        guard scenePhase == .active else { return }
        if locationManager.isAuthorized {
            let accuracy = locationManager.accuracyAuthorization
            let source = Source.device(accuracy)
            guard checked != source, let fix = locationManager.latestFix,
                  fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
                  (accuracy == .reducedAccuracy || fix.horizontalAccuracy <= 2_000),
                  (-5...60).contains(Date.now.timeIntervalSince(fix.timestamp)) else { return }
            checked = source
            OSMCachePrefetcher.shared.checkNearby(GeoCoordinate(fix.coordinate))
        } else if let city = OnboardingCity.selected(cityID) {
            guard checked != .city(city.id) else { return }
            checked = .city(city.id)
            OSMCachePrefetcher.shared.checkNearby(city.coordinate)
        } else if checked != nil {
            checked = nil
            OSMCachePrefetcher.shared.locationUnavailable()
        }
    }
}
