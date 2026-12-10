import NavigationCore
import Observation
import SwiftUI

enum MainTab: Hashable {
    case home, planner, library, settings
}

enum PlannerEntryMode: Hashable {
    case manual
    case automatic
}

struct PlannerEntryRequest: Identifiable {
    let id = UUID()
    let mode: PlannerEntryMode
}

struct RouteEditRequest: Identifiable {
    let id = UUID()
    let route: SavedRoute
    let reversed: Bool
    var newBranch = false
}

struct GeneratedRouteRequest: Identifiable {
    let id = UUID()
    let route: RouteViewModel
}

enum RouteGenerationStatus {
    case building(RouteViewModel)
    case ready(RouteViewModel, message: String)
    case failed(String)
}

struct DriveIdentity {
    let routeID: UUID?
    let number: String
    let name: String
    let color: SavedRouteColor
    let names: LocalizedText
    let spokenNames: LocalizedText

    init(routeID: UUID?, number: String, name: String, color: SavedRouteColor,
         names: LocalizedText = LocalizedText(), spokenNames: LocalizedText = LocalizedText()) {
        self.routeID = routeID
        self.number = number
        self.name = name
        self.color = color
        self.names = names
        self.spokenNames = spokenNames
    }

    init(route: SavedRoute, reversed: Bool = false) {
        self.init(routeID: route.id, number: route.routeNumber, name: route.displayName(reversed: reversed), color: route.color,
                  names: LocalizedText(route.names), spokenNames: LocalizedText(route.spokenNames))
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
    var tripHistoryRequest: TripHistoryRequest?
    var driveError: String?
    private(set) var routeGenerationStatus: RouteGenerationStatus?
    @ObservationIgnored private var routeGenerationTask: Task<Void, Never>?
    private(set) var generatedRouteRequest: GeneratedRouteRequest?
    private(set) var activeDrive: ActiveDrive?
    private(set) var isPreparingDrive = false
    private(set) var editRequest: RouteEditRequest?
    private(set) var plannerEntryRequest: PlannerEntryRequest?
    private(set) var routeSearchRequestID: UUID?
    private(set) var routes: [SavedRoute] = []
    private(set) var libraryRevision = 0
    private(set) var libraryError: String?
    private(set) var recentRouteIDs: [UUID] = []

    var activeHistoryTripID: UUID? { activeDrive?.session.activeHistoryTripID }
    var isGeneratingRoute: Bool {
        if case .building = routeGenerationStatus { return true }
        return false
    }

    func openTripHistory(for route: SavedRoute? = nil) {
        tripHistoryRequest = TripHistoryRequest(route: route.map(TripHistoryRoute.init))
    }

    var recentRoutes: [SavedRoute] {
        let lookup = Dictionary(routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentRouteIDs.compactMap { lookup[$0] }
    }

    func reloadRoutes() {
        do {
            routes = SavedRouteStore.sortedByRouteNumber(try SavedRouteStore.loadAll())
            recentRouteIDs = try RouteDatabase.local.recentRouteIDs()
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

    func createBranch(of base: SavedRoute) {
        editRequest = RouteEditRequest(route: base, reversed: false, newBranch: true)
        tab = .planner
    }

    func consumeEditRequest(_ request: RouteEditRequest) {
        if editRequest?.id == request.id { editRequest = nil }
    }

    func openPlanner(mode: PlannerEntryMode) {
        plannerEntryRequest = PlannerEntryRequest(mode: mode)
        tab = .planner
    }

    func consumePlannerEntryRequest(_ request: PlannerEntryRequest) {
        if plannerEntryRequest?.id == request.id { plannerEntryRequest = nil }
    }

    func startRouteGeneration(using worker: RouteViewModel,
                              operation: @escaping @MainActor () async -> RouteGenerationStatus?) {
        guard !isGeneratingRoute else { return }
        routeGenerationStatus = .building(worker)
        routeGenerationTask = Task {
            guard !Task.isCancelled else { return }
            let status = await operation()
            guard !Task.isCancelled else { return }
            routeGenerationTask = nil
            routeGenerationStatus = status
        }
    }

    func clearRouteGeneration() {
        routeGenerationTask?.cancel()
        routeGenerationTask = nil
        routeGenerationStatus = nil
    }

    func openGeneratedRoute(_ route: RouteViewModel) {
        guard !isPreparingDrive else { return }
        generatedRouteRequest = GeneratedRouteRequest(route: route)
        routeGenerationStatus = nil
        tripHistoryRequest = nil
        tab = .planner
        showsDrive = false
    }

    func consumeGeneratedRouteRequest(_ request: GeneratedRouteRequest) {
        if generatedRouteRequest?.id == request.id { generatedRouteRequest = nil }
    }

    func openRouteSearch() {
        routeSearchRequestID = UUID()
        tab = .library
    }

    func delete(_ route: SavedRoute) throws {
        try SavedRouteStore.delete(id: route.id)
        routes.removeAll { $0.id == route.id }
        libraryRevision += 1
        recentRouteIDs.removeAll { $0 == route.id }
    }

    func startDrive(_ route: SavedRoute, reversed: Bool) {
        let identity = DriveIdentity(route: route, reversed: reversed)
        beginDrive(identity, patternKey: reversed ? "reverse" : "forward") { session in
            let planner = RouteViewModel()
            planner.loadSavedRoute(route, reversed: reversed)
            if reversed, route.reverseDirection == nil {
                await planner.reverseEditedRoute()
                guard planner.isLoadedReverse else {
                    throw DrivePreparationError.refreshFailed(planner.saveMessage ?? "Could not calculate the reverse direction.")
                }
            }
            if !planner.hasCompleteRoute { await planner.updateRoute() }
            if let error = planner.errorMessage { throw DrivePreparationError.refreshFailed(error) }
            return try await planner.prepareDrive(in: session)
        }
    }

    func startDrive(from planner: RouteViewModel, identity: DriveIdentity) {
        let patternKey = planner.isLoadedReverse ? "reverse" : "forward"
        beginDrive(identity, patternKey: patternKey) { session in try await planner.prepareDrive(in: session) }
    }

    private func beginDrive(_ identity: DriveIdentity, patternKey: String? = nil,
                            prepare: @escaping (DriveSessionModel) async throws -> RouteSnapshot) {
        guard !isPreparingDrive else { return }
        if activeDrive?.session.isDriving == true {
            driveError = "A drive is already in progress. Resume it from Home to end it before starting another."
            return
        }
        isPreparingDrive = true
        Task {
            defer { isPreparingDrive = false }
            let session = DriveSessionModel(history: DriveHistoryStore(database: .local), historyPatternKey: patternKey)
            session.activityRouteID = identity.routeID
            session.activityRouteColor = identity.color
            DrivePreferences.apply(to: &session.announcementContent)
            session.announcementContent.number = identity.number
            session.announcementContent.routeName = identity.name
            session.announcementContent.routeNames = identity.names
            session.announcementContent.spokenRouteNames = identity.spokenNames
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
        if activeDrive?.session.state == .arrived { activeDrive?.session.stopDrive() }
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
        do {
            recentRouteIDs = try RouteDatabase.local.recordActivity(id)
        } catch {
            libraryError = "Could not save recent route activity: \(error.localizedDescription)"
        }
    }
}
