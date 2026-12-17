import MapKit
import Observation
import NavigationCore
import CoreLocation

enum DrivePreparationError: LocalizedError, Equatable {
    case routeChanged
    case refreshFailed(String)

    var errorDescription: String? {
        switch self {
        case .routeChanged:
            return "The route changed or became incomplete while its leg times were refreshing. Rebuild the route before starting a drive."
        case .refreshFailed(let message):
            return "Could not refresh every leg’s travel time and ETA, so the drive was not started. \(message)"
        }
    }
}

/// Raised when the route does not suit the chosen stop mode; the screen asks the user what to do.
struct ModeSuggestion: Equatable {
    let suggested: AutomaticStopMode
    let distance: CLLocationDistance
    let travelTime: TimeInterval
}

/// Holds the waypoints and the driving legs between them.
/// Asks Apple Maps for one leg at a time, and remembers legs it has already fetched.
@MainActor
@Observable
final class RouteViewModel {

    private(set) var waypoints: [MapWaypoint] = []
    private(set) var errorMessage: String?
    private(set) var saveMessage: String?
    private(set) var savedRoute: SavedRoute?
    /// The source preset survives structural edits to its unsaved working copy.
    private(set) var loadedPreset: SavedRoute?
    /// Review flags belong to the loaded reverse direction, not the matching forward IDs.
    /// Keep them visible through unsaved edits, but exclude stops removed from the draft.
    var loadedReverseReviewStopIDs: Set<UUID> {
        guard isLoadedReverse, let reverse = loadedPreset?.reverseDirection else { return [] }
        return Set(reverse.reviewStopIDs).intersection(waypointIDs)
    }
    private(set) var isRefreshingSavedRoute = false
    private(set) var isRefreshingRoute = false
    private(set) var routeRefreshError: String?
    private(set) var osmRouteProgress: OSMFeatureProvider.RouteProgress?
    private(set) var generationEstimate: ContinuousClock.Instant?
    private(set) var hasReducedOSMCoverage = false
    private(set) var usesAddressFallback = false
    private var roadTripIntervalWaypointIDs: Set<UUID> = []
    private(set) var etaRetrySecondsRemaining: Int?
    /// Set (and generation stopped) when the route length does not match the chosen stop mode.
    private(set) var modeSuggestion: ModeSuggestion?

    /// A regular route longer than this suggests Road Trip mode.
    private static let roadTripSuggestionTime: TimeInterval = 3_600
    /// A Road Trip route shorter than this suggests regular (bus) mode.
    private static let roadTripMinimumDistance: CLLocationDistance = 50_000
    /// Legs already fetched, so adding one waypoint only requests one new leg.
    private var legCache: [LegKey: DrivingLeg] = [:]
    private let legFetcher: ((MapWaypoint, MapWaypoint) async throws -> DrivingLeg)?
    private var hasSetDefaultStart = false
    private var avoidHighwaysForCurrentRoute = false
    private var automaticOptions: AutomaticRouteOptions?
    private let osmFeatureProvider = OSMFeatureProvider()
    private let addressResolver = AddressResolver.shared
    private let database: RouteDatabase
    @ObservationIgnored private var stopStore: StopIdentityStore?
    private var cityLinkName: (origin: GeoCoordinate, destination: GeoCoordinate, suggestion: RouteNameSuggestion)?
    // Preserve the actual taps so editing/reordering does not progressively move a stop.
    private var manualPins: [UUID: CLLocationCoordinate2D] = [:]
    private var manualRoadSnappingEnabled = false
    private var manualCalculatedRouteID: String?
    private var manualCalculatedWaypointIDs: [UUID] = []
    private struct WaypointEditState {
        let waypoints: [MapWaypoint]
        let manualPins: [UUID: CLLocationCoordinate2D]
        let hasStart: Bool
        let usesManualSnapping: Bool
        let isReverse: Bool
        let savedRoute: SavedRoute?
        let previousGeometry: SavedRouteDirection?
        let usesIntervalEstimates: Bool
    }
    private var waypointUndoStack: [WaypointEditState] = []
    var canUndoWaypointEdit: Bool { !waypointUndoStack.isEmpty }
    private(set) var protectsRouteEndpoints = false
    // A saved alignment is immutable until the waypoint order changes.
    private var fixedGeometryRouteID: String?
    private var intervalRouteID: String?
    var usesIntervalEstimates: Bool { intervalRouteID == routeTaskID }
    private(set) var isLoadedReverse = false
    private(set) var isSavingRoute = false
    private static let manualSnapDistance: CLLocationDistance = 40
    private static let minimumSnapSpacing: CLLocationDistance = 2

    private var routingRevision = 0
    private var cacheGeneration = 0
    private var calculatedSchedule: (routeID: String, start: Date)?

    private var calculatedStartETA: Date? {
        guard let calculatedSchedule, calculatedSchedule.routeID == routeTaskID else { return nil }
        return calculatedSchedule.start
    }

    init(database: RouteDatabase? = nil, legFetcher: ((MapWaypoint, MapWaypoint) async throws -> DrivingLeg)? = nil) {
        self.database = database ?? .local
        self.legFetcher = legFetcher
    }

    // MARK: - Derived values

    var waypointIDs: [UUID] { waypoints.map(\.id) }
    var stopIdentities: [UUID: Int64] {
        Dictionary(uniqueKeysWithValues: waypoints.compactMap { waypoint in
            waypoint.stopIdentityID.map { (waypoint.id, $0) }
        })
    }

    func refreshStopNames(from library: StopLibrary) {
        for index in waypoints.indices {
            guard let id = waypoints[index].stopIdentityID, let identity = library.byID[id]?.identity,
                  identity != waypoints[index].stopLink.identity else { continue }
            waypoints[index].stopLink.identity = identity
        }
    }

    var routeTaskID: String {
        "\(routingRevision):\(waypointIDs.map(\.uuidString).joined(separator: ","))"
    }

    /// Legs for the current waypoints, in order (only those already calculated).
    var legs: [DrivingLeg] {
        zip(waypoints, waypoints.dropFirst()).compactMap { pair in
            legCache[LegKey(from: pair.0.id, to: pair.1.id)]
        }
    }

    var hasCompleteRoute: Bool {
        waypoints.count >= 2 && legs.count == waypoints.count - 1 &&
            (!manualRoadSnappingEnabled || manualCalculatedRouteID == routeTaskID)
    }

    /// Validation used to decide whether the planner can offer Start Drive.
    /// The snapshot itself is still created on tap so its departure and schedule are fresh.
    var navigationSnapshotValidationError: String? {
        guard hasCompleteRoute else { return nil }
        do {
            _ = try navigationSnapshot()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var isCalculating: Bool {
        errorMessage == nil && waypoints.count >= 2 && !hasCompleteRoute
    }

    var totalDistance: CLLocationDistance { legs.reduce(0) { $0 + $1.distance } }
    private var drivingTime: TimeInterval { legs.reduce(0) { $0 + $1.travelTime } }
    var totalTravelTime: TimeInterval {
        drivingTime + intermediateDwellDuration(in: waypoints, seconds: \.plannedDwellSeconds)
    }

    var roadTripSpacingMessage: String? {
        guard hasCompleteRoute, automaticOptions?.mode == .roadTrip, let hours = automaticOptions?.tripHours,
              let range = StopPlacementService.roadTripLegTimeRange(hours: hours) else { return nil }
        let outside = legs.count { !range.contains($0.travelTime) }
        let intervals = waypoints.count { !$0.isSelected && roadTripIntervalWaypointIDs.contains($0.id) }
        var messages: [String] = []
        if outside > 0 {
            let minimum = Self.roadTripTimeLabel(range.lowerBound)
            let maximum = Self.roadTripTimeLabel(range.upperBound)
            messages.append(outside == 1 ? "One driving leg falls outside the \(minimum)–\(maximum) range."
                                         : "\(outside) driving legs fall outside the \(minimum)–\(maximum) range.")
        }
        if intervals > 0 {
            messages.append(intervals == 1 ? "No suitable mapped stop was found for one interval waypoint."
                                           : "No suitable mapped stops were found for \(intervals) interval waypoints.")
        }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private static func roadTripTimeLabel(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    /// Reuses the calculated timetable when the drive starts in its departure minute.
    func prepareDrive(in session: DriveSessionModel, liveGPS: Bool = true,
                      plannedDeparture: Date? = nil) async throws -> RouteSnapshot {
        let snapshot = try await prepareDriveSnapshot(plannedDeparture: plannedDeparture)
        try session.startDrive(snapshot: snapshot, liveGPS: liveGPS)
        return snapshot
    }

    func prepareDriveSnapshot(plannedDeparture: Date? = nil) async throws -> RouteSnapshot {
        guard hasCompleteRoute else { throw RouteSnapshotConversionError.incompleteRoute }
        if usesIntervalEstimates {
            return try navigationSnapshot(plannedDeparture: plannedDeparture ?? .now)
        }
        let startingWaypointIDs = waypointIDs
        guard !isRefreshingRoute else { throw DrivePreparationError.refreshFailed("A refresh is already in progress.") }
        let departure: Date
        if let start = calculatedStartETA, routeRefreshError == nil,
           Calendar.current.isDate(start, equalTo: plannedDeparture ?? .now, toGranularity: .minute) {
            departure = start
        } else {
            await refreshRoute()
            departure = plannedDeparture ?? calculatedStartETA ?? .now
        }
        try Task.checkCancellation()
        guard waypointIDs == startingWaypointIDs, hasCompleteRoute else {
            throw DrivePreparationError.routeChanged
        }
        if let routeRefreshError { throw DrivePreparationError.refreshFailed(routeRefreshError) }

        return try navigationSnapshot(plannedDeparture: departure)
    }

    /// The planner can change while a drive is in progress. Preserve the route that actually started.
    func draftForSavingDrive(departure: Date) -> RouteViewModel {
        let draft = RouteViewModel(database: database, legFetcher: legFetcher)
        draft.waypoints = waypoints
        draft.legCache = Dictionary(uniqueKeysWithValues: legs.map { ($0.key, $0) })
        draft.manualPins = manualPins
        draft.manualRoadSnappingEnabled = manualRoadSnappingEnabled
        if manualRoadSnappingEnabled {
            draft.manualCalculatedRouteID = draft.routeTaskID
            draft.manualCalculatedWaypointIDs = waypointIDs
        }
        draft.automaticOptions = automaticOptions
        draft.cityLinkName = cityLinkName
        draft.avoidHighwaysForCurrentRoute = avoidHighwaysForCurrentRoute
        draft.hasSetDefaultStart = hasSetDefaultStart
        draft.isLoadedReverse = isLoadedReverse
        draft.branchSource = branchSource
        draft.fixedGeometryRouteID = draft.routeTaskID
        if usesIntervalEstimates { draft.intervalRouteID = draft.routeTaskID }
        draft.calculatedSchedule = (draft.routeTaskID, departure)
        return draft
    }

    nonisolated struct DriveSaveDraft: Codable, Sendable {
        let identity: DriveIdentity
        let direction: SavedRouteDirection
        let branchSource: SavedRoute?
        let manualRoadSnapping: Bool
        let avoidsHighways: Bool
        let usesIntervalEstimates: Bool
        let isReversed: Bool
        let cityLinkName: String?
    }

    func encodeDriveSaveDraft(identity: DriveIdentity) throws -> DriveSaveDraft {
        try DriveSaveDraft(identity: identity, direction: savedDirection(), branchSource: branchSource,
                           manualRoadSnapping: manualRoadSnappingEnabled, avoidsHighways: avoidHighwaysForCurrentRoute,
                           usesIntervalEstimates: usesIntervalEstimates, isReversed: isLoadedReverse,
                           cityLinkName: cachedCityLinkName)
    }

    static func restoreDriveSaveDraft(_ draft: DriveSaveDraft, departure: Date) -> RouteViewModel {
        let planner = RouteViewModel()
        let direction = draft.direction
        planner.loadSavedRoute(SavedRoute(routeNumber: draft.identity.number, name: draft.identity.name,
            color: draft.identity.color, waypoints: direction.waypoints, polyline: direction.polyline,
            manualRoadSnapping: draft.manualRoadSnapping, drivingLegs: direction.drivingLegs,
            avoidHighways: draft.avoidsHighways, automaticOptions: direction.automaticOptions))
        planner.loadedPreset = nil
        planner.savedRoute = nil
        planner.protectsRouteEndpoints = false
        planner.saveMessage = nil
        planner.isLoadedReverse = draft.isReversed
        planner.branchSource = draft.branchSource
        if draft.usesIntervalEstimates { planner.intervalRouteID = planner.routeTaskID }
        planner.calculatedSchedule = (planner.routeTaskID, departure)
        if let name = draft.cityLinkName, let endpoints = planner.cityLinkEndpoints {
            planner.cityLinkName = (endpoints.origin, endpoints.destination, .init(name: name, rule: .cityLink, isExpress: false))
        }
        return planner
    }

    /// Converts the current calculated planner route without requesting directions again.
    /// Throws when the route is incomplete or its calculated polylines cannot form one route.
    func navigationSnapshot(plannedDeparture requestedDeparture: Date? = nil) throws -> RouteSnapshot {
        let orderedLegs = legs
        guard hasCompleteRoute, orderedLegs.count == waypoints.count - 1 else {
            throw RouteSnapshotConversionError.incompleteRoute
        }

        var vertices: [GeoCoordinate] = []
        var legEndVertexIndices: [Int] = []
        for (index, leg) in orderedLegs.enumerated() {
            guard leg.key.from == waypoints[index].id,
                  leg.key.to == waypoints[index + 1].id else {
                throw RouteSnapshotConversionError.incompleteRoute
            }
            guard leg.distance.isFinite, leg.distance >= 0,
                  leg.travelTime.isFinite, leg.travelTime >= 0 else {
                throw RouteSnapshotConversionError.invalidLegMetadata(leg: index)
            }

            let coordinates = Self.coordinates(in: leg.polyline)
            guard coordinates.count >= 2 else {
                throw RouteSnapshotConversionError.missingGeometry(leg: index)
            }
            let points = coordinates.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
            guard points.allSatisfy(\.isValidForNavigation) else {
                throw RouteSnapshotConversionError.invalidGeometry(leg: index)
            }
            let legLength = zip(points, points.dropFirst()).reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
            guard legLength.isFinite, legLength > 0 else {
                throw RouteSnapshotConversionError.invalidGeometry(leg: index)
            }

            if let previous = vertices.last {
                let gap = previous.distance(to: points[0])
                // Directions for adjacent legs should meet at the shared waypoint. A small
                // snap discrepancy is retained as a short connector; a large one is invalid.
                guard gap.isFinite else { throw RouteSnapshotConversionError.invalidMergedGeometry }
                guard gap <= 100 else {
                    throw RouteSnapshotConversionError.disconnectedLegs(afterLeg: index - 1, gap: gap)
                }
                if gap >= 0.01 { vertices.append(points[0]) }
            } else {
                vertices.append(points[0])
            }
            for point in points.dropFirst() {
                if let previous = vertices.last, previous.distance(to: point) < 0.01 { continue }
                vertices.append(point)
            }
            guard let endIndex = vertices.indices.last,
                  endIndex > (legEndVertexIndices.last ?? -1) else {
                throw RouteSnapshotConversionError.invalidGeometry(leg: index)
            }
            legEndVertexIndices.append(endIndex)
        }

        guard vertices.count >= 2 else { throw RouteSnapshotConversionError.invalidMergedGeometry }
        let geometry = RouteGeometry(vertices: vertices, legEndVertexIndices: legEndVertexIndices)
        guard geometry.totalLength.isFinite, geometry.totalLength > 0,
              legEndVertexIndices.count == orderedLegs.count else {
            throw RouteSnapshotConversionError.invalidMergedGeometry
        }

        let activeSavedWaypoints = isLoadedReverse ? savedRoute?.reverseDirection?.waypoints : savedRoute?.waypoints
        let savedWaypointByID = Dictionary((activeSavedWaypoints ?? []).map { ($0.id, $0) },
                                           uniquingKeysWith: { first, _ in first })
        // A reversed preset has valid original waypoint IDs but its original schedule no longer
        // applies. Only carry its stored ETAs forward when the current order matches the saved one.
        let isOriginalPresetOrder = activeSavedWaypoints?.map(\.id) == waypoints.map(\.id)
            && activeSavedWaypoints?.map(\.plannedDwellSeconds) == waypoints.map(\.plannedDwellSeconds)
        let departure = requestedDeparture
            ?? (isOriginalPresetOrder ? waypoints.first.flatMap { savedWaypointByID[$0.id]?.estimatedArrival } : nil)
            ?? .now

        let navigationWaypoints = waypoints.enumerated().map { index, waypoint in
            let source: Waypoint.Source
            if index == 0 { source = .origin }
            else if index == waypoints.count - 1 { source = .destination }
            else { source = waypoint.isSelected ? .manual : .generated }

            var nameValues = waypoint.names
            let fallback = index == 0 ? "Origin" : (index == waypoints.count - 1 ? "Destination" : "Stop \(index)")
            nameValues["default"] = waypoint.title ?? nameValues["default"] ?? fallback
            let name = LocalizedText(nameValues)
            let nameSource: Waypoint.NameSource
            if !waypoint.stopLink.overrides.isEmpty || waypoint.stopLink.identity?.userDefinedLanguages.isEmpty == false {
                nameSource = .user
            } else if waypoint.names.isEmpty {
                nameSource = waypoint.title == nil ? .placeholder : .user
            } else {
                nameSource = .landmark
            }
            return Waypoint(id: waypoint.id, coordinate: GeoCoordinate(waypoint.coordinate),
                            name: name, source: source, nameSource: nameSource, isLocked: waypoint.isSelected)
        }

        let routeLegs = orderedLegs.map { leg in
            RouteLeg(fromWaypointID: leg.key.from, toWaypointID: leg.key.to,
                     distance: leg.distance, expectedTravelTime: leg.travelTime,
                     fetchedAt: Date())
        }
        var stops: [StopPlan] = []
        var offset = 0.0
        for index in navigationWaypoints.indices {
            if index > 0 { offset += orderedLegs[index - 1].travelTime }
            let chainage = index == 0 ? 0 : geometry.cumulativeDistance[legEndVertexIndices[index - 1]]
            let savedArrival = requestedDeparture == nil && isOriginalPresetOrder
                ? savedWaypointByID[navigationWaypoints[index].id]?.estimatedArrival
                : nil
            let arrival = savedArrival ?? departure.addingTimeInterval(offset)
            let dwell = index > 0 && index < waypoints.count - 1 ? waypoints[index].plannedDwellSeconds : 0
            let leave = arrival.addingTimeInterval(TimeInterval(dwell))
            stops.append(StopPlan(waypointID: navigationWaypoints[index].id, index: index,
                                  chainage: chainage, baselineOffset: arrival.timeIntervalSince(departure),
                                  baselineArrival: arrival, baselineDeparture: leave))
            offset += TimeInterval(dwell)
        }

        var warnings: [RouteWarning] = []
        var previousEnd = 0.0
        for (index, endIndex) in legEndVertexIndices.enumerated() {
            let end = geometry.cumulativeDistance[endIndex]
            let mergedLegLength = end - previousEnd
            let reportedDistance = orderedLegs[index].distance
            if abs(mergedLegLength - reportedDistance) > max(25, 0.02 * reportedDistance) {
                warnings.append(.legDistanceMismatch(legIndex: index, mapKitMeters: reportedDistance,
                                                     geometryMeters: mergedLegLength))
            }
            previousEnd = end
        }

        let snapshot = RouteSnapshot(plannedDeparture: departure, waypoints: navigationWaypoints,
                                     legs: routeLegs, geometry: geometry, stops: stops, warnings: warnings)
        try snapshot.validateForDrive()
        return snapshot
    }

    /// Estimated drive time for the leg ending at the waypoint at `index`.
    func estimatedLegTime(at index: Int) -> TimeInterval? {
        guard waypoints.indices.contains(index) else { return nil }
        guard index > 0 else { return 0 }
        let key = LegKey(from: waypoints[index - 1].id, to: waypoints[index].id)
        return legCache[key]?.travelTime
    }

    /// Tentative arrival based on the currently calculated legs and the start ETA recorded when the route was calculated.
    /// Returns nil until every leg from the start through this waypoint is available.
    func estimatedArrival(at index: Int, departingAt departure: Date? = nil) -> Date? {
        guard waypoints.indices.contains(index) else { return nil }
        var elapsed: TimeInterval = 0
        if index > 0 {
            for legIndex in 1...index {
                guard let legTime = estimatedLegTime(at: legIndex) else { return nil }
                elapsed += legTime + (legIndex > 1 ? TimeInterval(waypoints[legIndex - 1].plannedDwellSeconds) : 0)
            }
        }
        return (departure ?? calculatedStartETA ?? .now).addingTimeInterval(elapsed)
    }

    func markerKind(for waypoint: MapWaypoint) -> MarkerKind {
        guard let index = waypoints.firstIndex(where: { $0.id == waypoint.id }) else {
            return .stop(0)
        }
        if index == 0 { return .start }
        if index == waypoints.count - 1 { return .end }
        return .stop(index)
    }

    /// Places a waypoint marker on its nearest calculated adjacent route segment.
    /// The tapped coordinate remains the routing/editing input; this is a display snap only.
    /// MapKit doesn't expose a general-purpose road-snapping API, so leave markers untouched
    /// when the route geometry is too far away to be a credible match.
    func displayedCoordinate(for waypoint: MapWaypoint) -> CLLocationCoordinate2D {
        let adjacentLegs = legs.filter {
            $0.key.from == waypoint.id || $0.key.to == waypoint.id
        }
        var nearest: (coordinate: CLLocationCoordinate2D, distance: CLLocationDistance)?

        for leg in adjacentLegs {
            let count = leg.polyline.pointCount
            guard count >= 2 else { continue }
            let points = leg.polyline.points()
            let tap = MKMapPoint(waypoint.coordinate)

            for index in 0..<(count - 1) {
                let start = points[index]
                let end = points[index + 1]
                let dx = end.x - start.x
                let dy = end.y - start.y
                let lengthSquared = dx * dx + dy * dy
                guard lengthSquared > 0 else { continue }

                let fraction = min(1, max(0,
                    ((tap.x - start.x) * dx + (tap.y - start.y) * dy) / lengthSquared
                ))
                let projected = MKMapPoint(x: start.x + fraction * dx, y: start.y + fraction * dy)
                let coordinate = projected.coordinate
                let distance = CLLocation(latitude: waypoint.coordinate.latitude,
                                          longitude: waypoint.coordinate.longitude)
                    .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))

                if nearest == nil || distance < nearest!.distance {
                    nearest = (coordinate, distance)
                }
            }
        }

        guard let nearest, nearest.distance <= 60 else { return waypoint.coordinate }
        return nearest.coordinate
    }

    private func sharedStops() -> StopIdentityStore? {
        if stopStore == nil, let connection = try? database.connection() {
            stopStore = StopIdentityStore(connection)
        }
        return stopStore
    }

    private func associated(_ point: MapWaypoint, mode: AutomaticStopMode, bearing: Double? = nil,
                            draft: [MapWaypoint]? = nil) -> MapWaypoint {
        if point.isSelected, point.isCanonicalStop { return point }
        var result = point
        result.stopLink.identity = nil
        guard mode == .regular else { return result }
        let coordinate = GeoCoordinate(point.coordinate)
        result.stopLink.identity = try? sharedStops()?.match(coordinate, bearing: bearing, kind: point.stopLink.kind) { id in
            (draft ?? waypoints).allSatisfy { other in
                other.id == point.id || other.stopIdentityID != id ||
                    coordinate.distance(to: GeoCoordinate(other.coordinate)) <= StopIdentityStore.radius
            }
        }
        return result
    }

    private func savedCandidates(for geometry: RouteGeometry) -> [SavedStopCandidate] {
        (try? sharedStops()?.candidates(along: geometry)) ?? []
    }

    func existingStop(at coordinate: CLLocationCoordinate2D) -> StopIdentity? {
        try? sharedStops()?.match(GeoCoordinate(coordinate))
    }

    // MARK: - Editing waypoints

    /// Seeds the route with the first live location, even if the user began adding stops
    /// before GPS permission or its first fix completed. This happens at most once per draft.
    func setDefaultStart(at coordinate: CLLocationCoordinate2D) {
        guard !hasSetDefaultStart else { return }
        hasSetDefaultStart = true
        let start = MapWaypoint(coordinate: coordinate, title: "Current Location")
        waypoints.insert(start, at: 0)
        Task { await resolveWaypointName(id: start.id, fallback: "Current Location") }
        errorMessage = nil
        saveMessage = nil
        savedRoute = nil
        isRefreshingSavedRoute = false
    }

    /// Stops may already be queued when the first GPS fix is still pending.
    func changeStart(to coordinate: CLLocationCoordinate2D, title: String?, currentLocation: Bool = false,
                     stopIdentity: StopIdentity? = nil) {
        recordWaypointEdit()
        if hasSetDefaultStart, let previous = waypoints.first {
            waypoints.removeFirst()
            manualPins.removeValue(forKey: previous.id)
            invalidateEditedRoute()
        }
        hasSetDefaultStart = false
        if currentLocation {
            setDefaultStart(at: coordinate)
            return
        }
        let start = MapWaypoint(coordinate: coordinate, title: title ?? "Selected start",
                                stopLink: StopLink(identity: stopIdentity))
        hasSetDefaultStart = true
        waypoints.insert(start, at: 0)
        Task { await resolveWaypointName(id: start.id, fallback: title ?? "Selected start",
                                         preservingTitle: title != nil) }
    }

    var draftStart: MapWaypoint? { hasSetDefaultStart ? waypoints.first : nil }

    @discardableResult
    func addWaypoint(at coordinate: CLLocationCoordinate2D, title: String? = nil,
                     snapToRoad: Bool = false, stopIdentity: StopIdentity? = nil) -> UUID {
        let id = UUID()
        let initialTitle = title ?? "Stop \(waypoints.count)"
        let point = MapWaypoint(id: id, coordinate: coordinate, title: initialTitle,
                                stopLink: StopLink(identity: stopIdentity))
        waypoints.append(associated(point, mode: automaticOptions?.mode ?? .regular))
        if snapToRoad {
            manualRoadSnappingEnabled = true
            manualPins[id] = coordinate
        }
        errorMessage = nil
        saveMessage = nil
        savedRoute = nil
        isRefreshingSavedRoute = false
        return id
    }

    /// Ordinary manual selections append in tap order. Only an explicit Add stop
    /// action inserts before the current terminus, and only Change destination replaces it.
    @discardableResult
    func selectManualWaypoint(at coordinate: CLLocationCoordinate2D, title: String?,
                              insertBeforeDestination: Bool = false,
                              replaceDestination: Bool = false, snapToRoad: Bool = true,
                              stopIdentity: StopIdentity? = nil) -> UUID {
        recordWaypointEdit()
        let previousEnd = waypoints.last.flatMap { $0.id == draftStart?.id ? nil : $0 }
        if replaceDestination, let previousEnd {
            waypoints.removeLast()
            manualPins.removeValue(forKey: previousEnd.id)
        }
        let id = addWaypoint(at: coordinate, title: title, snapToRoad: snapToRoad, stopIdentity: stopIdentity)
        if insertBeforeDestination, !replaceDestination, previousEnd != nil {
            let point = waypoints.removeLast()
            waypoints.insert(point, at: waypoints.count - 1)
        }
        if previousEnd != nil, insertBeforeDestination || replaceDestination {
            invalidateEditedRoute()
        }
        return id
    }

    /// Relocate a pin manually without changing its identity, order or assigned names.
    /// Invalidate both incident legs even though their waypoint IDs are unchanged.
    @discardableResult
    func relocateManualWaypoint(id: UUID, to coordinate: CLLocationCoordinate2D, snapToRoad: Bool = true) -> Bool {
        guard !isSavingRoute, !isRefreshingRoute,
              let index = waypoints.firstIndex(where: { $0.id == id }) else { return false }
        let target = GeoCoordinate(coordinate)
        guard target.isValidForNavigation,
              !waypoints.contains(where: {
                  $0.id != id && target.distance(to: GeoCoordinate($0.coordinate)) < Self.minimumSnapSpacing
              }) else { return false }
        let waypoint = waypoints[index]
        let originalPin = manualPins[id] ?? waypoint.coordinate
        guard target.distance(to: GeoCoordinate(originalPin)) >= 0.5 else { return false }

        recordWaypointEdit()
        // Retain raw input coordinates for all existing stops if this is the
        // first manual correction, so the snapping pass has stable inputs.
        if snapToRoad && !manualRoadSnappingEnabled {
            manualPins = Dictionary(uniqueKeysWithValues: waypoints.map { ($0.id, $0.coordinate) })
            manualRoadSnappingEnabled = true
        }
        if manualRoadSnappingEnabled { manualPins[id] = coordinate }
        var moved = waypoint.at(coordinate, selected: true)
        moved.stopLink.kind = nil
        waypoints[index] = associated(moved, mode: automaticOptions?.mode ?? .regular)
        legCache = legCache.filter { $0.key.from != id && $0.key.to != id }
        // The prefix algorithm identifies changes by ID. Truncate its
        // reusable prefix at the changed coordinate as well.
        if let changed = manualCalculatedWaypointIDs.firstIndex(of: id) {
            manualCalculatedWaypointIDs = Array(manualCalculatedWaypointIDs.prefix(changed))
        }
        manualCalculatedRouteID = nil
        invalidateEditedRoute()
        return true
    }

    func resolveWaypointName(id: UUID, fallback: String, preservingTitle: Bool = false) async {
        guard let initial = waypoints.first(where: { $0.id == id }) else { return }
        let matched = associated(initial, mode: automaticOptions?.mode ?? .regular)
        if matched.isCanonicalStop || matched.stopLink.identity?.names.isEmpty == false {
            if let index = waypoints.firstIndex(where: { $0.id == id }) { waypoints[index] = matched }
            return
        }
        guard !initial.stopLink.overrides.contains("default") else { return }
        let initialTitle = initial.title
        let requestedCoordinate = manualPins[id] ?? initial.coordinate
        let resolved = await suggestedStopNames(at: requestedCoordinate,
                                                preservingTitle: preservingTitle ? initialTitle : nil,
                                                checksIdentity: false)
        guard !Task.isCancelled, let index = waypoints.firstIndex(where: { $0.id == id }),
              waypoints[index].title == initialTitle, waypoints[index].names == initial.names else { return }
        let current = waypoints[index]
        let currentPin = manualPins[id] ?? current.coordinate
        guard currentPin.latitude == requestedCoordinate.latitude,
              currentPin.longitude == requestedCoordinate.longitude else { return }
        var names = resolved?.names ?? [:]
        for key in current.stopLink.overrides { names[key] = current.originalNames[key] }
        let named = MapWaypoint(id: id, coordinate: current.coordinate, title: resolved?.title ?? fallback,
                                names: names, plannedDwellSeconds: current.plannedDwellSeconds,
                                managedWaypointID: current.managedWaypointID, isSelected: current.isSelected,
                                stopLink: current.stopLink)
        waypoints[index] = associated(named, mode: automaticOptions?.mode ?? .regular)
    }

    /// Used by manual map pins and Regular automatic endpoints.
    /// OSM features keep their priority; reverse geocoding uses street-first naming.
    func suggestedStopName(at coordinate: CLLocationCoordinate2D,
                           reverseGeocodingOrder: ReverseGeocodingOrder = .streetFirst) async -> String? {
        await suggestedStopNames(at: coordinate, reverseGeocodingOrder: reverseGeocodingOrder)?.title
    }

    func suggestedStopNames(at coordinate: CLLocationCoordinate2D,
                            reverseGeocodingOrder: ReverseGeocodingOrder = .streetFirst,
                            preservingTitle: String? = nil,
                            usesRegularOSMFeatures: Bool = true, checksIdentity: Bool = true) async -> MultilingualStopName? {
        if checksIdentity, automaticOptions?.mode != .roadTrip, reverseGeocodingOrder == .streetFirst,
           let identity = try? sharedStops()?.match(GeoCoordinate(coordinate)),
           let label = MultilingualStopName(names: identity.names) { return label }
        // Address search can select a specific POI. Never attach names from a different
        // nearby feature simply because the coordinates are close.
        func accepted(_ label: MultilingualStopName?) -> MultilingualStopName? {
            guard let label else { return nil }
            guard let preservingTitle else { return label }
            let normalized = preservingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard label.names.values.contains(where: {
                $0.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }) else { return nil }
            return MultilingualStopName(names: label.names, defaultTitle: preservingTitle)
        }
        if usesRegularOSMFeatures {
            let osm = try? await ScreenAwake.during {
                try await osmFeatureProvider.stopNames(near: GeoCoordinate(coordinate))
            }
            if let label = accepted(osm) { return label }
        }
        guard !Task.isCancelled else { return nil }
        let address = await addressResolver.addresses(at: coordinate, order: reverseGeocodingOrder)
        return accepted(address) ?? MultilingualStopName(names: [:], defaultTitle: preservingTitle)
    }

    private var cityLinkEndpoints: (origin: GeoCoordinate, destination: GeoCoordinate)? {
        guard hasCompleteRoute, let first = waypoints.first, let last = waypoints.last,
              automaticOptions?.mode == .roadTrip || (automaticOptions == nil && manualRoadSnappingEnabled && drivingTime > 3_600)
        else { return nil }
        return (GeoCoordinate(first.coordinate), GeoCoordinate(last.coordinate))
    }

    var cachedCityLinkName: String? {
        guard let endpoints = cityLinkEndpoints, let cityLinkName,
              endpoints.origin == cityLinkName.origin, endpoints.destination == cityLinkName.destination else { return nil }
        return cityLinkName.suggestion.name
    }

    func suggestedCityLinkName() async -> RouteNameSuggestion? {
        guard !Task.isCancelled, let endpoints = cityLinkEndpoints else { return nil }
        if let cityLinkName, endpoints.origin == cityLinkName.origin, endpoints.destination == cityLinkName.destination {
            return cityLinkName.suggestion
        }
        guard let origin = await addressResolver.placeInfo(at: endpoints.origin.clCoordinate)?.locality,
              !Task.isCancelled,
              let destination = await addressResolver.placeInfo(at: endpoints.destination.clCoordinate)?.locality,
              !Task.isCancelled,
              let suggestion = RouteNamer.cityLink(originCity: origin, destinationCity: destination),
              let current = cityLinkEndpoints, current.origin == endpoints.origin, current.destination == endpoints.destination
        else { return nil }
        cityLinkName = (endpoints.origin, endpoints.destination, suggestion)
        return suggestion
    }

    /// Suggests a route name from its endpoint cities, dominant roads, neighbourhood or stops.
    func suggestedRouteName(showsProgress: Bool = true) async -> RouteNameSuggestion? {
        if let cityLink = await suggestedCityLinkName() { return cityLink }
        guard !Task.isCancelled else { return nil }
        guard let geometry = currentRouteGeometry() else { return nil }
        let previousMessage = saveMessage
        defer {
            if showsProgress && !Task.isCancelled { saveMessage = previousMessage }
        }
        var road: (name: String, rule: RouteNameRule)?
        var highwayFraction = 0.0
        do {
            if showsProgress { saveMessage = "Looking up road names…" }
            let osm = try await ScreenAwake.during {
                try await osmFeatureProvider.features(for: geometry)
            }
            highwayFraction = StopPlacementService.highwayFraction(geometry: geometry, highwayWays: osm.highwayWays)
            road = RouteNamer.roadName(from: RouteNamer.roadCoverage(geometry: geometry, roads: osm.roads))
        } catch {
            if Task.isCancelled { return nil }
        }
        guard !Task.isCancelled else { return nil }
        var neighbourhood: String?
        if road == nil { neighbourhood = await dominantNeighbourhood(showsProgress: showsProgress) }
        guard !Task.isCancelled else { return nil }
        var originName = waypoints.first?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var destinationName = waypoints.last?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if originName == "Origin" { originName = nil }
        if destinationName == "Destination" { destinationName = nil }
        return RouteNamer.finalize(road: road, neighbourhood: neighbourhood,
                                   originName: originName, destinationName: destinationName,
                                   highwayFraction: highwayFraction)
    }

    private func dominantNeighbourhood(showsProgress: Bool) async -> String? {
        var tally = NeighbourhoodTally(totalStops: waypoints.count)
        for (index, waypoint) in waypoints.enumerated() {
            if tally.isDecided { break }
            if showsProgress { saveMessage = "Checking neighbourhoods (\(index + 1) of \(waypoints.count))…" }
            tally.add(await addressResolver.neighbourhood(at: waypoint.coordinate))
            guard !Task.isCancelled else { return nil }
        }
        return tally.routeName
    }

    private func currentRouteGeometry() -> RouteGeometry? {
        var vertices: [GeoCoordinate] = []
        for leg in legs {
            for coordinate in Self.coordinates(in: leg.polyline) {
                let point = GeoCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
                if let last = vertices.last, last.distance(to: point) < 1 { continue }
                vertices.append(point)
            }
        }
        guard vertices.count >= 2 else { return nil }
        let geometry = RouteGeometry(vertices: vertices, legEndVertexIndices: [])
        return geometry.totalLength > 0 ? geometry : nil
    }

    private func reverseGeocodedAddress(at coordinate: CLLocationCoordinate2D,
                                       order: ReverseGeocodingOrder) async -> String? {
        await addressResolver.address(at: coordinate, order: order)
    }

    /// Change the display title without discarding any existing localized overrides.
    func renameWaypoint(id: UUID, title: String) {
        updateWaypointNames(id: id, title: title, overrides: [:])
    }

    /// Empty override values remove only that language. The default title remains
    /// available as a fallback; untouched languages, identity and geometry are preserved.
    func updateWaypointNames(id: UUID, title: String, overrides: [String: String],
                             plannedDwellSeconds: Int? = nil, managedWaypointID: UUID? = nil) {
        guard let index = waypoints.firstIndex(where: { $0.id == id }) else { return }
        let waypoint = waypoints[index]
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = waypoint.title ?? "Stop \(index)"
        let displayTitle = trimmed.isEmpty ? fallback : trimmed
        var link = waypoint.stopLink
        var names = waypoint.originalNames
        if displayTitle != waypoint.title {
            link.overrides.insert("default")
            names[StreetNameNormalizer.featureTag] = nil
            names[StreetNameNormalizer.intersectionTag] = nil
        }
        for (language, value) in overrides {
            let key = language.lowercased()
            guard key != "default", !key.isEmpty else { continue }
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned != (waypoint.names[key] ?? "") else { continue }
            if cleaned.isEmpty { link.overrides.remove(key) }
            else { link.overrides.insert(key) }
            names[key] = cleaned.isEmpty ? nil : cleaned
        }
        let rawTitle = displayTitle == waypoint.title ? waypoint.originalTitle : displayTitle
        if link.overrides.contains("default") { names["default"] = rawTitle }
        let dwell = max(0, plannedDwellSeconds ?? waypoint.plannedDwellSeconds)
        let sharedID = managedWaypointID ?? waypoint.managedWaypointID
        guard displayTitle != waypoint.title || names != waypoint.originalNames || dwell != waypoint.plannedDwellSeconds ||
                sharedID != waypoint.managedWaypointID else { return }
        recordWaypointEdit()
        if savedRoute != nil || loadedPreset != nil {
            savedRoute = nil
            saveMessage = nil
        }
        waypoints[index] = MapWaypoint(id: waypoint.id, coordinate: waypoint.coordinate,
                                        title: rawTitle, names: names, plannedDwellSeconds: dwell, managedWaypointID: sharedID,
                                        isSelected: waypoint.isSelected, stopLink: link)
    }

    func moveWaypoints(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, source.allSatisfy({ waypoints.indices.contains($0) }) else { return }
        if protectsRouteEndpoints {
            guard source.allSatisfy({ $0 > 0 && $0 < waypoints.count - 1 }),
                  destination > 0, destination < waypoints.count else { return }
        }
        var reordered = waypoints
        let moving = source.map { reordered[$0] }
        for index in source.sorted(by: >) {
            reordered.remove(at: index)
        }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        reordered.insert(contentsOf: moving, at: min(max(adjustedDestination, 0), reordered.count))
        guard reordered.map(\.id) != waypointIDs else { return }
        recordWaypointEdit()
        waypoints = reordered
        invalidateEditedRoute()
    }

    func removeWaypoints(at offsets: IndexSet) {
        let validOffsets = offsets.filter {
            waypoints.indices.contains($0) &&
                (!protectsRouteEndpoints || ($0 > 0 && $0 < waypoints.count - 1))
        }
        guard !validOffsets.isEmpty else { return }
        recordWaypointEdit()
        if validOffsets.contains(0) { hasSetDefaultStart = false }
        let removedIDs = Set(validOffsets.map { waypoints[$0].id })
        for id in removedIDs { manualPins.removeValue(forKey: id) }
        for offset in validOffsets.sorted(by: >) {
            waypoints.remove(at: offset)
        }
        legCache = legCache.filter { !removedIDs.contains($0.key.from) && !removedIDs.contains($0.key.to) }
        invalidateEditedRoute()
    }

    /// Add a stop before the terminus, or replace the terminus without deleting the origin.
    /// The original preset is not written until an explicit save.
    @discardableResult
    func editLoadedPreset(at coordinate: CLLocationCoordinate2D, title: String?,
                          replacingDestination: Bool, stopIdentity: StopIdentity? = nil) -> UUID? {
        guard loadedPreset != nil || branchSource != nil, waypoints.count >= 2 else { return nil }
        recordWaypointEdit()
        let id = UUID()
        let index = waypoints.count - 1
        let pin = MapWaypoint(id: id, coordinate: coordinate,
                              title: title ?? (replacingDestination ? "Destination" : "Stop \(index)"),
                              stopLink: StopLink(identity: stopIdentity))
        let point = associated(pin, mode: automaticOptions?.mode ?? .regular)
        if replacingDestination {
            manualPins.removeValue(forKey: waypoints[index].id)
            waypoints[index] = point
        } else {
            waypoints.insert(point, at: index)
        }
        if manualRoadSnappingEnabled { manualPins[id] = coordinate }
        invalidateEditedRoute()
        return id
    }

    func beginEditingRoute() {
        protectsRouteEndpoints = true
    }

    func endEditingRoute() {
        protectsRouteEndpoints = false
    }

    /// Build in a separate draft so failed or cancelled recalculations leave the editor usable.
    @discardableResult
    func recalculateEditedRoute() async -> Bool {
        guard protectsRouteEndpoints, let start = waypoints.first, let end = waypoints.last,
              waypoints.count >= 2, !isSavingRoute, !isRefreshingRoute, !isCalculating else { return false }

        let revision = routeTaskID
        let previousMessage = saveMessage
        let worker = RouteViewModel(database: database, legFetcher: legFetcher)
        let via = waypoints.dropFirst().dropLast().filter { $0.isSelected || $0.plannedDwellSeconds > 0 }
        isRefreshingRoute = true
        routeRefreshError = nil
        saveMessage = "Recalculating route and stops…"
        defer {
            if routeTaskID == revision {
                isRefreshingRoute = false
                if Task.isCancelled { saveMessage = previousMessage }
            }
        }

        if let options = automaticOptions, !manualRoadSnappingEnabled, via.count <= Self.maximumAutomaticWaypoints {
            let result = await worker.generateAutomaticRoute(from: start, through: via, to: end,
                stopInterval: options.stopInterval, expressMode: !avoidHighwaysForCurrentRoute,
                stopMode: options.mode, tripHours: options.tripHours, skipModePrompt: true, keepsSelectedNames: true)
            guard !Task.isCancelled, revision == routeTaskID else { return false }
            guard result != nil else {
                saveMessage = "Could not recalculate the route: \(worker.errorMessage ?? "Stop placement did not finish.")"
                return false
            }
        } else {
            // Manual and legacy routes use their existing stops. Also retain every stop in an
            // automatic route that has too many edited waypoints for the automatic builder.
            worker.applyGeneratedWaypoints(waypoints, expressMode: !avoidHighwaysForCurrentRoute)
            worker.manualRoadSnappingEnabled = manualRoadSnappingEnabled
            worker.manualPins = manualPins
        }
        await worker.updateRoute()
        guard !Task.isCancelled, revision == routeTaskID else { return false }
        if let error = worker.errorMessage ?? worker.navigationSnapshotValidationError {
            saveMessage = "Could not recalculate the route: \(error)"
            return false
        }
        guard worker.hasCompleteRoute else {
            saveMessage = "Could not recalculate the route: Driving directions are incomplete."
            return false
        }

        recordWaypointEdit(retainingGeometry: true)
        // A pending name lookup may have finished while directions were being fetched.
        let oldPoints = Dictionary(uniqueKeysWithValues: waypoints.map { ($0.id, $0) })
        let renamed = waypoints.filter { !$0.isSelected && !$0.stopLink.overrides.isEmpty }
        waypoints = worker.waypoints.map { point in
            if let old = oldPoints[point.id] {
                return associated(old.at(point.coordinate), mode: automaticOptions?.mode ?? .regular)
            }
            guard automaticOptions?.mode == .regular, let id = point.stopIdentityID,
                  let old = renamed.first(where: { $0.stopIdentityID == id && GeoCoordinate($0.coordinate)
                      .distance(to: GeoCoordinate(point.coordinate)) < 1 }) else { return point }
            var link = point.stopLink
            link.overrides = old.stopLink.overrides
            return MapWaypoint(id: point.id, coordinate: point.coordinate, title: old.originalTitle,
                               names: old.originalNames, plannedDwellSeconds: point.plannedDwellSeconds,
                               managedWaypointID: point.managedWaypointID, isSelected: point.isSelected, stopLink: link)
        }
        manualPins = worker.manualPins
        invalidateEditedRoute()
        legCache = worker.legCache
        roadTripIntervalWaypointIDs = worker.roadTripIntervalWaypointIDs
        if manualRoadSnappingEnabled {
            manualCalculatedRouteID = routeTaskID
            manualCalculatedWaypointIDs = waypointIDs
        }
        calculatedSchedule = (routeTaskID, .now)
        saveMessage = "Route and stops recalculated." + worker.osmCoverageNote
        return true
    }

    func reverseEditedRoute() async {
        guard protectsRouteEndpoints, waypoints.count >= 2, !isSavingRoute, !isRefreshingRoute else { return }
        if let savedRoute, isLoadedReverse || savedRoute.reverseDirection != nil {
            loadSavedRoute(savedRoute, reversed: !isLoadedReverse)
            return
        }

        let revision = routeTaskID
        let options = automaticOptions
        isRefreshingRoute = true
        routeRefreshError = nil
        saveMessage = "Calculating the route in the opposite direction…"
        defer { if revision == routeTaskID { isRefreshingRoute = false } }
        do {
            let reverse = try await buildReverseDirection(from: waypoints, automaticOptions: options)
            guard !Task.isCancelled, revision == routeTaskID else { return }
            recordWaypointEdit()
            waypoints = reverse.waypoints.map(\.mapWaypoint)
            let retained = Set(waypointIDs)
            manualPins = manualPins.filter { retained.contains($0.key) }
            isLoadedReverse.toggle()
            invalidateEditedRoute()
            _ = restoreSavedGeometry(reverse)
            calculatedSchedule = (routeTaskID, .now)
            saveMessage = "Opposite direction calculated."
        } catch {
            guard !Task.isCancelled, revision == routeTaskID else { return }
            saveMessage = "Could not calculate the opposite direction: \(error.localizedDescription)"
        }
    }

    /// Restore the previous waypoint arrangement and the inputs used to calculate it.
    func undoWaypointEdit() {
        guard let previous = waypointUndoStack.popLast() else { return }
        let currentByID = Dictionary(uniqueKeysWithValues: waypoints.map { ($0.id, $0) })
        let unchangedIDs = Set(previous.waypoints.compactMap { waypoint -> UUID? in
            guard let current = currentByID[waypoint.id],
                  GeoCoordinate(current.coordinate) == GeoCoordinate(waypoint.coordinate),
                  GeoCoordinate(manualPins[waypoint.id] ?? current.coordinate) ==
                    GeoCoordinate(previous.manualPins[waypoint.id] ?? waypoint.coordinate) else { return nil }
            return waypoint.id
        })
        let keepsGeometry = previous.usesManualSnapping == manualRoadSnappingEnabled &&
            unchangedIDs.count == waypoints.count && previous.waypoints.map(\.id) == waypointIDs

        waypoints = previous.waypoints
        manualPins = previous.manualPins
        hasSetDefaultStart = previous.hasStart
        manualRoadSnappingEnabled = previous.usesManualSnapping
        isLoadedReverse = previous.isReverse
        if !keepsGeometry || previous.previousGeometry != nil {
            manualCalculatedRouteID = nil
            manualCalculatedWaypointIDs = Array(manualCalculatedWaypointIDs.prefix(while: unchangedIDs.contains))
            legCache = legCache.filter { unchangedIDs.contains($0.key.from) && unchangedIDs.contains($0.key.to) }
            invalidateEditedRoute()
        }
        savedRoute = previous.savedRoute
        if let geometry = previous.previousGeometry {
            if restoreSavedGeometry(geometry) {
                calculatedSchedule = (routeTaskID, .now)
                if previous.usesIntervalEstimates { intervalRouteID = routeTaskID }
            }
        } else if !keepsGeometry, let savedRoute,
           let direction = isLoadedReverse ? savedRoute.reverseDirection : savedRoute.forwardDirection {
            _ = restoreSavedGeometry(direction)
        }
    }

    private func recordWaypointEdit(retainingGeometry: Bool = false) {
        waypointUndoStack.append(WaypointEditState(waypoints: waypoints,
                                                   manualPins: manualPins,
                                                   hasStart: hasSetDefaultStart,
                                                   usesManualSnapping: manualRoadSnappingEnabled,
                                                   isReverse: isLoadedReverse,
                                                   savedRoute: savedRoute,
                                                   previousGeometry: retainingGeometry ? try? savedDirection() : nil,
                                                   usesIntervalEstimates: usesIntervalEstimates))
        let limit = StopPlacementService.maximumStops + 1
        if waypointUndoStack.count > limit {
            waypointUndoStack.removeFirst(waypointUndoStack.count - limit)
        }
    }

    /// Insert a manually selected stop into the closest existing driving leg.
    /// Keep the generated waypoint order and coordinates, including both endpoints.
    /// Only the split leg is invalidated; the two replacement legs use the
    /// current routing preferences without enabling whole-route manual snapping.
    @discardableResult
    func insertGeneratedRouteStop(at coordinate: CLLocationCoordinate2D, title: String?,
                                  stopIdentity: StopIdentity? = nil) -> UUID? {
        guard hasCompleteRoute, !manualRoadSnappingEnabled, !isSavingRoute else { return nil }
        let tap = GeoCoordinate(coordinate)
        guard tap.isValidForNavigation else { return nil }
        guard !waypoints.contains(where: {
            tap.distance(to: GeoCoordinate($0.coordinate)) < Self.minimumSnapSpacing
        }) else {
            saveMessage = "A stop already exists at this location."
            return nil
        }

        let mapTap = MKMapPoint(coordinate)
        var nearest: (index: Int, distance: CLLocationDistance)?
        for (index, leg) in legs.enumerated() {
            let points = leg.polyline.points()
            guard leg.polyline.pointCount >= 2 else { continue }
            for segment in 0..<(leg.polyline.pointCount - 1) {
                let a = points[segment]
                let b = points[segment + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let lengthSquared = dx * dx + dy * dy
                guard lengthSquared > 0 else { continue }
                let fraction = min(1, max(0,
                    ((mapTap.x - a.x) * dx + (mapTap.y - a.y) * dy) / lengthSquared
                ))
                let projection = MKMapPoint(x: a.x + fraction * dx, y: a.y + fraction * dy)
                let distance = tap.distance(to: GeoCoordinate(projection.coordinate))
                if nearest == nil || distance < nearest!.distance {
                    nearest = (index, distance)
                }
            }
        }
        guard let nearest else { return nil }
        recordWaypointEdit()
        let index = nearest.index + 1
        let point = MapWaypoint(coordinate: coordinate, title: title ?? "Stop \(index)",
                                stopLink: StopLink(identity: stopIdentity))
        waypoints.insert(associated(point, mode: automaticOptions?.mode ?? .regular), at: index)
        invalidateEditedRoute()
        return point.id
    }

    private func invalidateEditedRoute() {
        routingRevision += 1
        cacheGeneration += 1
        fixedGeometryRouteID = nil
        calculatedSchedule = nil
        let currentKeys = Set(zip(waypoints, waypoints.dropFirst()).map {
            LegKey(from: $0.0.id, to: $0.1.id)
        })
        legCache = legCache.filter { currentKeys.contains($0.key) }
        errorMessage = nil
        saveMessage = nil
        routeRefreshError = nil
        etaRetrySecondsRemaining = nil
        savedRoute = nil
        isRefreshingSavedRoute = false
        isRefreshingRoute = false
    }

    static let maximumAutomaticWaypoints = 48

    struct AutomaticSection {
        let start: MapWaypoint
        let end: MapWaypoint
        let leg: DrivingLeg
        let geometry: RouteGeometry
    }

    /// Uses the chosen waypoints as section boundaries. Stop placement applies independently inside each section.
    func generateAutomaticRoute(from origin: MapWaypoint, through via: [MapWaypoint], to destination: MapWaypoint,
                                stopInterval: CLLocationDistance, expressMode: Bool, stopMode: AutomaticStopMode,
                                tripHours: Double, skipModePrompt: Bool, keepsSelectedNames: Bool = false,
                                onRoadTripBaseline: ((RoadTripRefinement) -> Void)? = nil,
                                onIntervalRoute: ((RouteViewModel) -> Void)? = nil) async -> CLLocationDistance? {
        guard stopInterval.isFinite, stopInterval > 0 else {
            errorMessage = "Choose a stop interval greater than zero."
            return nil
        }
        guard via.count <= Self.maximumAutomaticWaypoints else {
            errorMessage = "Choose up to \(Self.maximumAutomaticWaypoints) waypoints between Start and End."
            return nil
        }
        var anchors: [MapWaypoint] = []
        for point in [origin] + via + [destination] {
            anchors.append(associated(point, mode: stopMode, draft: anchors))
        }
        guard Set(anchors.map(\.id)).count == anchors.count,
              zip(anchors, anchors.dropFirst()).allSatisfy({
                  GeoCoordinate($0.coordinate).distance(to: GeoCoordinate($1.coordinate)) >= Self.minimumSnapSpacing
              }) else {
            errorMessage = "Move any consecutive waypoints that are at the same location."
            return nil
        }

        errorMessage = nil
        modeSuggestion = nil
        saveMessage = "Finding a driving route through the selected waypoints…"
        applyGeneratedWaypoints(anchors, expressMode: expressMode)
        automaticOptions = AutomaticRouteOptions(mode: stopMode, stopInterval: stopInterval, tripHours: tripHours)
        await updateRoute(estimatesGenerationTime: true)
        guard !Task.isCancelled, hasCompleteRoute else { return nil }

        let sections = zip(zip(anchors, anchors.dropFirst()), legs).map { pair, leg in
            AutomaticSection(start: pair.0, end: pair.1, leg: leg,
                             geometry: RouteGeometry(vertices: Self.coordinates(in: leg.polyline).map(GeoCoordinate.init),
                                                     legEndVertexIndices: []))
        }
        guard sections.allSatisfy({ $0.geometry.totalLength.isFinite && $0.geometry.totalLength > 0 }) else {
            errorMessage = "Apple Maps could not find a driving route between consecutive waypoints."
            return nil
        }

        let travelTime = legs.reduce(0) { $0 + $1.travelTime }
        if !skipModePrompt {
            if stopMode == .regular, travelTime > Self.roadTripSuggestionTime {
                modeSuggestion = ModeSuggestion(suggested: .roadTrip, distance: totalDistance, travelTime: travelTime)
            } else if stopMode == .roadTrip, totalDistance < Self.roadTripMinimumDistance {
                modeSuggestion = ModeSuggestion(suggested: .regular, distance: totalDistance, travelTime: travelTime)
            }
            if modeSuggestion != nil { return nil }
        }

        let maximumIntermediate = stopMode == .regular && via.isEmpty
            ? StopPlacementService.maximumStops - 2 : Self.maximumAutomaticWaypoints
        let generatedLimit = maximumIntermediate - via.count
        if stopMode == .roadTrip, generatedLimit > 0, sections.contains(where: {
            StopPlacementService.isTripCertainlyTooLong(expectedTravelTime: $0.leg.travelTime, hours: tripHours)
        }) {
            errorMessage = Self.tripTooLongMessage(hours: tripHours)
            return nil
        }

        if stopMode == .roadTrip, generatedLimit > 0, let bounds = StopPlacementService.roadTripLegTimeRange(hours: tripHours),
           sections.contains(where: { $0.leg.travelTime > bounds.upperBound }),
           let onRoadTripBaseline, let baseline = try? savedDirection(includesOverview: false) {
            onRoadTripBaseline(RoadTripRefinement(baseline: baseline, expressMode: expressMode))
        }

        if let onIntervalRoute {
            let preview = RouteViewModel(database: database)
            preview.installIntervalRoute(sections: sections, stopInterval: stopInterval, stopMode: stopMode,
                                         tripHours: tripHours, generatedLimit: generatedLimit, expressMode: expressMode)
            if preview.hasCompleteRoute, preview.navigationSnapshotValidationError == nil { onIntervalRoute(preview) }
        }

        guard let placement = await placeAutomaticStops(in: sections, interval: stopInterval, mode: stopMode,
                                                        hours: tripHours, expressMode: expressMode,
                                                        generatedLimit: generatedLimit) else { return nil }
        let selected = Self.limitGeneratedStops(placement.stops, to: generatedLimit)
        guard await installAutomaticStops(selected, in: sections, mode: stopMode, expressMode: expressMode,
                                          keepsSelectedNames: keepsSelectedNames) else { return nil }
        if stopMode == .roadTrip {
            await updateRoute(estimatesGenerationTime: true)
            await repairRoadTripSpacing(hours: tripHours)
        }

        let stopCount = waypoints.count - anchors.count
        var message = via.isEmpty ? "Generated \(stopCount) stops."
            : "Route includes \(via.count) selected waypoints and \(stopCount) generated stops."
        if selected != placement.stops {
            message += " Used the available stop slots while keeping every selected waypoint."
        } else if stopMode == .regular, placement.effectiveInterval > stopInterval * 1.01 {
            message += " Minimum spacing adjusted to \(Self.formatDistance(placement.effectiveInterval)) to fit the stop limit."
        }
        saveMessage = message + osmCoverageNote
        return placement.effectiveInterval
    }

    private func placeAutomaticStops(in sections: [AutomaticSection], interval: Double, mode: AutomaticStopMode,
                                     hours: Double, expressMode: Bool, generatedLimit: Int) async
        -> (stops: [[PlacedStop]], effectiveInterval: Double)? {
        guard generatedLimit > 0 else { return (sections.map { _ in [] }, interval) }

        // Import the Regular corridor once. Section-specific lookups still project features onto their own route.
        if mode == .regular {
            let relevantSections = sections.filter { $0.geometry.totalLength >= 2 * interval }
            if !relevantSections.isEmpty {
                let corridor = RouteGeometry(vertices: sections.flatMap(\.geometry.vertices), legEndVertexIndices: [])
                saveMessage = "Loading nearby OpenStreetMap data…"
                _ = await loadRouteOSM { progress in
                    try await osmFeatureProvider.cacheCorridor(for: corridor, progress: progress)
                }
            }
        }

        var placed: [[PlacedStop]] = []
        var effectiveInterval = interval
        var unavailableSections = 0
        var availableSections = 0
        for (index, section) in sections.enumerated() {
            guard !Task.isCancelled else { return nil }
            let geometry = section.geometry
            let travelTime = section.leg.travelTime
            let canPlaceStop = mode == .regular ? geometry.totalLength >= 2 * interval
                : travelTime > (StopPlacementService.roadTripLegTimeRange(hours: hours)?.upperBound ?? .infinity)
            guard canPlaceStop else {
                placed.append([])
                continue
            }
            saveMessage = sections.count == 1 ? "Finding places for stops…"
                : "Finding stops for section \(index + 1) of \(sections.count)…"
            let result: StopPlacementResult
            if mode == .regular {
                let osm = await loadRouteOSM { progress in
                    try await osmFeatureProvider.features(for: geometry, progress: progress)
                }
                guard !Task.isCancelled else { return nil }
                if osm == nil { unavailableSections += 1 }
                else { availableSections += 1 }
                hasReducedOSMCoverage = hasReducedOSMCoverage || osm?.degradedRanges.isEmpty == false
                result = StopPlacementService.generate(geometry: geometry, interval: interval,
                    features: osm?.features ?? [], highwayWays: osm?.highwayWays ?? [],
                    expressMode: expressMode, addressFallback: osm == nil, savedStops: savedCandidates(for: geometry))
            } else {
                let placement = try? await mapKitRoadTripPlan(in: section, hours: hours)
                guard !Task.isCancelled else { return nil }
                guard case .success(let plan) = placement else {
                    errorMessage = Self.tripTooLongMessage(hours: hours)
                    return nil
                }
                result = plan
            }
            if sections.count == 1 { effectiveInterval = result.effectiveInterval }
            placed.append(Array(result.stops.dropFirst().dropLast()))
        }
        usesAddressFallback = unavailableSections > 0 && availableSections == 0
        hasReducedOSMCoverage = hasReducedOSMCoverage || (unavailableSections > 0 && availableSections > 0)
        return (placed, effectiveInterval)
    }

    private func mapKitRoadTripPlan(in section: AutomaticSection, hours: Double, excluding previousStop: GeoCoordinate? = nil) async throws
        -> Result<StopPlacementResult, StopPlacementService.TripPlanError> {
        let search = RoadTripMapKitSearch()
        return try await StopPlacementService.planRoadTrip(geometry: section.geometry,
                                                           expectedTravelTime: section.leg.travelTime, hours: hours) { range in
            let features = try await search.features(along: section.geometry, in: range)
            guard let previousStop else { return features }
            return features.filter { $0.coordinate.distance(to: previousStop) > 20 }
        }
    }

    /// Recheck the actual ETAs. Split a long leg or move/remove an automatically placed stop causing a short leg.
    /// Keep the original route wherever the replacement cannot meet both time bounds.
    private func repairRoadTripSpacing(hours: Double) async {
        guard hasCompleteRoute, let range = StopPlacementService.roadTripLegTimeRange(hours: hours) else { return }
        let revision = routeTaskID
        var points = waypoints
        var routed = legs
        var intervalIDs = roadTripIntervalWaypointIDs
        var index = 0
        while index < routed.count {
            guard !Task.isCancelled, revision == routeTaskID else { return }
            let travelTime = routed[index].travelTime
            var start = index
            var end = index + 1
            index += 1
            if range.contains(travelTime) { continue }

            if travelTime < range.lowerBound {
                if end < points.count - 1, !points[end].isSelected, points[end].plannedDwellSeconds == 0 {
                    end += 1
                } else if start > 0, !points[start].isSelected, points[start].plannedDwellSeconds == 0 {
                    start -= 1
                } else { continue }
            }

            do {
                let from = points[start], to = points[end]
                let removed = points[(start + 1)..<end]
                let direct = removed.isEmpty ? routed[start] : try await fetchLeg(from: from, to: to)
                guard direct.travelTime >= range.lowerBound else { continue }
                let geometry = RouteGeometry(vertices: Self.coordinates(in: direct.polyline).map(GeoCoordinate.init),
                                             legEndVertexIndices: [])
                let section = AutomaticSection(start: from, end: to, leg: direct, geometry: geometry)
                let excluded = removed.first.map { GeoCoordinate($0.coordinate) }
                let plan = try await mapKitRoadTripPlan(in: section, hours: hours, excluding: excluded).get()
                let stops = Array(plan.stops.dropFirst().dropLast())
                guard points.count - removed.count + stops.count <= Self.maximumAutomaticWaypoints + 2,
                      let replacement = await makeWaypoints(in: [section], intermediateStops: [stops], mode: .roadTrip,
                                                            keepsSelectedNames: true) else { continue }

                var replacementLegs: [DrivingLeg] = []
                if stops.isEmpty {
                    if range.contains(direct.travelTime) { replacementLegs = [direct] }
                } else {
                    for (first, second) in zip(replacement, replacement.dropFirst()) {
                        try Task.checkCancellation()
                        let leg = try await fetchLeg(from: first, to: second)
                        guard range.contains(leg.travelTime) else { break }
                        replacementLegs.append(leg)
                    }
                }
                guard replacementLegs.count == replacement.count - 1 else { continue }

                intervalIDs.subtract(removed.map(\.id))
                for (stop, point) in zip(stops, replacement.dropFirst()) where stop.needsAddress {
                    intervalIDs.insert(point.id)
                }
                points.replaceSubrange(start...end, with: replacement)
                routed.replaceSubrange(start..<end, with: replacementLegs)
                index = start + replacementLegs.count
            } catch {
                if Task.isCancelled || isLoadingThrottled(error) { break }
            }
        }
        guard !Task.isCancelled, revision == routeTaskID, points.map(\.id) != waypointIDs else { return }
        waypoints = points
        legCache = Dictionary(uniqueKeysWithValues: routed.map { ($0.key, $0) })
        roadTripIntervalWaypointIDs = intervalIDs
        routingRevision += 1
        cacheGeneration += 1
        calculatedSchedule = (routeTaskID, .now)
    }

    private func installAutomaticStops(_ stops: [[PlacedStop]], in sections: [AutomaticSection],
                                       mode: AutomaticStopMode, expressMode: Bool, keepsSelectedNames: Bool) async -> Bool {
        guard let generated = await makeWaypoints(in: sections, intermediateStops: stops,
                                                  mode: mode, keepsSelectedNames: keepsSelectedNames) else { return false }
        applyGeneratedWaypoints(generated, expressMode: expressMode)
        if mode == .roadTrip {
            let intervalFlags = stops.flatMap { $0.map(\.needsAddress) + [false] }
            roadTripIntervalWaypointIDs = Set(zip(generated.dropFirst(), intervalFlags).compactMap { $1 ? $0.id : nil })
        }
        for (section, stops) in zip(sections, stops) where stops.isEmpty {
            legCache[section.leg.key] = section.leg
        }
        if hasCompleteRoute { calculatedSchedule = (routeTaskID, .now) }
        return true
    }

    func refineRoadTrip(_ request: RoadTripRefinement, initialRoute: Task<Void, Never>?,
                        checkpoint: (RoadTripRefinement) throws -> Void) async throws -> RoadTripRefinement {
        try Task.checkCancellation()
        var job = request
        let anchors = job.baseline.waypoints.map(\.mapWaypoint)
        guard let options = job.baseline.automaticOptions, anchors.count >= 2,
              let bounds = StopPlacementService.roadTripLegTimeRange(hours: options.tripHours),
              job.baseline.drivingLegs.count == anchors.count - 1 else {
            throw SQLiteDatabase.Failure("The Road Trip baseline is incomplete.")
        }
        let sections = try zip(zip(anchors, anchors.dropFirst()), job.baseline.drivingLegs).map { pair, saved in
            guard let leg = saved.restore() else { throw SQLiteDatabase.Failure("A baseline leg could not be restored.") }
            return AutomaticSection(start: pair.0, end: pair.1, leg: leg,
                geometry: RouteGeometry(vertices: Self.coordinates(in: leg.polyline).map(GeoCoordinate.init), legEndVertexIndices: []))
        }
        automaticOptions = options
        hasReducedOSMCoverage = job.hasReducedCoverage == true
        for (index, section) in sections.enumerated() where job.placedSections[index] == nil {
            try Task.checkCancellation()
            guard section.leg.travelTime > bounds.upperBound else {
                job.placedSections[index] = []
                continue
            }
            saveMessage = "Checking OpenStreetMap for better Road Trip stops…"
            defer {
                osmRouteProgress = nil
                NotificationCenter.default.post(name: OSMCachePrefetcher.cacheChanged, object: nil)
            }
            let plan = try await osmFeatureProvider.roadTripPlan(for: section.geometry,
                expectedTravelTime: section.leg.travelTime, hours: options.tripHours) { [weak self] progress in
                await self?.reportOSMProgress(progress)
            }
            try Task.checkCancellation()
            hasReducedOSMCoverage = hasReducedOSMCoverage || !plan.degradedRanges.isEmpty
            job.hasReducedCoverage = hasReducedOSMCoverage
            job.placedSections[index] = Array(try plan.placement.get().stops.dropFirst().dropLast())
            try checkpoint(job)
        }

        // OSM queries can overlap with the first route. Apple Maps requests belong to that route until it finishes.
        saveMessage = "OpenStreetMap stops found. Waiting to calculate their driving legs…"
        await initialRoute?.value
        try Task.checkCancellation()
        let stops = Self.limitGeneratedStops(sections.indices.map { job.placedSections[$0] ?? [] },
                                             to: Self.maximumAutomaticWaypoints - (anchors.count - 2))
        guard await installAutomaticStops(stops, in: sections, mode: .roadTrip, expressMode: job.expressMode,
                                          keepsSelectedNames: false) else { throw CancellationError() }
        await updateRoute(estimatesGenerationTime: true)
        await repairRoadTripSpacing(hours: options.tripHours)
        try Task.checkCancellation()
        job.intervalWaypointIDs = roadTripIntervalWaypointIDs
        job.result = try savedDirection(includesOverview: false)
        try checkpoint(job)
        return job
    }

    func restoreRoadTripRefinement(_ result: SavedRouteDirection, expressMode: Bool, intervalWaypointIDs: Set<UUID>) -> Bool {
        applyGeneratedWaypoints(result.waypoints.map(\.mapWaypoint), expressMode: expressMode)
        roadTripIntervalWaypointIDs = intervalWaypointIDs
        automaticOptions = result.automaticOptions
        guard restoreSavedGeometry(result) else { return false }
        calculatedSchedule = (routeTaskID, .now)
        return true
    }

    /// Spreads available slots across candidates in route order without moving any selected waypoint.
    private static func limitGeneratedStops(_ sections: [[PlacedStop]], to limit: Int) -> [[PlacedStop]] {
        let count = sections.reduce(0) { $0 + $1.count }
        guard count > limit else { return sections }
        var offset = 0
        return sections.map { stops in
            stops.filter { _ in
                defer { offset += 1 }
                return offset * limit / count != (offset + 1) * limit / count
            }
        }
    }

    private func reportOSMProgress(_ progress: OSMFeatureProvider.RouteProgress) {
        osmRouteProgress = progress
    }

    private var osmCoverageNote: String {
        if usesAddressFallback { return " OpenStreetMap was unavailable, so the route uses interval stops." }
        if hasReducedOSMCoverage { return " Some sections had limited OpenStreetMap data." }
        return ""
    }

    private func loadRouteOSM<T>(_ operation: (OSMFeatureProvider.ProgressHandler?) async throws -> T) async -> T? {
        defer { osmRouteProgress = nil }
        do {
            return try await ScreenAwake.during {
                defer { NotificationCenter.default.post(name: OSMCachePrefetcher.cacheChanged, object: nil) }
                return try await operation { [weak self] progress in await self?.reportOSMProgress(progress) }
            }
        } catch {
            return nil
        }
    }

    private func applyGeneratedWaypoints(_ generated: [MapWaypoint], expressMode: Bool) {
        waypointUndoStack.removeAll()
        roadTripIntervalWaypointIDs.removeAll()
        fixedGeometryRouteID = nil
        isLoadedReverse = false
        manualRoadSnappingEnabled = false
        manualPins.removeAll()
        manualCalculatedRouteID = nil
        manualCalculatedWaypointIDs.removeAll()
        waypoints = generated
        cacheGeneration += 1
        legCache.removeAll()
        routingRevision += 1
        savedRoute = nil
        isRefreshingSavedRoute = false
        hasSetDefaultStart = true
        avoidHighwaysForCurrentRoute = !expressMode
    }

    /// Reuse each corridor and divide its ETA by the distance between interval stops.
    func installIntervalRoute(sections: [AutomaticSection], stopInterval: CLLocationDistance,
                              stopMode: AutomaticStopMode, tripHours: Double, generatedLimit: Int, expressMode: Bool) {
        guard let first = sections.first else { return }
        let candidates = sections.map { section -> [PlacedStop] in
            guard generatedLimit > 0 else { return [] }
            let geometry = section.geometry
            if stopMode == .roadTrip {
                let plan = StopPlacementService.generateTrip(geometry: geometry, expectedTravelTime: section.leg.travelTime,
                                                              hours: tripHours, features: [])
                return (try? Array(plan.get().stops.dropFirst().dropLast())) ?? []
            }
            let plan = StopPlacementService.generate(geometry: geometry, interval: stopInterval, features: [],
                                                      addressFallback: true, savedStops: savedCandidates(for: geometry))
            return Array(plan.stops.dropFirst().dropLast())
        }
        let selected = Self.limitGeneratedStops(candidates, to: generatedLimit)
        var points = [first.start]
        var built: [DrivingLeg] = []
        for (section, stops) in zip(sections, selected) {
            let sectionPoints = [section.start] + stops.enumerated().map { index, stop in
                let point = MapWaypoint(coordinate: stop.coordinate.clCoordinate,
                                        title: stop.name ?? "Stop \(points.count + index)", names: stop.names,
                                        isSelected: false, stopLink: StopLink(kind: stop.kind))
                return associated(point, mode: stopMode, bearing: section.geometry.bearing(atChainage: stop.chainage))
            } + [section.end]
            points.append(contentsOf: sectionPoints.dropFirst())
            if stops.isEmpty {
                built.append(section.leg)
                continue
            }
            let geometry = section.geometry
            let chainages = [0] + stops.map(\.chainage) + [geometry.totalLength]
            var vertex = 1
            for index in 1..<chainages.count {
                let start = chainages[index - 1], end = chainages[index]
                var coordinates = [geometry.coordinate(atChainage: start).clCoordinate]
                while vertex < geometry.vertices.count, geometry.cumulativeDistance[vertex] < end {
                    coordinates.append(geometry.vertices[vertex].clCoordinate)
                    vertex += 1
                }
                while vertex < geometry.vertices.count, geometry.cumulativeDistance[vertex] == end {
                    vertex += 1
                }
                coordinates.append(geometry.coordinate(atChainage: end).clCoordinate)
                let key = LegKey(from: sectionPoints[index - 1].id, to: sectionPoints[index].id)
                let fraction = (end - start) / geometry.totalLength
                built.append(DrivingLeg(key: key, polyline: MKPolyline(coordinates: coordinates, count: coordinates.count),
                                        distance: fraction * section.leg.distance, travelTime: fraction * section.leg.travelTime))
            }
        }
        applyGeneratedWaypoints(points, expressMode: expressMode)
        automaticOptions = AutomaticRouteOptions(mode: stopMode, stopInterval: stopInterval, tripHours: tripHours)
        legCache = Dictionary(uniqueKeysWithValues: built.map { ($0.key, $0) })
        fixedGeometryRouteID = routeTaskID
        intervalRouteID = routeTaskID
        calculatedSchedule = (routeTaskID, .now)
    }

    func dismissModeSuggestion() {
        modeSuggestion = nil
    }

    private static func tripTooLongMessage(hours: Double) -> String {
        let hoursText = "\(Int(hours.rounded())) h"
        if hours < 2 { return "Route too long for the \(hoursText) setting. Try 2 h." }
        if hours < 4 { return "Route too long for the \(hoursText) setting. Try 4 h." }
        return "Route too long for Road Trip mode."
    }

    /// Names generated stops and preserves each selected waypoint's identity and location.
    private func makeWaypoints(in sections: [AutomaticSection], intermediateStops: [[PlacedStop]],
                               mode: AutomaticStopMode, keepsSelectedNames: Bool) async -> [MapWaypoint]? {
        guard let first = sections.first else { return nil }
        let order: ReverseGeocodingOrder = mode == .roadTrip ? .municipalityFirst : .streetFirst
        let usesOSMEndpoints = mode == .regular && !usesAddressFallback
        var drafts: [(point: MapWaypoint, chainage: Double)] = []
        var offset = 0.0
        let generatedCount = intermediateStops.reduce(0) { $0 + $1.count }
        var named = 0

        let origin = first.start
        let originTitle = origin.title == "Current Location" ? nil : StopNaming.withoutTravelDirection(origin.title)
        var originLabel = StopNaming.label(names: origin.names, defaultTitle: originTitle)
        let hasOriginName = origin.isCanonicalStop || origin.stopLink.identity?.names.isEmpty == false
        if !keepsSelectedNames, !hasOriginName, originLabel == nil || origin.names.isEmpty {
            originLabel = await suggestedStopNames(at: origin.coordinate, reverseGeocodingOrder: order,
                                                   preservingTitle: originTitle, usesRegularOSMFeatures: usesOSMEndpoints)
        }
        guard !Task.isCancelled else { return nil }
        drafts.append((keepsSelectedNames || hasOriginName ? origin : MapWaypoint(id: origin.id, coordinate: origin.coordinate,
                                   title: originLabel?.title ?? StopNaming.withoutTravelDirection(origin.title) ?? "Start",
                                   names: originLabel?.names ?? [:],
                                   plannedDwellSeconds: origin.plannedDwellSeconds, managedWaypointID: origin.managedWaypointID), 0))

        for (index, pair) in zip(sections, intermediateStops).enumerated() {
            let (section, stops) = pair
            for stop in stops {
                named += 1
                saveMessage = "Naming stops (\(named) of \(generatedCount))…"
                let source = MapWaypoint(coordinate: stop.coordinate.clCoordinate, title: stop.name, names: stop.names,
                                         isSelected: false, stopLink: StopLink(kind: stop.kind))
                let matched = associated(source, mode: mode, bearing: section.geometry.bearing(atChainage: stop.chainage),
                                         draft: waypoints + drafts.map(\.point))
                if matched.stopLink.identity?.names.isEmpty == false {
                    drafts.append((matched, offset + stop.chainage))
                    continue
                }
                var label = StopNaming.label(names: stop.names,
                    defaultTitle: StopNaming.title(name: stop.name, detail: stop.detail))
                if mode == .roadTrip, let base = stop.unqualifiedRoadTripName,
                   let locality = await addressResolver.placeInfo(at: stop.coordinate.clCoordinate)?.locality,
                   let municipality = MultilingualStopName(names: [:], defaultTitle: locality) {
                    label = base.qualified(by: municipality)
                }
                if label == nil { label = await addressResolver.addresses(at: stop.coordinate.clCoordinate, order: order) }
                guard !Task.isCancelled else { return nil }
                let names = label?.names ?? [:]
                drafts.append((MapWaypoint(coordinate: stop.coordinate.clCoordinate,
                    title: label?.title ?? "Stop \(drafts.count)",
                    names: stop.kind?.representsNamedPlace == true ? StreetNameNormalizer.markingNonStreet(names) : names,
                    isSelected: false, stopLink: matched.stopLink), offset + stop.chainage))
            }
            offset += section.geometry.totalLength
            let anchor = section.end
            if keepsSelectedNames || anchor.isCanonicalStop || anchor.stopLink.identity?.names.isEmpty == false {
                drafts.append((anchor, offset))
                continue
            }
            let isDestination = index == sections.count - 1
            let anchorTitle = StopNaming.withoutTravelDirection(anchor.title)
            var label = StopNaming.label(names: anchor.names, defaultTitle: anchorTitle)
            if isDestination && (label == nil || anchor.names.isEmpty) {
                label = await suggestedStopNames(at: anchor.coordinate, reverseGeocodingOrder: order,
                                                  preservingTitle: anchorTitle, usesRegularOSMFeatures: usesOSMEndpoints)
            } else if label == nil {
                label = await addressResolver.addresses(at: anchor.coordinate, order: order)
            }
            guard !Task.isCancelled else { return nil }
            drafts.append((MapWaypoint(id: anchor.id, coordinate: anchor.coordinate,
                title: label?.title ?? anchorTitle ?? (isDestination ? "Destination" : "Waypoint \(index + 1)"),
                names: label?.names ?? [:], plannedDwellSeconds: anchor.plannedDwellSeconds,
                managedWaypointID: anchor.managedWaypointID), offset))
        }

        var viaIDs = Set(sections.dropLast().map(\.end.id))
        if keepsSelectedNames {
            viaIDs.insert(first.start.id)
            if let end = sections.last?.end.id { viaIDs.insert(end) }
        }
        let fixed = drafts.indices.filter { viaIDs.contains(drafts[$0].point.id) }
        let nameOrder = fixed + drafts.indices.filter { !viaIDs.contains(drafts[$0].point.id) }
        let titles = StopNaming.makeUnique(nameOrder.map { (drafts[$0].point.title ?? "Stop", drafts[$0].chainage) })
        let titleByIndex = Dictionary(uniqueKeysWithValues: zip(nameOrder, titles))
        return drafts.enumerated().map { index, draft in
            let point = draft.point
            guard point.stopIdentityID == nil, !viaIDs.contains(point.id), let title = point.title, let distinctTitle = titleByIndex[index],
                  title != distinctTitle else { return point }
            let suffix = String(distinctTitle.dropFirst(title.count))
            return MapWaypoint(id: point.id, coordinate: point.coordinate, title: distinctTitle,
                               names: point.names.mapValues { $0 + suffix }, plannedDwellSeconds: point.plannedDwellSeconds,
                               managedWaypointID: point.managedWaypointID, isSelected: point.isSelected, stopLink: point.stopLink)
        }
    }

    private static func formatDistance(_ meters: Double) -> String {
        meters >= 1_000 ? String(format: "%.1f km", meters / 1_000) : "\(Int(meters.rounded())) m"
    }

    private(set) var branchSource: SavedRoute?

    func beginBranch(from base: SavedRoute) {
        loadSavedRoute(base)
        branchSource = base
        savedRoute = nil
        loadedPreset = nil
        saveMessage = nil
    }

    func branchRoad(for branch: [GeoCoordinate], relativeTo base: SavedRouteDirection, cachedOnly: Bool = false) async -> String? {
        let original = base.polyline.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        guard branch.count > 1, original.count > 1, branch != original, branch != Array(original.reversed()) else { return nil }
        let geometry = RouteGeometry(vertices: branch, legEndVertexIndices: [])
        let reference = RouteGeometry(vertices: original, legEndVertexIndices: [])
        do {
            let features = try await osmFeatureProvider.features(for: geometry, cachedOnly: cachedOnly)
            guard features.degradedRanges.isEmpty, !Task.isCancelled else { return nil }
            // Compare both paths against the same road features, including disconnected sections of a named road.
            let baseFeatures = try await osmFeatureProvider.features(for: reference, cachedOnly: cachedOnly)
            guard baseFeatures.degradedRanges.isEmpty, !Task.isCancelled else { return nil }
            return await Task.detached(priority: .utility) {
                var roadsByID = Dictionary(uniqueKeysWithValues: features.roads.map { ($0.id, $0) })
                for road in baseFeatures.roads { roadsByID[road.id] = road }
                let roads = Array(roadsByID.values)
                let old = Set(RouteNamer.roadCoverage(geometry: reference, roads: roads).stretches.map { $0.name.lowercased() })
                return RouteNamer.roadCoverage(geometry: geometry, roads: roads).stretches
                    .first { !old.contains($0.name.lowercased()) }?.name
            }.value
        } catch { return nil }
    }

    func currentBranchRoad(relativeTo base: SavedRouteDirection) async -> String? {
        guard let geometry = currentRouteGeometry() else { return nil }
        return await branchRoad(for: geometry.vertices, relativeTo: base)
    }

    func loadSavedRoute(_ route: SavedRoute, reversed: Bool = false) {
        waypointUndoStack.removeAll()
        protectsRouteEndpoints = true
        branchSource = nil
        loadedPreset = route
        avoidHighwaysForCurrentRoute = route.avoidHighways
        let reversed = reversed && route.reverseDirection != nil
        isLoadedReverse = reversed
        let direction = reversed ? route.reverseDirection ?? route.forwardDirection : route.forwardDirection
        let savedWaypoints = direction.waypoints
        waypoints = savedWaypoints.map(\.mapWaypoint)
        automaticOptions = direction.automaticOptions
        manualRoadSnappingEnabled = route.manualRoadSnapping
        manualPins = manualRoadSnappingEnabled ? Dictionary(uniqueKeysWithValues: savedWaypoints.map { waypoint in
            let pin = waypoint.requestedCoordinate
            return (waypoint.id, CLLocationCoordinate2D(latitude: pin?.latitude ?? waypoint.latitude,
                                                        longitude: pin?.longitude ?? waypoint.longitude))
        }) : [:]
        manualCalculatedRouteID = nil
        manualCalculatedWaypointIDs.removeAll()
        routingRevision += 1
        cacheGeneration += 1
        legCache.removeAll()
        fixedGeometryRouteID = nil
        calculatedSchedule = nil
        isRefreshingRoute = false
        routeRefreshError = nil
        savedRoute = route
        errorMessage = nil
        saveMessage = reversed ? "Loaded route \(route.routeNumber) in reverse. Recalculating driving legs and ETAs…" : "Loaded route \(route.routeNumber). Refreshing ETAs…"
        isRefreshingSavedRoute = true
        hasSetDefaultStart = true

        if restoreSavedGeometry(direction) {
            isRefreshingSavedRoute = false
            saveMessage = "Loaded route \(route.routeNumber) \(reversed ? "(reverse)" : "(forward)"). Saved alignment restored."
            if !direction.reviewStopIDs.isEmpty {
                saveMessage = (saveMessage ?? "") + " \(direction.reviewStopIDs.count) reverse stops need review."
            }
        } else {
            saveMessage = "Direction not saved or incomplete: recalculating. Save again to preserve the alignment."
        }
    }

    private func restoreSavedGeometry(_ route: SavedRouteDirection) -> Bool {
        guard waypoints.count >= 2, route.drivingLegs.count == waypoints.count - 1 else { return false }
        var restored: [LegKey: DrivingLeg] = [:]
        for (index, saved) in route.drivingLegs.enumerated() {
            guard let leg = saved.restore(),
                  leg.key == LegKey(from: waypoints[index].id, to: waypoints[index + 1].id) else { return false }
            restored[leg.key] = leg
        }
        legCache = restored
        if manualRoadSnappingEnabled {
            manualCalculatedRouteID = routeTaskID
            manualCalculatedWaypointIDs = waypointIDs
        }
        // Validate the entire connected route before accepting stored geometry.
        do { _ = try navigationSnapshot(plannedDeparture: .now) }
        catch {
            legCache.removeAll()
            manualCalculatedRouteID = nil
            manualCalculatedWaypointIDs.removeAll()
            return false
        }
        fixedGeometryRouteID = routeTaskID
        return true
    }

    @discardableResult
    func saveRouteChanges() async -> Bool {
        guard let route = savedRoute ?? loadedPreset else { return false }
        return await saveRoute(routeNumber: route.routeNumber, name: route.name, color: route.color, keepsDetails: true)
    }

    @discardableResult
    func saveRoute(routeNumber: String, name: String, color: SavedRouteColor,
                   localizedNames: [String: String]? = nil, includesReverse: Bool = true,
                   branchNames: BranchNames? = nil, returnBase: SavedRoute? = nil, returnFallback: String = "",
                   keepsDetails: Bool = false, generateCityLinkName: Bool = false,
                   replacingSpecialTripID: UUID? = nil) async -> Bool {
        guard !Task.isCancelled, !isSavingRoute, !isRefreshingRoute, hasCompleteRoute else { return false }
        let trimmedNumber = routeNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let enteredName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keepsDetails || (!trimmedNumber.isEmpty && !enteredName.isEmpty) else { return false }

        isSavingRoute = true
        saveMessage = "Saving route…"
        defer { isSavingRoute = false }
        let revision = routeTaskID
        let generation = cacheGeneration
        let sourceWaypoints = waypoints
        let previousRoute = savedRoute ?? loadedPreset
        let wasReverse = isLoadedReverse && previousRoute != nil
        let link = generateCityLinkName ? await suggestedCityLinkName() : nil
        guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration else {
            saveMessage = "Route changed during saving. Save again."
            return false
        }
        let trimmedName = link?.name ?? enteredName
        do {
            let reviews = wasReverse ? Array(loadedReverseReviewStopIDs) : []
            let current = try savedDirection(reviewStopIDs: reviews)
            if keepsDetails {
                guard let previousRoute else { return false }
                let route = try database.saveDirection(current, reversed: wasReverse, of: previousRoute)
                finishSaving(route, reversed: wasReverse)
                saveMessage = "Saved changes to route \(route.routeNumber)."
                return true
            }

            let forward = wasReverse && includesReverse ? previousRoute?.forwardDirection ?? current : current
            var reverse = wasReverse ? current : previousRoute?.reverseDirection
            var reverseFailure = wasReverse ? nil : previousRoute?.reverseFailure
            if !includesReverse {
                reverse = nil
                reverseFailure = nil
            } else if reverse == nil {
                reverseFailure = nil
                saveMessage = "Calculating the reverse direction…"
                do {
                    reverse = try await buildReverseDirection(from: sourceWaypoints, automaticOptions: current.automaticOptions)
                } catch {
                    if Task.isCancelled { return false }
                    reverseFailure = error.localizedDescription
                }
            }
            guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration,
                  zip(sourceWaypoints, waypoints).allSatisfy({ old, current in
                      old.title == current.title && old.names == current.names &&
                          old.plannedDwellSeconds == current.plannedDwellSeconds && old.managedWaypointID == current.managedWaypointID
                  }) else {
                saveMessage = "Route changed during saving. Save again."
                return false
            }

            var branchNames = branchNames
            if var names = branchNames, let reverse, let returnBase, !wasReverse,
               names.reverseNameOverride == nil, names.reverse == returnFallback {
                let base = isLoadedReverse ? returnBase.forwardDirection : returnBase.reverseDirection ?? returnBase.forwardDirection
                if let road = await branchRoad(for: reverse.polyline.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) },
                                               relativeTo: base, cachedOnly: true) {
                    names.reverse = "via " + road
                }
                guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration else { return false }
                branchNames = names
            }
            let route = try database.save(SavedRoute(
                id: previousRoute?.id ?? UUID(), routeNumber: trimmedNumber, name: trimmedName, color: color,
                waypoints: forward.waypoints, polyline: forward.polyline,
                manualRoadSnapping: wasReverse ? previousRoute?.manualRoadSnapping ?? false : manualRoadSnappingEnabled,
                drivingLegs: forward.drivingLegs, reverseDirection: reverse, reverseFailure: reverseFailure,
                avoidHighways: avoidHighwaysForCurrentRoute, names: localizedNames ?? previousRoute?.names ?? [:],
                spokenNames: previousRoute?.spokenNames ?? [:], automaticOptions: forward.automaticOptions,
                branchNames: branchNames
            ), newBranch: branchSource != nil, replacingSpecialTripID: replacingSpecialTripID)
            branchSource = nil
            finishSaving(route, reversed: wasReverse && includesReverse)
            if reverse != nil {
                saveMessage = "Saved both directions of route \(trimmedNumber)."
            } else if let reverseFailure {
                saveMessage = "Forward route \(trimmedNumber) saved. Reverse unavailable: \(reverseFailure)"
            } else {
                saveMessage = "Saved one-way route \(trimmedNumber)."
            }
            return true
        } catch {
            saveMessage = "Could not save route: \(error.localizedDescription)"
            return false
        }
    }

    private func finishSaving(_ route: SavedRoute, reversed: Bool) {
        let saved = reversed ? route.reverseDirection?.waypoints : route.waypoints
        if let saved, saved.map(\.id) == waypointIDs { waypoints = saved.map(\.mapWaypoint) }
        fixedGeometryRouteID = routeTaskID
        savedRoute = route
        loadedPreset = route
        isLoadedReverse = reversed
        waypointUndoStack.removeAll()
    }

    private func savedDirection(reviewStopIDs: [UUID] = [], includesOverview: Bool = true) throws -> SavedRouteDirection {
        let snapshot = try navigationSnapshot(plannedDeparture: calculatedStartETA ?? .now)
        let currentLegs = legs
        let savedWaypoints = zip(waypoints, snapshot.stops).map { waypoint, stop in
            SavedWaypoint(id: waypoint.id, coordinate: waypoint.coordinate, title: waypoint.originalTitle,
                          travelTimeFromPrevious: stop.index == 0 ? nil : currentLegs[stop.index - 1].travelTime,
                          estimatedArrival: stop.baselineArrival, names: waypoint.originalNames,
                          plannedDwellSeconds: waypoint.plannedDwellSeconds,
                          requestedCoordinate: manualPins[waypoint.id].map(SavedCoordinate.init),
                          managedWaypointID: waypoint.managedWaypointID, isSelected: waypoint.isSelected,
                          stopLink: waypoint.stopLink)
        }
        let overview = includesOverview ? snapshot.geometry.vertices.map { SavedCoordinate($0.clCoordinate) } : []
        return SavedRouteDirection(waypoints: savedWaypoints, polyline: overview,
                                   drivingLegs: currentLegs.map(SavedDrivingLeg.init), reviewStopIDs: reviewStopIDs,
                                   automaticOptions: automaticOptions)
    }

    func removeWaypoint(_ waypoint: MapWaypoint) {
        guard let index = waypoints.firstIndex(where: { $0.id == waypoint.id }) else { return }
        removeWaypoints(at: IndexSet(integer: index))
    }

    func removeAll() {
        resetDraft(defaultStart: nil)
    }

    func resetDraft(defaultStart: CLLocationCoordinate2D?) {
        waypointUndoStack.removeAll()
        protectsRouteEndpoints = false
        routingRevision += 1
        cacheGeneration += 1
        isRefreshingRoute = false
        routeRefreshError = nil
        etaRetrySecondsRemaining = nil
        generationEstimate = nil
        calculatedSchedule = nil
        avoidHighwaysForCurrentRoute = false
        automaticOptions = nil
        fixedGeometryRouteID = nil
        manualRoadSnappingEnabled = false
        manualPins.removeAll()
        manualCalculatedRouteID = nil
        manualCalculatedWaypointIDs.removeAll()
        waypoints.removeAll()
        branchSource = nil
        loadedPreset = nil
        isLoadedReverse = false
        legCache.removeAll()
        errorMessage = nil
        saveMessage = nil
        savedRoute = nil
        isRefreshingSavedRoute = false
        hasSetDefaultStart = false
        if let defaultStart {
            setDefaultStart(at: defaultStart)
        }
    }

    // MARK: - Route calculation

    /// Fetches every missing leg, one request at a time (Apple Maps throttles bursts).
    /// Safe to call again: finished legs are cached, and a cancelled call just stops.
    func refreshRoute() async {
        guard hasCompleteRoute, !isRefreshingRoute else { return }
        await updateRoute(refreshAllLegs: true)
    }

    func updateRoute(refreshAllLegs: Bool = false, estimatesGenerationTime: Bool = false) async {
        let calculatingRouteID = routeTaskID
        if fixedGeometryRouteID == calculatingRouteID, hasCompleteRoute {
            if refreshAllLegs { await refreshFixedGeometryTimes() }
            return
        }
        if refreshAllLegs {
            calculatedSchedule = nil
            cacheGeneration += 1
            isRefreshingRoute = true
            routeRefreshError = nil
            errorMessage = nil
            etaRetrySecondsRemaining = nil
        } else {
            routeRefreshError = nil
        }
        defer {
            if refreshAllLegs, calculatingRouteID == routeTaskID { isRefreshingRoute = false }
        }

        errorMessage = nil
        let generation = cacheGeneration

        let manualBuild = manualRoadSnappingEnabled &&
            (refreshAllLegs || manualCalculatedRouteID != calculatingRouteID)
        let allPairs = Array(zip(waypoints, waypoints.dropFirst()))
        // Publish the incremental manual update atomically, retaining its unaffected prefix.
        let pairsToFetch = manualRoadSnappingEnabled
            ? (manualBuild ? Array(allPairs.prefix(1)) : [])
            : allPairs.filter { pair in
                refreshAllLegs || legCache[LegKey(from: pair.0.id, to: pair.1.id)] == nil
            }

        var successfulRequestTime: Duration = .zero
        for (index, pair) in pairsToFetch.enumerated() {
            while true {
                guard !Task.isCancelled else { return }
                let requestStarted = ContinuousClock.now
                do {
                    if manualBuild {
                        let inputs = waypoints.map { waypoint in
                            waypoint.at(manualPins[waypoint.id] ?? waypoint.coordinate)
                        }
                        let result = try await buildIncrementalManualRoute(inputs, reusePrefix: !refreshAllLegs)
                        guard !Task.isCancelled, generation == cacheGeneration,
                              calculatingRouteID == routeTaskID else { return }
                        let originalCoordinates = Dictionary(uniqueKeysWithValues: inputs.map { ($0.id, $0.coordinate) })
                        // Keep any title changes that arrived while the request was in flight.
                        waypoints = waypoints.map { waypoint in
                            let snapped = result.snapped[waypoint.id] ?? originalCoordinates[waypoint.id] ?? waypoint.coordinate
                            return associated(waypoint.at(snapped), mode: automaticOptions?.mode ?? .regular)
                        }
                        legCache = Dictionary(uniqueKeysWithValues: result.legs.map { ($0.key, $0) })
                        manualCalculatedRouteID = calculatingRouteID
                        manualCalculatedWaypointIDs = inputs.map(\.id)
                        manualPins = originalCoordinates
                    } else {
                        let leg = try await fetchLeg(from: pair.0, to: pair.1)
                        guard !Task.isCancelled, generation == cacheGeneration,
                              calculatingRouteID == routeTaskID else { return }
                        legCache[leg.key] = leg
                    }
                    etaRetrySecondsRemaining = nil
                    if estimatesGenerationTime {
                        let finished = ContinuousClock.now
                        successfulRequestTime += requestStarted.duration(to: finished)
                        let remaining = pairsToFetch.count - index - 1
                        if index > 0, remaining > 0 {
                            generationEstimate = finished + successfulRequestTime / (index + 1) * remaining
                        } else {
                            generationEstimate = nil
                        }
                    }
                    break
                } catch {
                    guard !Task.isCancelled, generation == cacheGeneration,
                          calculatingRouteID == routeTaskID else { return }
                    guard isLoadingThrottled(error) else {
                        if refreshAllLegs {
                            routeRefreshError = message(for: error)
                        } else {
                            errorMessage = message(for: error)
                        }
                        if isRefreshingSavedRoute && !refreshAllLegs {
                            isRefreshingSavedRoute = false
                            saveMessage = "Route loaded, but its ETAs could not be refreshed."
                        }
                        return
                    }
                    errorMessage = "Apple Maps is temporarily throttling ETA requests. Retrying automatically in 60 seconds."
                    for seconds in stride(from: 60, through: 1, by: -1) {
                        guard generation == cacheGeneration, !Task.isCancelled else {
                            etaRetrySecondsRemaining = nil
                            return
                        }
                        etaRetrySecondsRemaining = seconds
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    etaRetrySecondsRemaining = nil
                    errorMessage = nil
                }
            }
            if Task.isCancelled { return }
        }

        if !pairsToFetch.isEmpty, !Task.isCancelled, generation == cacheGeneration,
           calculatingRouteID == routeTaskID, hasCompleteRoute {
            calculatedSchedule = (calculatingRouteID, Date())
        }
        if refreshAllLegs { errorMessage = nil }
        if isRefreshingSavedRoute && hasCompleteRoute {
            isRefreshingSavedRoute = false
            saveMessage = "Route recalculated and ETAs refreshed. Save again to preserve this alignment."
        }
    }

    /// MapKit cannot guarantee an ETA along an arbitrary supplied polyline.
    /// Accept a fresh estimate only when the returned geometry is exactly identical.
    /// Otherwise retain the saved geometry AND its existing estimate.
    private func refreshFixedGeometryTimes() async {
        let revision = routeTaskID
        cacheGeneration += 1
        let generation = cacheGeneration
        isRefreshingRoute = true
        routeRefreshError = nil
        errorMessage = nil
        defer { if generation == cacheGeneration { isRefreshingRoute = false } }

        let points = waypoints
        let original = legs
        var updated = original
        var retained = 0
        for index in original.indices {
            do {
                try Task.checkCancellation()
                let candidate = try await fetchLeg(from: points[index], to: points[index + 1])
                guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration else { return }
                let saved = SavedDrivingLeg(original[index])
                let fetched = SavedDrivingLeg(candidate)
                if saved.points == fetched.points, candidate.travelTime.isFinite, candidate.travelTime >= 0 {
                    updated[index] = DrivingLeg(key: original[index].key, polyline: original[index].polyline,
                                                distance: original[index].distance, travelTime: candidate.travelTime)
                } else {
                    retained += 1
                }
            } catch {
                guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration else { return }
                // Keep the route usable offline and avoid further requests if MapKit throttles.
                retained += 1
                if isLoadingThrottled(error) {
                    retained += original.count - index - 1
                    break
                }
            }
        }
        guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration else { return }
        legCache = Dictionary(uniqueKeysWithValues: updated.map { ($0.key, $0) })
        calculatedSchedule = (revision, Date())
        saveMessage = retained == 0
            ? "Travel times refreshed; saved alignment unchanged."
            : "Saved alignment unchanged. Using previous travel times for \(retained) of \(original.count) legs; matching live estimates unavailable."
    }

    /// Routes through the selected waypoints in reverse order. Automatically placed stops are computed anew.
    func buildReverseDirection(from forward: [MapWaypoint], automaticOptions: AutomaticRouteOptions? = nil) async throws
        -> SavedRouteDirection {
        guard let start = forward.last, let end = forward.first, forward.count >= 2 else {
            throw RouteSnapshotConversionError.incompleteRoute
        }
        let via = Array(forward.dropFirst().dropLast().filter(\.isSelected).reversed())
        let worker = RouteViewModel(database: database, legFetcher: legFetcher)
        if let options = automaticOptions {
            let result = await worker.generateAutomaticRoute(from: start, through: via, to: end,
                stopInterval: options.stopInterval, expressMode: !avoidHighwaysForCurrentRoute,
                stopMode: options.mode, tripHours: options.tripHours, skipModePrompt: true, keepsSelectedNames: true)
            try Task.checkCancellation()
            guard result != nil else {
                throw DrivePreparationError.refreshFailed(worker.errorMessage ?? "The reverse route could not be calculated.")
            }
        } else {
            worker.applyGeneratedWaypoints([start] + via + [end], expressMode: !avoidHighwaysForCurrentRoute)
        }
        await worker.updateRoute()
        try Task.checkCancellation()
        if let message = worker.errorMessage { throw DrivePreparationError.refreshFailed(message) }
        let retained = Set(worker.waypointIDs)
        worker.manualPins = manualPins.filter { retained.contains($0.key) }
        return try worker.savedDirection()
    }

    private struct ManualRouteResult {
        var legs: [DrivingLeg]
        var snapped: [UUID: CLLocationCoordinate2D]
    }

    /// Replay only the affected suffix. On append, reuse the complete previous draft
    /// (including its provisional final leg). On edits, keep the common prefix up to
    /// the waypoint before the one whose next neighbour changed.
    private func buildIncrementalManualRoute(_ points: [MapWaypoint], reusePrefix: Bool) async throws -> ManualRouteResult {
        try Task.checkCancellation()
        guard points.count >= 2 else { throw RouteError.noRouteFound }

        let common = reusePrefix ? zip(manualCalculatedWaypointIDs, points.map(\.id))
            .prefix(while: { $0.0 == $0.1 }).count : 0
        let isAppend = common == manualCalculatedWaypointIDs.count && common < points.count
        let desiredPrefix = max(1, isAppend ? common : common - 1)
        let currentByID = Dictionary(uniqueKeysWithValues: waypoints.map { ($0.id, $0) })
        var effective: [MapWaypoint] = [points[0]]
        var built: [DrivingLeg] = []

        // Copy only genuinely available, connected cached legs.
        if desiredPrefix > 1 {
            for index in 1..<desiredPrefix {
                let key = LegKey(from: points[index - 1].id, to: points[index].id)
                guard let leg = legCache[key], let current = currentByID[points[index].id] else { break }
                built.append(leg)
                effective.append(current)
            }
        }

        for index in effective.count..<points.count {
            try Task.checkCancellation()
            let next = points[index]
            if effective.count == 1 {
                built.append(try await fetchLeg(from: effective[0], to: next))
                effective.append(next)
                continue
            }

            // A is an already established anchor; B is the provisional last stop.
            // Try A → C once, then split it at B if the tap lies near the through route.
            let a = effective[effective.count - 2]
            let b = effective[effective.count - 1]
            if !b.isCanonicalStop, let corrected = try await correctedManualPair(from: a, via: b, to: next,
                                                             incoming: built.last!) {
                built.removeLast()
                built.append(contentsOf: corrected.legs)
                effective[effective.count - 1] = b.at(corrected.snapped[b.id] ?? b.coordinate)
            } else {
                // Keep the existing A → B preview and fetch only the missing B → C leg.
                built.append(try await fetchLeg(from: b, to: next))
            }
            effective.append(next)
        }

        return ManualRouteResult(legs: built, snapped: Dictionary(
            uniqueKeysWithValues: effective.map { ($0.id, $0.coordinate) }
        ))
    }

    /// A stop on a directed through route is a passage point, not a new destination.
    /// A distant/ambiguous pin remains a mandatory stop; throttling and cancellation
    /// are propagated rather than hidden by fallback requests.
    private func correctedManualPair(from a: MapWaypoint, via b: MapWaypoint, to c: MapWaypoint,
                                     incoming: DrivingLeg) async throws -> ManualRouteResult? {
        let through: DrivingLeg
        do {
            through = try await fetchLeg(from: a, to: c)
        } catch {
            if Task.isCancelled || error is CancellationError || isLoadingThrottled(error) { throw error }
            return nil
        }
        try Task.checkCancellation()
        let geometry = RouteGeometry(
            vertices: Self.coordinates(in: through.polyline).map { GeoCoordinate($0) },
            legEndVertexIndices: []
        )
        guard geometry.totalLength.isFinite, geometry.totalLength > 0,
              through.distance.isFinite, through.distance >= 0,
              through.travelTime.isFinite, through.travelTime >= 0 else { return nil }

        // Do not replace the established approach to A with a route that starts
        // significantly farther away (for example, on a different carriageway).
        guard let originalStart = Self.coordinates(in: incoming.polyline).first,
              let newStart = geometry.vertices.first,
              GeoCoordinate(originalStart).distance(to: newStart) <= 20 else { return nil }

        let tap = GeoCoordinate(b.coordinate)
        let candidates = geometry.candidates(near: tap, maxDistance: Self.manualSnapDistance)
            .sorted { $0.distance < $1.distance }
        guard let best = candidates.first,
              best.chainage >= Self.minimumSnapSpacing,
              best.chainage <= geometry.totalLength - Self.minimumSnapSpacing,
              !candidates.dropFirst().contains(where: {
                  abs($0.chainage - best.chainage) > 20 && $0.distance <= best.distance + 5
              }) else { return nil }

        let chainages = [0.0, best.chainage, geometry.totalLength]
        let points = [a, b, c]
        var legs: [DrivingLeg] = []
        for index in 0..<2 {
            let lower = chainages[index]
            let upper = chainages[index + 1]
            var vertices = [geometry.coordinate(atChainage: lower)]
            for (vertex, chainage) in zip(geometry.vertices, geometry.cumulativeDistance)
                where chainage > lower && chainage < upper {
                vertices.append(vertex)
            }
            vertices.append(geometry.coordinate(atChainage: upper))
            let coordinates = vertices.map(\.clCoordinate)
            let fraction = (upper - lower) / geometry.totalLength
            legs.append(DrivingLeg(
                key: LegKey(from: points[index].id, to: points[index + 1].id),
                polyline: MKPolyline(coordinates: coordinates, count: coordinates.count),
                distance: through.distance * fraction,
                travelTime: through.travelTime * fraction
            ))
        }
        return ManualRouteResult(legs: legs,
                                 snapped: [b.id: geometry.coordinate(atChainage: best.chainage).clCoordinate])
    }

    private static func coordinates(in polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        guard polyline.pointCount > 0 else { return [] }
        let points = polyline.points()
        return (0..<polyline.pointCount).map { points[$0].coordinate }
    }

    private func fetchLeg(from start: MapWaypoint, to end: MapWaypoint) async throws -> DrivingLeg {
        if let legFetcher { return try await legFetcher(start, end) }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end.coordinate))
        request.transportType = .automobile
        request.highwayPreference = avoidHighwaysForCurrentRoute ? .avoid : .any
        request.requestsAlternateRoutes = false

        let route = try await drivingRoute(for: request)
        return DrivingLeg(
            key: LegKey(from: start.id, to: end.id),
            polyline: route.polyline,
            distance: route.distance,
            travelTime: route.expectedTravelTime
        )
    }

    private func drivingRoute(for request: MKDirections.Request) async throws -> MKRoute {
        let directions = MKDirections(request: request)
        let response = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await directions.calculate()
        } onCancel: {
            Task { @MainActor in directions.cancel() }
        }
        try Task.checkCancellation()
        guard let route = response.routes.first else { throw RouteError.noRouteFound }
        return route
    }

    private func message(for error: Error) -> String {
        if error is RouteError {
            return "No driving route found for one leg. Try moving a waypoint closer to a road."
        }
        if let mapError = error as? MKError {
            switch mapError.code {
            case .loadingThrottled:
                return "Apple Maps is temporarily throttling ETA requests."
            case .directionsNotFound:
                return "No driving route found for one leg. Try moving a waypoint closer to a road."
            default:
                break
            }
        }
        return "Could not calculate the route: \(error.localizedDescription)"
    }

    private func isLoadingThrottled(_ error: Error) -> Bool {
        (error as? MKError)?.code == .loadingThrottled
    }
}

private enum RouteError: LocalizedError {
    case noRouteFound

    var errorDescription: String? {
        switch self {
        case .noRouteFound: "Apple Maps could not find a driving route."
        }
    }
}
