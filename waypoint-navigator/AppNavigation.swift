import NavigationCore
import Observation
import SwiftUI

enum MainTab: Hashable {
    case home, planner, library, settings
}

struct RouteEditRequest: Identifiable {
    let id = UUID()
    let route: SavedRoute
    let reversed: Bool
}

struct DriveIdentity {
    let routeID: UUID?
    let number: String
    let name: String
    let color: SavedRouteColor

    init(routeID: UUID?, number: String, name: String, color: SavedRouteColor) {
        self.routeID = routeID
        self.number = number
        self.name = name
        self.color = color
    }

    init(route: SavedRoute) {
        self.init(routeID: route.id, number: route.routeNumber, name: route.name, color: route.color)
    }
}

struct ActiveDrive {
    let identity: DriveIdentity
    let snapshot: RouteSnapshot
    let session: DriveSessionModel

    var nextStopLabel: String {
        if let stop = session.displayNextStop, snapshot.waypoints.indices.contains(stop.index) {
            let name = snapshot.waypoints[stop.index].name.resolved(preferring: ["en", "fr"]) ?? "Stop"
            if session.latest?.isOffRoute == true, session.provisionalProgress != nil {
                return "Next if rejoining: \(name)"
            }
            if session.progress == nil, session.lastReliableProgress != nil { return "Last known next stop: \(name)" }
            return "Next stop: \(name)"
        }
        return session.progress == nil ? "Waiting for route position" : "Terminus reached"
    }
}

@MainActor @Observable
final class AppNavigation {
    var tab: MainTab = .home
    var showsDrive = false
    var driveError: String?
    private(set) var activeDrive: ActiveDrive?
    private(set) var isPreparingDrive = false
    private(set) var editRequest: RouteEditRequest?
    private(set) var routes: [SavedRoute] = []
    private(set) var libraryRevision = 0
    private(set) var libraryError: String?
    private(set) var recentRouteIDs: [UUID]

    private static let recentKey = "recentRouteActivity"

    init() {
        recentRouteIDs = (UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? [])
            .compactMap(UUID.init(uuidString:))
    }

    var recentRoutes: [SavedRoute] {
        let lookup = Dictionary(routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentRouteIDs.compactMap { lookup[$0] }
    }

    func reloadRoutes() {
        do {
            routes = SavedRouteStore.sortedByRouteNumber(try SavedRouteStore.loadAll())
            libraryError = nil
            libraryRevision += 1
        } catch {
            libraryError = "Could not read saved routes: \(error.localizedDescription)"
        }
    }

    func edit(_ route: SavedRoute, reversed: Bool = false) {
        editRequest = RouteEditRequest(route: route, reversed: reversed)
        recordRouteActivity(route.id)
        tab = .planner
    }

    func consumeEditRequest(_ request: RouteEditRequest) {
        if editRequest?.id == request.id { editRequest = nil }
    }

    func delete(_ route: SavedRoute) throws {
        try SavedRouteStore.delete(id: route.id)
        routes.removeAll { $0.id == route.id }
        libraryRevision += 1
        recentRouteIDs.removeAll { $0 == route.id }
        storeRecentRoutes()
    }

    func startDrive(_ route: SavedRoute, reversed: Bool) {
        let identity = DriveIdentity(route: route)
        beginDrive(identity) { session in
            let planner = RouteViewModel()
            planner.loadSavedRoute(route, reversed: reversed)
            if !planner.hasCompleteRoute { await planner.updateRoute() }
            if let error = planner.errorMessage { throw DrivePreparationError.refreshFailed(error) }
            return try await planner.prepareDrive(in: session)
        }
    }

    func startDrive(from planner: RouteViewModel, identity: DriveIdentity) {
        beginDrive(identity) { session in try await planner.prepareDrive(in: session) }
    }

    private func beginDrive(_ identity: DriveIdentity,
                            prepare: @escaping (DriveSessionModel) async throws -> RouteSnapshot) {
        guard !isPreparingDrive else { return }
        if activeDrive?.session.isDriving == true {
            driveError = "A drive is already in progress. Resume it from Home to end it before starting another."
            return
        }
        isPreparingDrive = true
        Task {
            defer { isPreparingDrive = false }
            let session = DriveSessionModel()
            session.activityRouteID = identity.routeID
            session.activityRouteColor = identity.color
            DrivePreferences.apply(to: &session.announcementContent)
            session.announcementContent.number = identity.number
            session.announcementContent.routeName = identity.name
            do {
                let snapshot = try await prepare(session)
                activeDrive = ActiveDrive(identity: identity, snapshot: snapshot, session: session)
                if let id = identity.routeID { recordRouteActivity(id) }
                showsDrive = true
            } catch {
                driveError = error.localizedDescription
            }
        }
    }

    func resumeDrive() {
        if activeDrive?.session.isDriving == true { showsDrive = true }
    }

    func showHomeDuringDrive() {
        tab = .home
        showsDrive = false
    }

    func endDrive() {
        activeDrive?.session.stopDrive()
        showHomeDuringDrive()
    }

    func driveViewDismissed() {
        if activeDrive?.session.isDriving != true { activeDrive = nil }
    }

    private func recordRouteActivity(_ id: UUID) {
        recentRouteIDs.removeAll { $0 == id }
        recentRouteIDs.insert(id, at: 0)
        recentRouteIDs = Array(recentRouteIDs.prefix(24))
        storeRecentRoutes()
    }

    private func storeRecentRoutes() {
        UserDefaults.standard.set(recentRouteIDs.map(\.uuidString), forKey: Self.recentKey)
    }
}
