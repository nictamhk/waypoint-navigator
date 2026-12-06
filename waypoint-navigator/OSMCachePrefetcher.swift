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
    private var onWiFi = false
    private var isActive = false
    private var target: GeoCoordinate?
    private var check: Task<Void, Never>?
    private var shouldRecheck = false

    private init() {
        network.pathUpdateHandler = { [weak self] path in
            let eligible = path.status == .satisfied && path.usesInterfaceType(.wifi)
                && !path.isExpensive && !path.isConstrained
            Task { @MainActor [weak self] in
                guard let self, onWiFi != eligible else { return }
                onWiFi = eligible
                if eligible {
                    schedule()
                } else {
                    shouldRecheck = false
                    check?.cancel()
                }
            }
        }
        network.start(queue: DispatchQueue(label: "WaypointNavigator.OSMCacheNetwork"))
    }

    func setActive(_ active: Bool) {
        isActive = active
        target = nil
        shouldRecheck = false
        if active {
            // Expire old files even offline or while waiting for a location fix.
            Task {
                await Task.detached(priority: .utility) { OSMCache.prune() }.value
                notifyCacheChanged()
            }
        }
    }

    func checkNearby(_ coordinate: GeoCoordinate) {
        target = coordinate
        schedule()
    }

    func locationUnavailable() {
        target = nil
        shouldRecheck = false
        check?.cancel()
    }

    private func schedule() {
        guard isActive, onWiFi, let target else { return }
        guard check == nil else {
            shouldRecheck = true
            return
        }
        check = Task(priority: .utility) {
            let cells = await Task.detached(priority: .utility) { OSMCache.missingCells(near: target) }.value
            if !Task.isCancelled, !cells.isEmpty, isActive, onWiFi {
                await download(cells)
                notifyCacheChanged()
            }
            check = nil
            if shouldRecheck {
                shouldRecheck = false
                schedule()
            }
        }
    }

    private func download(_ cells: [OSMAreaCell]) async {
        // A multi-request import can finish during iOS's short background execution window.
        // Any cells still missing after suspension are checked again when the app opens.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Nearby OpenStreetMap cache") { [weak self] in
            self?.check?.cancel()
        }
        defer {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            let bytes = try await OpenPlanetData.cache(cells)
            log.info("OpenPlanetData cache request finished after transferring \(bytes, privacy: .public) bytes.")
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
    @State private var checked = false

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                OSMCachePrefetcher.shared.setActive(phase == .active)
                if phase == .active {
                    checked = false
                    check()
                }
            }
            .onChange(of: locationManager.latestFix) { _, _ in check() }
            .onChange(of: locationManager.isAuthorized) { _, authorized in
                if authorized {
                    check()
                } else {
                    checked = false
                    OSMCachePrefetcher.shared.locationUnavailable()
                }
            }
    }

    private func check() {
        guard !checked, scenePhase == .active, locationManager.isAuthorized,
              let fix = locationManager.latestFix, (0...2_000).contains(fix.horizontalAccuracy),
              (-5...60).contains(Date.now.timeIntervalSince(fix.timestamp)) else { return }
        checked = true
        OSMCachePrefetcher.shared.checkNearby(GeoCoordinate(fix.coordinate))
    }
}
