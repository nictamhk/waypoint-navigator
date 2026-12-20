import NavigationCore
import Observation
import SwiftUI

enum MainTab: Hashable {
    case home, planner, library, journal, settings
}

enum LibrarySection: Hashable {
    case routes, stops
}

enum PlannerEntryMode: Hashable {
    case manual
    case automatic
}

struct PlannerEntryRequest: Identifiable {
    struct Destination {
        let coordinate: GeoCoordinate
        let title: String
        let stopIdentity: StopIdentity?
    }

    let id = UUID()
    let mode: PlannerEntryMode
    var destination: Destination?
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

struct PlannerDeparture: Identifiable {
    let id = UUID()
    let leavesTab: Bool
    fileprivate let action: () -> Void
}

enum RouteGenerationStatus {
    case building(RouteViewModel)
    case ready(RouteViewModel, message: String)
    case failed(String)
}

nonisolated struct DriveIdentity: Codable, Sendable {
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

struct SpecialRouteDraft {
    let planner: RouteViewModel
    let suggestedIdentity: DriveIdentity
}

struct SpecialRouteSaveRequest: Identifiable {
    let id: UUID // The trip ID stays distinct when a special number is reused.
    let number: String
    let draft: SpecialRouteDraft
}

struct ActiveDrive {
    let identity: DriveIdentity
    let snapshot: RouteSnapshot
    let session: DriveSessionModel
    let specialDraft: SpecialRouteDraft?
    let stopIdentities: [UUID: Int64]

    var nextStopLabel: String {
        if let stop = session.displayNextStop, snapshot.waypoints.indices.contains(stop.index) {
            let name = session.displayName(snapshot.waypoints[stop.index]) ?? "Stop"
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
    var plannerHasUnsavedWaypoints = false
    private(set) var plannerDeparture: PlannerDeparture?
    var librarySection: LibrarySection = .routes
    var showsDrive = false
    private(set) var postDriveTripID: UUID?
    private(set) var isDriveCoverOpen = false
    private(set) var specialSaveOffer: SpecialRouteSaveRequest?
    private(set) var specialSaveRequest: SpecialRouteSaveRequest?
    @ObservationIgnored private var lastOfferedSpecialTripID: UUID?
    @ObservationIgnored private var saveAfterDriveDismissal: SpecialRouteSaveRequest?
    private(set) var tripHistoryRequest: TripHistoryRequest?
    var driveError: String?
    private(set) var routeGenerationStatus: RouteGenerationStatus?
    @ObservationIgnored private var routeGenerationTask: Task<Void, Never>?
    private(set) var roadTripRefinementStatus: RouteGenerationStatus?
    @ObservationIgnored private var roadTripRefinementTask: Task<Void, Never>?
    @ObservationIgnored private var roadTripRefinement: RoadTripRefinement?
    private(set) var generatedRouteRequest: GeneratedRouteRequest?
    private(set) var activeDrive: ActiveDrive?
    private(set) var interruptedDrive: InterruptedDrive?
    private(set) var isPreparingDrive = false
    private(set) var editRequest: RouteEditRequest?
    private(set) var plannerEntryRequest: PlannerEntryRequest?
    private(set) var routeSearchRequestID: UUID?
    private(set) var routes: [SavedRoute] = []
    private(set) var stopLibrary = StopLibrary()
    private(set) var libraryRevision = 0
    private(set) var libraryError: String?
    private(set) var recentRouteIDs: [UUID] = []

    init(startup: StartupResult? = nil) {
        guard let startup else { return }
        routes = startup.routes
        stopLibrary = startup.stopLibrary
        recentRouteIDs = startup.recentRouteIDs
        interruptedDrive = startup.interruptedDrive
        if let error = startup.libraryError {
            libraryError = String(localized: "Could not read saved routes: \(error)")
        } else if let error = startup.recoveryError {
            libraryError = String(localized: "Could not recover the last drive: \(error)")
        }
    }

    var activeHistoryTripID: UUID? { activeDrive?.session.activeHistoryTripID ?? interruptedDrive?.id }
    var isGeneratingRoute: Bool {
        if case .building = routeGenerationStatus { return true }
        return false
    }

    func selectTab(_ selection: MainTab) {
        guard tab != selection else { return }
        requestPlannerDeparture(leavesTab: true) { [weak self] in self?.tab = selection }
    }

    func requestPlannerDeparture(leavesTab: Bool = false, action: @escaping () -> Void) {
        guard plannerDeparture == nil else { return }
        if tab == .planner, plannerHasUnsavedWaypoints {
            plannerDeparture = PlannerDeparture(leavesTab: leavesTab, action: action)
        } else {
            action()
        }
    }

    func resolvePlannerDeparture(leave: Bool) {
        let departure = plannerDeparture
        plannerDeparture = nil
        if leave { departure?.action() }
    }

    func openTripHistory(for route: SavedRoute) {
        tripHistoryRequest = TripHistoryRequest(destination: .route(TripHistoryRoute(route)))
        tab = .journal
    }

    func openTripHistory(tripID: UUID) {
        tripHistoryRequest = TripHistoryRequest(destination: .trip(tripID))
        tab = .journal
    }

    var recentRoutes: [SavedRoute] {
        let lookup = Dictionary(routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentRouteIDs.compactMap { lookup[$0] }
    }

    func reloadRoutes(recordingActivityFor routeID: UUID? = nil) {
        do {
            updateLibrary(SavedRouteStore.sortedByRouteNumber(try SavedRouteStore.loadAll()))
            if let routeID {
                recentRouteIDs = try RouteDatabase.local.recordActivity(routeID)
            } else {
                recentRouteIDs = try RouteDatabase.local.recentRouteIDs()
            }
            libraryError = nil
            libraryRevision += 1
        } catch {
            libraryError = "Could not read saved routes: \(error.localizedDescription)"
        }
    }

    private func updateLibrary(_ routes: [SavedRoute]) {
        self.routes = routes
        stopLibrary = StopLibrary(routes: routes)
        if let drive = activeDrive, drive.session.isDriving {
            drive.session.setInterchange(stopLibrary.connections(for: drive.stopIdentities, excluding: drive.identity.number))
        }
    }

    func edit(_ route: SavedRoute, reversed: Bool = false) {
        requestPlannerDeparture { [weak self] in
            guard let self else { return }
            let current = routes.first { $0.id == route.id } ?? route
            editRequest = RouteEditRequest(route: current, reversed: reversed)
            recordRouteActivity(route.id)
            tab = .planner
        }
    }

    func createBranch(of base: SavedRoute) {
        requestPlannerDeparture { [weak self] in
            guard let self else { return }
            let current = routes.first { $0.id == base.id } ?? base
            editRequest = RouteEditRequest(route: current, reversed: false, newBranch: true)
            tab = .planner
        }
    }

    func consumeEditRequest(_ request: RouteEditRequest) {
        if editRequest?.id == request.id { editRequest = nil }
    }

    func openPlanner(mode: PlannerEntryMode, destination: PlannerEntryRequest.Destination? = nil) {
        requestPlannerDeparture { [weak self] in
            self?.plannerEntryRequest = PlannerEntryRequest(mode: mode, destination: destination)
            self?.tab = .planner
        }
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

    func startRoadTripRefinement(_ job: RoadTripRefinement) {
        do {
            try RouteDatabase.local.saveRoadTripRefinement(job, replacing: true)
            roadTripRefinementTask?.cancel()
            runRoadTripRefinement(job)
        } catch {
            if roadTripRefinementTask == nil { roadTripRefinementStatus = .failed(error.localizedDescription) }
        }
    }

    func resumeRoadTripRefinement() {
        guard roadTripRefinement == nil, roadTripRefinementStatus == nil, roadTripRefinementTask == nil else { return }
        roadTripRefinementTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                try RouteDatabase.local.loadRoadTripRefinement()
            }.result
            guard let self, !Task.isCancelled else { return }
            self.roadTripRefinementTask = nil
            switch result {
            case .success(let job):
                if let job { self.runRoadTripRefinement(job) }
            case .failure(let error):
                self.roadTripRefinementStatus = .failed(error.localizedDescription)
            }
        }
    }

    private func runRoadTripRefinement(_ job: RoadTripRefinement) {
        roadTripRefinement = job
        let worker = RouteViewModel()
        if let direction = job.result {
            if worker.restoreRoadTripRefinement(direction, expressMode: job.expressMode,
                                               intervalWaypointIDs: job.intervalWaypointIDs ?? []) {
                roadTripRefinementStatus = .ready(worker, message: roadTripRefinementMessage(job))
            } else {
                roadTripRefinementStatus = .failed("The saved OpenStreetMap preview could not be opened.")
            }
            return
        }

        roadTripRefinementStatus = .building(worker)
        let initialRoute = routeGenerationTask
        roadTripRefinementTask = Task(priority: .utility) {
            do {
                let completed = try await worker.refineRoadTrip(job, initialRoute: initialRoute) { checkpoint in
                    try Task.checkCancellation()
                    try RouteDatabase.local.saveRoadTripRefinement(checkpoint)
                    roadTripRefinement = checkpoint
                }
                try Task.checkCancellation()
                let message = roadTripRefinementMessage(completed)
                roadTripRefinementStatus = .ready(worker, message: message)
                AccessibilityNotification.Announcement(message).post()
            } catch {
                guard !Task.isCancelled else { return }
                roadTripRefinementStatus = .failed("OpenStreetMap refinement could not finish. \(error.localizedDescription)")
            }
            roadTripRefinementTask = nil
        }
    }

    private func roadTripRefinementMessage(_ job: RoadTripRefinement) -> String {
        job.hasReducedCoverage == true
            ? "OpenStreetMap version ready with limited coverage."
            : "OpenStreetMap version ready to review."
    }

    var canRetryRoadTripRefinement: Bool { roadTripRefinement?.result == nil && roadTripRefinement != nil }

    func retryRoadTripRefinement() {
        guard roadTripRefinementTask == nil, let job = roadTripRefinement, job.result == nil else { return }
        runRoadTripRefinement(job)
    }

    @discardableResult
    func discardRoadTripRefinement() -> Bool {
        roadTripRefinementTask?.cancel()
        roadTripRefinementTask = nil
        do {
            if let job = roadTripRefinement { try RouteDatabase.local.deleteRoadTripRefinement(id: job.id) }
            roadTripRefinement = nil
            roadTripRefinementStatus = nil
            return true
        } catch {
            roadTripRefinementStatus = .failed("Could not remove the saved OpenStreetMap refinement. \(error.localizedDescription)")
            return false
        }
    }

    func adoptRoadTripRefinement(_ route: RouteViewModel) {
        requestPlannerDeparture { [weak self] in
            guard let self, !isPreparingDrive, !isGeneratingRoute,
                  case .ready(let candidate, _) = roadTripRefinementStatus, candidate === route,
                  discardRoadTripRefinement() else { return }
            showGeneratedRoute(route)
        }
    }

    func openGeneratedRoute(_ route: RouteViewModel) {
        requestPlannerDeparture { [weak self] in self?.showGeneratedRoute(route) }
    }

    private func showGeneratedRoute(_ route: RouteViewModel) {
        guard !isPreparingDrive else { return }
        generatedRouteRequest = GeneratedRouteRequest(route: route)
        routeGenerationStatus = nil
        tab = .planner
        showsDrive = false
    }

    func consumeGeneratedRouteRequest(_ request: GeneratedRouteRequest) {
        if generatedRouteRequest?.id == request.id { generatedRouteRequest = nil }
    }

    func openRouteSearch() {
        openLibrary(.routes, opensSearch: true)
    }

    func openRouteLibrary() {
        openLibrary(.routes)
    }

    func openStopLibrary() {
        openLibrary(.stops)
    }

    private func openLibrary(_ section: LibrarySection, opensSearch: Bool = false) {
        requestPlannerDeparture(leavesTab: true) { [weak self] in
            self?.routeSearchRequestID = opensSearch ? UUID() : nil
            self?.librarySection = section
            self?.tab = .library
        }
    }

    func renameStop(_ id: Int64, title: String, translations: [String: String]) throws {
        try StopIdentityStore(RouteDatabase.local.connection()).rename(id: id, title: title, translations: translations)
        reloadRoutes()
    }

    func delete(_ route: SavedRoute) throws {
        try SavedRouteStore.delete(id: route.id)
        updateLibrary(routes.filter { $0.id != route.id })
        libraryRevision += 1
        recentRouteIDs.removeAll { $0 == route.id }
    }

    func startDrive(_ route: SavedRoute, reversed: Bool) {
        let identity = DriveIdentity(route: route, reversed: reversed)
        beginDrive(identity, patternKey: reversed ? "reverse" : "forward") {
            let planner = RouteViewModel()
            let latest = self.routes.first { $0.id == route.id } ?? route
            planner.loadSavedRoute(latest, reversed: reversed)
            if reversed, latest.reverseDirection == nil {
                await planner.reverseEditedRoute()
                guard planner.isLoadedReverse else {
                    throw DrivePreparationError.refreshFailed(planner.saveMessage ?? "Could not calculate the reverse direction.")
                }
            }
            if !planner.hasCompleteRoute { await planner.updateRoute() }
            if let error = planner.errorMessage { throw DrivePreparationError.refreshFailed(error) }
            let snapshot = try await planner.prepareDriveSnapshot()
            return (snapshot, nil, planner.stopIdentities)
        }
    }

    func startDrive(from planner: RouteViewModel, identity: DriveIdentity) {
        let patternKey = planner.isLoadedReverse ? "reverse" : "forward"
        beginDrive(identity, patternKey: patternKey) {
            planner.refreshStopNames(from: self.stopLibrary)
            let snapshot = try await planner.prepareDriveSnapshot()
            let draft = identity.routeID == nil ? SpecialRouteDraft(
                planner: planner.draftForSavingDrive(departure: snapshot.plannedDeparture), suggestedIdentity: identity) : nil
            return (snapshot, draft, planner.stopIdentities)
        }
    }

    private func beginDrive(_ requestedIdentity: DriveIdentity, patternKey: String,
                            prepare: @escaping () async throws -> (RouteSnapshot, SpecialRouteDraft?, [UUID: Int64])) {
        guard !isPreparingDrive else { return }
        if let interruptedDrive, interruptedDrive.expiresAt <= .now { reloadInterruptedDrive() }
        if activeDrive?.session.isDriving == true || interruptedDrive != nil {
            driveError = "A drive is already in progress. Resume it from Home to end it before starting another."
            return
        }
        isPreparingDrive = true
        Task {
            defer { isPreparingDrive = false }
            do {
                let (snapshot, draft, stopIdentities) = try await prepare()
                var identity = requestedIdentity
                if let draft, draft.planner.branchSource == nil,
                   let cityLink = await draft.planner.suggestedCityLinkName() {
                    identity = DriveIdentity(routeID: nil, number: identity.number, name: cityLink.name,
                                             color: identity.color, names: identity.names, spokenNames: identity.spokenNames)
                }
                let name = draft == nil ? identity.name : "[Special] \(identity.name)"
                let names = draft == nil ? identity.names : LocalizedText(identity.names.values.mapValues { "[Special] \($0)" })
                let displayedIdentity = DriveIdentity(routeID: identity.routeID, number: identity.number,
                    name: name, color: identity.color, names: names, spokenNames: identity.spokenNames)
                let savedDraft = try draft.map { try $0.planner.encodeDriveSaveDraft(identity: $0.suggestedIdentity) }
                let context = DriveResumeContext(identity: displayedIdentity, stopIdentities: stopIdentities, specialDraft: savedDraft)
                try activateDrive(snapshot, context: context, draft: draft, patternKey: patternKey)
                if let id = identity.routeID { recordRouteActivity(id) }
            } catch {
                driveError = error.localizedDescription
            }
        }
    }

    private func activateDrive(_ snapshot: RouteSnapshot, context: DriveResumeContext, draft: SpecialRouteDraft?,
                               patternKey: String? = nil, resuming interrupted: InterruptedDrive? = nil) throws {
        let identity = context.identity
        let session = DriveSessionModel(history: DriveHistoryStore(database: .local), historyPatternKey: patternKey)
        session.activityRouteID = identity.routeID
        session.activityRouteColor = identity.color
        DrivePreferences.apply(to: &session.announcementContent)
        session.announcementContent.number = interrupted?.number ?? identity.number
        session.announcementContent.routeName = identity.name
        session.announcementContent.routeNames = identity.names
        session.announcementContent.spokenRouteNames = identity.spokenNames
        session.setInterchange(stopLibrary.connections(for: context.stopIdentities, excluding: session.announcementContent.number))
        let assignsNumber = interrupted == nil && draft != nil
        try session.startDrive(snapshot: snapshot, assignsSpecialNumber: assignsNumber, stopIdentities: context.stopIdentities,
                               resumeContext: context, resuming: interrupted)
        if assignsNumber {
            session.setInterchange(stopLibrary.connections(for: context.stopIdentities, excluding: session.announcementContent.number))
        }
        let displayedIdentity = DriveIdentity(routeID: identity.routeID, number: session.announcementContent.number,
            name: identity.name, color: identity.color, names: identity.names, spokenNames: identity.spokenNames)
        activeDrive = ActiveDrive(identity: displayedIdentity, snapshot: snapshot, session: session,
                                  specialDraft: draft, stopIdentities: context.stopIdentities)
        interruptedDrive = nil
        isDriveCoverOpen = true
        showsDrive = true
    }

    func reloadInterruptedDrive() {
        guard activeDrive?.session.isDriving != true, !isPreparingDrive else { return }
        do {
            interruptedDrive = try DriveHistoryStore(database: .local).interruptedDrive(at: .now)
        } catch {
            if let interruptedDrive, interruptedDrive.expiresAt <= .now { self.interruptedDrive = nil }
        }
    }

    func resumeDrive() {
        if activeDrive?.session.isDriving == true {
            isDriveCoverOpen = true
            showsDrive = true
            return
        }
        guard let pendingID = interruptedDrive?.id else { return }
        do {
            interruptedDrive = try DriveHistoryStore(database: .local).interruptedDrive(at: .now)
            guard let interruptedDrive, interruptedDrive.id == pendingID else { return }
            try activateDrive(interruptedDrive.snapshot, context: interruptedDrive.context,
                              draft: specialDraft(for: interruptedDrive), resuming: interruptedDrive)
        } catch {
            driveError = error.localizedDescription
        }
    }

    private func specialDraft(for drive: InterruptedDrive) -> SpecialRouteDraft? {
        guard let draft = drive.context.specialDraft else { return nil }
        let planner = RouteViewModel.restoreDriveSaveDraft(draft, departure: drive.snapshot.plannedDeparture)
        return SpecialRouteDraft(planner: planner, suggestedIdentity: draft.identity)
    }

    func showHomeDuringDrive() {
        if activeDrive?.session.state == .arrived { activeDrive?.session.stopDrive() }
        tab = .home
        if isDriveCoverOpen, let session = activeDrive?.session, !session.isDriving,
           let id = session.lastHistoryTripID,
           (try? TripHistoryStore.local.hasFinishedTripWithRecordedStops(id: id)) == true {
            postDriveTripID = id
            return
        }
        showsDrive = false
    }

    func closePostDriveSummary() {
        showsDrive = false
    }

    func endDrive() {
        if let drive = interruptedDrive, activeDrive?.session.isDriving != true {
            do {
                try DriveHistoryStore(database: .local).finish(id: drive.id, reason: "manual_end", at: drive.lastSavedAt)
                interruptedDrive = nil
                if let draft = specialDraft(for: drive) {
                    lastOfferedSpecialTripID = drive.id
                    specialSaveOffer = SpecialRouteSaveRequest(id: drive.id, number: drive.number, draft: draft)
                }
            } catch {
                driveError = error.localizedDescription
            }
            return
        }
        activeDrive?.session.stopDrive()
        offerToSaveSpecialDrive()
        showHomeDuringDrive()
    }

    func driveViewDismissed() {
        isDriveCoverOpen = false
        postDriveTripID = nil
        if activeDrive?.session.state == .arrived || activeDrive?.session.state == .finished {
            offerToSaveSpecialDrive()
        }
        if activeDrive?.session.isDriving != true { activeDrive = nil }
        if let request = saveAfterDriveDismissal {
            saveAfterDriveDismissal = nil
            specialSaveRequest = request
        }
    }

    func offerToSaveSpecialDrive() {
        guard let drive = activeDrive, !drive.session.isDriving,
              let draft = drive.specialDraft, let id = drive.session.lastHistoryTripID,
              lastOfferedSpecialTripID != id else { return }
        lastOfferedSpecialTripID = id
        specialSaveOffer = SpecialRouteSaveRequest(id: id, number: drive.identity.number, draft: draft)
    }

    func respondToSpecialSaveOffer(_ request: SpecialRouteSaveRequest, save: Bool) {
        guard specialSaveOffer?.id == request.id else { return }
        specialSaveOffer = nil
        guard save else { return }
        if isDriveCoverOpen {
            saveAfterDriveDismissal = request
            showHomeDuringDrive()
        } else {
            specialSaveRequest = request
        }
    }

    func consumeSpecialSaveRequest(_ request: SpecialRouteSaveRequest) {
        if specialSaveRequest?.id == request.id { specialSaveRequest = nil }
    }

    private func recordRouteActivity(_ id: UUID) {
        do {
            recentRouteIDs = try RouteDatabase.local.recordActivity(id)
        } catch {
            libraryError = "Could not save recent route activity: \(error.localizedDescription)"
        }
    }
}
