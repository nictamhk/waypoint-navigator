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

/// How automatic stops are placed.
enum AutomaticStopMode: String, CaseIterable, Identifiable {
    /// Urban bus style: minimum spacing in metres, bus stops and intersections.
    case regular = "Regular"
    /// Spacing by drive time (1, 2 or 4 h): places, chains and rest stops, attractions.
    case roadTrip = "Road Trip"
    var id: String { rawValue }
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
    private(set) var shouldOfferOSMRetry = false
    private(set) var etaRetrySecondsRemaining: Int?
    /// Set (and generation stopped) when the route length does not match the chosen stop mode.
    private(set) var modeSuggestion: ModeSuggestion?

    /// A regular route longer than this suggests Road Trip mode.
    private static let roadTripSuggestionTime: TimeInterval = 3_600
    /// A Road Trip route shorter than this suggests regular (bus) mode.
    private static let roadTripMinimumDistance: CLLocationDistance = 50_000
    /// Preferred chains for Road Trip stops, as Wikidata IDs. Verify each ID on wikidata.org before relying
    /// on it, and add or remove chains here.
    private static let preferredChainWikidataIDs: [String] = [
        "Q175106",   // Tim Hortons
        "Q38076",    // McDonald's
        "Q37158"     // Starbucks
    ]

    /// Legs already fetched, so adding one waypoint only requests one new leg.
    private var legCache: [LegKey: DrivingLeg] = [:]
    private let legFetcher: ((MapWaypoint, MapWaypoint) async throws -> DrivingLeg)?
    private var hasSetDefaultStart = false
    private var avoidHighwaysForCurrentRoute = false
    private let osmFeatureProvider = OSMFeatureProvider()
    private let addressResolver = AddressResolver()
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
    }
    private var waypointUndoStack: [WaypointEditState] = []
    var canUndoWaypointEdit: Bool { !waypointUndoStack.isEmpty }
    private(set) var protectsRouteEndpoints = false
    // A saved alignment is immutable until the waypoint order changes.
    private var fixedGeometryRouteID: String?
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

    init(legFetcher: ((MapWaypoint, MapWaypoint) async throws -> DrivingLeg)? = nil) {
        self.legFetcher = legFetcher
    }

    // MARK: - Derived values

    var waypointIDs: [UUID] { waypoints.map(\.id) }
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
    var totalTravelTime: TimeInterval {
        legs.reduce(0) { $0 + $1.travelTime }
            + intermediateDwellDuration(in: waypoints, seconds: \.plannedDwellSeconds)
    }

    /// Reuses the calculated timetable when the drive starts in its departure minute.
    func prepareDrive(in session: DriveSessionModel, liveGPS: Bool = true,
                      plannedDeparture: Date? = nil) async throws -> RouteSnapshot {
        guard hasCompleteRoute else { throw RouteSnapshotConversionError.incompleteRoute }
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

        let snapshot = try navigationSnapshot(plannedDeparture: departure)
        try session.startDrive(snapshot: snapshot, liveGPS: liveGPS)
        return snapshot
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
            else { source = waypoint.names.isEmpty ? .manual : .generated }

            var nameValues = waypoint.names.filter { $0.key != "default" }
            if let title = waypoint.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                nameValues["en"] = nameValues["en"] ?? title
            }
            if let defaultName = waypoint.names["default"], nameValues["en"] == nil {
                nameValues["en"] = defaultName
            }
            let fallback = index == 0 ? "Origin" : (index == waypoints.count - 1 ? "Destination" : "Stop \(index)")
            let name = LocalizedText(nameValues.isEmpty ? ["en": fallback] : nameValues)
            let nameSource: Waypoint.NameSource = waypoint.names.isEmpty
                ? (waypoint.title == nil ? .placeholder : .user)
                : .landmark
            return Waypoint(id: waypoint.id, coordinate: GeoCoordinate(waypoint.coordinate),
                            name: name, source: source, nameSource: nameSource)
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
    func changeStart(to coordinate: CLLocationCoordinate2D, title: String?, currentLocation: Bool = false) {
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
        let start = MapWaypoint(coordinate: coordinate, title: title ?? "Selected start")
        hasSetDefaultStart = true
        waypoints.insert(start, at: 0)
        Task { await resolveWaypointName(id: start.id, fallback: title ?? "Selected start",
                                         preservingTitle: title != nil) }
    }

    var draftStart: MapWaypoint? { hasSetDefaultStart ? waypoints.first : nil }

    @discardableResult
    func addWaypoint(at coordinate: CLLocationCoordinate2D, title: String? = nil,
                     snapToRoad: Bool = false) -> UUID {
        let id = UUID()
        let initialTitle = title ?? "Stop \(waypoints.count)"
        waypoints.append(MapWaypoint(id: id, coordinate: coordinate, title: initialTitle))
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
                              replaceDestination: Bool = false, snapToRoad: Bool = true) -> UUID {
        recordWaypointEdit()
        let previousEnd = waypoints.last.flatMap { $0.id == draftStart?.id ? nil : $0 }
        if replaceDestination, let previousEnd {
            waypoints.removeLast()
            manualPins.removeValue(forKey: previousEnd.id)
        }
        let id = addWaypoint(at: coordinate, title: title, snapToRoad: snapToRoad)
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
        waypoints[index] = MapWaypoint(id: id, coordinate: coordinate,
                                       title: waypoint.title, names: waypoint.names,
                                        plannedDwellSeconds: waypoint.plannedDwellSeconds, managedWaypointID: waypoint.managedWaypointID)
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
        let initialTitle = initial.title
        let requestedCoordinate = manualPins[id] ?? initial.coordinate
        let resolved = await suggestedStopNames(at: requestedCoordinate,
                                                preservingTitle: preservingTitle ? initialTitle : nil)
        guard !Task.isCancelled, let index = waypoints.firstIndex(where: { $0.id == id }),
              waypoints[index].title == initialTitle, waypoints[index].names == initial.names else { return }
        let current = waypoints[index]
        let currentPin = manualPins[id] ?? current.coordinate
        guard currentPin.latitude == requestedCoordinate.latitude,
              currentPin.longitude == requestedCoordinate.longitude else { return }
        waypoints[index] = MapWaypoint(id: id, coordinate: current.coordinate,
                                        title: resolved?.title ?? fallback, names: resolved?.names ?? [:],
                                        plannedDwellSeconds: current.plannedDwellSeconds, managedWaypointID: current.managedWaypointID)
    }

    /// Used by manual map pins and Regular automatic endpoints.
    /// OSM features keep their priority; reverse geocoding uses street-first naming.
    func suggestedStopName(at coordinate: CLLocationCoordinate2D,
                           reverseGeocodingOrder: ReverseGeocodingOrder = .streetFirst) async -> String? {
        await suggestedStopNames(at: coordinate, reverseGeocodingOrder: reverseGeocodingOrder)?.title
    }

    func suggestedStopNames(at coordinate: CLLocationCoordinate2D,
                            reverseGeocodingOrder: ReverseGeocodingOrder = .streetFirst,
                            preservingTitle: String? = nil) async -> MultilingualStopName? {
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
        let osm = try? await ScreenAwake.during {
            try await osmFeatureProvider.stopNames(near: GeoCoordinate(coordinate))
        }
        if let label = accepted(osm) { return label }
        guard !Task.isCancelled else { return nil }
        let address = await addressResolver.addresses(at: coordinate, order: reverseGeocodingOrder)
        return accepted(address) ?? MultilingualStopName(names: [:], defaultTitle: preservingTitle)
    }

    /// Suggests a route name from dominant roads, neighbourhood, destination, or route number.
    func suggestedRouteName(showsProgress: Bool = true) async -> RouteNameSuggestion? {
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
        var names = waypoint.names
        for (language, value) in overrides {
            let key = language.lowercased()
            guard key != "default", !key.isEmpty else { continue }
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            names[key] = cleaned.isEmpty ? nil : cleaned
        }
        names["default"] = displayTitle
        let dwell = max(0, plannedDwellSeconds ?? waypoint.plannedDwellSeconds)
        let sharedID = managedWaypointID ?? waypoint.managedWaypointID
        guard displayTitle != waypoint.title || names != waypoint.names || dwell != waypoint.plannedDwellSeconds ||
                sharedID != waypoint.managedWaypointID else { return }
        recordWaypointEdit()
        if savedRoute != nil || loadedPreset != nil {
            savedRoute = nil
            saveMessage = nil
        }
        waypoints[index] = MapWaypoint(id: waypoint.id, coordinate: waypoint.coordinate,
                                        title: displayTitle, names: names, plannedDwellSeconds: dwell, managedWaypointID: sharedID)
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
                          replacingDestination: Bool) -> UUID? {
        guard loadedPreset != nil, waypoints.count >= 2 else { return nil }
        recordWaypointEdit()
        let id = UUID()
        let index = waypoints.count - 1
        let point = MapWaypoint(id: id, coordinate: coordinate,
                                title: title ?? (replacingDestination ? "Destination" : "Stop \(index)"))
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

    func reverseEditedRoute() {
        guard protectsRouteEndpoints, waypoints.count >= 2 else { return }
        if let savedRoute {
            loadSavedRoute(savedRoute, reversed: !isLoadedReverse)
        } else {
            recordWaypointEdit()
            waypoints.reverse()
            isLoadedReverse.toggle()
            invalidateEditedRoute()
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
        if !keepsGeometry {
            manualCalculatedRouteID = nil
            manualCalculatedWaypointIDs = Array(manualCalculatedWaypointIDs.prefix(while: unchangedIDs.contains))
            legCache = legCache.filter { unchangedIDs.contains($0.key.from) && unchangedIDs.contains($0.key.to) }
            invalidateEditedRoute()
        }
        savedRoute = previous.savedRoute
        if !keepsGeometry, let savedRoute,
           let direction = isLoadedReverse ? savedRoute.reverseDirection : savedRoute.forwardDirection {
            _ = restoreSavedGeometry(direction)
        }
    }

    private func recordWaypointEdit() {
        waypointUndoStack.append(WaypointEditState(waypoints: waypoints,
                                                   manualPins: manualPins,
                                                   hasStart: hasSetDefaultStart,
                                                   usesManualSnapping: manualRoadSnappingEnabled,
                                                   isReverse: isLoadedReverse,
                                                   savedRoute: savedRoute))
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
    func insertGeneratedRouteStop(at coordinate: CLLocationCoordinate2D, title: String?) -> UUID? {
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
        let point = MapWaypoint(coordinate: coordinate, title: title ?? "Stop \(index)")
        waypoints.insert(point, at: index)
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

    /// Builds a drivable corridor, fetches nearby OSM features, places stops along it, then names them:
    /// OSM name first, otherwise a reverse-geocoded address. Titles are made unique within the route.
    /// The interval is a minimum spacing: stops only go at real features, so a rural road may have long gaps.
    /// If the OSM server cannot be reached at all, stops are placed at the interval and named from addresses.
    ///
    /// In `.roadTrip` mode stops are spaced by drive time (`tripHours`) instead; see `generateRoadTripStops`.
    /// Unless `skipModePrompt` is true, a regular route over an hour, or a road trip under 50 km, stops here with
    /// `modeSuggestion` set so the screen can ask whether to switch.
    func generateAutomaticRoute(from origin: CLLocationCoordinate2D,
                                to destination: CLLocationCoordinate2D,
                                destinationTitle: String?,
                                destinationNames: [String: String] = [:],
                                stopInterval: CLLocationDistance,
                                expressMode: Bool,
                                useDefaultSpacingAfterOSMFailure: Bool = false,
                                stopMode: AutomaticStopMode = .regular,
                                tripHours: Double = 2,
                                skipModePrompt: Bool = false) async -> CLLocationDistance? {
        guard stopInterval > 0 else {
            errorMessage = "Choose a stop interval greater than zero."
            return nil
        }

        errorMessage = nil
        modeSuggestion = nil
        saveMessage = "Finding a driving route and generating stops…"
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination))
        request.transportType = .automobile
        request.highwayPreference = expressMode ? .any : .avoid
        request.requestsAlternateRoutes = false

        do {
            let response = try await MKDirections(request: request).calculate()
            guard !Task.isCancelled else { return nil }
            guard let route = response.routes.first else {
                throw RouteError.noRouteFound
            }
            let coordinates = Self.coordinates(in: route.polyline)
            guard coordinates.count >= 2 else {
                throw RouteError.noRouteFound
            }

            let geometry = RouteGeometry(
                vertices: coordinates.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) },
                legEndVertexIndices: []
            )
            guard geometry.totalLength > 0 else { throw RouteError.noRouteFound }

            if !skipModePrompt {
                if stopMode == .regular, route.expectedTravelTime > Self.roadTripSuggestionTime {
                    modeSuggestion = ModeSuggestion(suggested: .roadTrip, distance: route.distance,
                                                    travelTime: route.expectedTravelTime)
                } else if stopMode == .roadTrip, route.distance < Self.roadTripMinimumDistance {
                    modeSuggestion = ModeSuggestion(suggested: .regular, distance: route.distance,
                                                    travelTime: route.expectedTravelTime)
                }
                if modeSuggestion != nil {
                    saveMessage = nil
                    return nil
                }
            }

            if stopMode == .roadTrip {
                return await generateRoadTripStops(route: route, geometry: geometry, origin: origin,
                                                   destination: destination, destinationTitle: destinationTitle,
                                                   destinationNames: destinationNames, hours: tripHours, expressMode: expressMode,
                                                   useDefaultSpacingAfterOSMFailure: useDefaultSpacingAfterOSMFailure)
            }

            saveMessage = "Loading nearby OSM stops and highway features…"
            shouldOfferOSMRetry = false
            var features: [StopFeature] = []
            var highwayWays: [HighwayWay] = []
            var notes: [String] = []
            var onlineDataFailed = false
            do {
                let osm = try await ScreenAwake.during {
                    try await osmFeatureProvider.features(for: geometry)
                }
                features = osm.features
                highwayWays = osm.highwayWays
                if !osm.degradedRanges.isEmpty {
                    notes.append("Online place data was unavailable for part of this route, so that stretch may have fewer stops.")
                }
            } catch {
                if Task.isCancelled { return nil }
                onlineDataFailed = true
                shouldOfferOSMRetry = true
                guard useDefaultSpacingAfterOSMFailure else {
                    errorMessage = "OSM stop data could not be fetched. Choose whether to retry or continue with default stop spacing."
                    saveMessage = nil
                    return nil
                }
                notes.append("Online place data was unavailable, so stops are placed at the interval and named from addresses.")
            }
            guard !Task.isCancelled else { return nil }

            let placement = StopPlacementService.generate(
                geometry: geometry,
                interval: stopInterval,
                features: features,
                highwayWays: highwayWays,
                expressMode: expressMode,
                addressFallback: onlineDataFailed
            )

            guard let generated = await makeWaypoints(
                from: placement.stops,
                origin: origin,
                destination: destination,
                destinationTitle: destinationTitle,
                destinationNames: destinationNames,
                reverseGeocodingOrder: .streetFirst
            ) else { return nil }

            applyGeneratedWaypoints(generated, expressMode: expressMode)

            var message = "Generated \(max(generated.count - 2, 0)) stops"
            if placement.wasAdjusted {
                message += ". Minimum spacing adjusted from \(Self.formatDistance(placement.requestedInterval)) to "
                    + "\(Self.formatDistance(placement.effectiveInterval)) to stay within "
                    + "\(StopPlacementService.targetStops) stops."
            } else {
                message += " with at least \(Self.formatDistance(placement.effectiveInterval)) between stops."
            }
            if !notes.isEmpty { message += " " + notes.joined(separator: " ") }
            saveMessage = message + " Calculating estimates…"
            return placement.effectiveInterval
        } catch {
            if Task.isCancelled { return nil }
            errorMessage = "Could not generate route: \(error.localizedDescription)"
            saveMessage = nil
            return nil
        }
    }

    private func applyGeneratedWaypoints(_ generated: [MapWaypoint], expressMode: Bool) {
        waypointUndoStack.removeAll()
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

    func dismissModeSuggestion() {
        modeSuggestion = nil
    }

    private static func tripTooLongMessage(hours: Double) -> String {
        let hoursText = "\(Int(hours.rounded())) h"
        if hours < 2 { return "Route too long for the \(hoursText) setting. Try 2 h." }
        if hours < 4 { return "Route too long for the \(hoursText) setting. Try 4 h." }
        return "Route too long for Road Trip mode."
    }

    /// Road Trip stops: spaced by drive time, at places, then chains and rest stops, then attractions.
    /// Same flow as the regular path: fetch candidates (retry or continue with timed address stops if the
    /// OSM server fails), place, name, then replace the waypoints.
    private func generateRoadTripStops(route: MKRoute, geometry: RouteGeometry,
                                       origin: CLLocationCoordinate2D, destination: CLLocationCoordinate2D,
                                       destinationTitle: String?, destinationNames: [String: String],
                                       hours: Double, expressMode: Bool,
                                       useDefaultSpacingAfterOSMFailure: Bool) async -> CLLocationDistance? {
        if StopPlacementService.isTripCertainlyTooLong(expectedTravelTime: route.expectedTravelTime, hours: hours) {
            errorMessage = Self.tripTooLongMessage(hours: hours)
            saveMessage = nil
            return nil
        }

        saveMessage = "Loading towns, rest stops and attractions…"
        shouldOfferOSMRetry = false
        var features: [StopFeature] = []
        var notes: [String] = []
        do {
            let osm = try await ScreenAwake.during {
                try await osmFeatureProvider.tripFeatures(for: geometry, chainWikidataIDs: Self.preferredChainWikidataIDs)
            }
            features = osm.features
            if !osm.degradedRanges.isEmpty {
                notes.append("Online place data was unavailable for part of this route, so that stretch uses addresses.")
            }
        } catch {
            if Task.isCancelled { return nil }
            shouldOfferOSMRetry = true
            guard useDefaultSpacingAfterOSMFailure else {
                errorMessage = "OSM place data could not be fetched. Choose whether to retry or continue with evenly timed stops."
                saveMessage = nil
                return nil
            }
            notes.append("Online place data was unavailable, so stops are placed at the time interval and named from addresses.")
        }
        guard !Task.isCancelled else { return nil }

        switch StopPlacementService.generateTrip(geometry: geometry, expectedTravelTime: route.expectedTravelTime,
                                                 hours: hours, features: features) {
        case .failure:
            errorMessage = Self.tripTooLongMessage(hours: hours)
            saveMessage = nil
            return nil
        case .success(let placement):
            guard let generated = await makeWaypoints(
                from: placement.stops,
                origin: origin,
                destination: destination,
                destinationTitle: destinationTitle,
                destinationNames: destinationNames,
                reverseGeocodingOrder: .municipalityFirst
            ) else { return nil }
            applyGeneratedWaypoints(generated, expressMode: expressMode)
            var message = "Generated \(max(generated.count - 2, 0)) road trip stops, at least \(Int(hours.rounded())) h apart."
            if !notes.isEmpty { message += " " + notes.joined(separator: " ") }
            saveMessage = message + " Calculating estimates…"
            return placement.effectiveInterval
        }
    }

    /// Turns placed stops into waypoints.
    /// - Origin and destination use the same nearby-feature/address naming as other stops.
    /// - Feature names follow StopPlacementService's priority (bus stop, cross street, landmark, exit).
    /// - Unnamed stops are reverse-geocoded; if that fails they remain as "Stop X".
    /// - Finally titles are made unique (later duplicates get a km marker).
    private func makeWaypoints(from placed: [PlacedStop],
                               origin: CLLocationCoordinate2D,
                               destination: CLLocationCoordinate2D,
                               destinationTitle: String?,
                               destinationNames: [String: String],
                               reverseGeocodingOrder: ReverseGeocodingOrder) async -> [MapWaypoint]? {
        struct Draft {
            var title: String?
            var names: [String: String]
            var coordinate: CLLocationCoordinate2D
            var chainage: Double
        }
        var drafts: [Draft] = []
        let addressCount = placed.dropFirst().dropLast().count
        var addressesDone = 0

        for (index, stop) in placed.enumerated() {
            let coordinate = CLLocationCoordinate2D(latitude: stop.coordinate.latitude,
                                                    longitude: stop.coordinate.longitude)
            if index == 0 {
                let label = await suggestedStopNames(at: origin, reverseGeocodingOrder: reverseGeocodingOrder)
                guard !Task.isCancelled else { return nil }
                drafts.append(Draft(title: label?.title ?? "Stop 1", names: label?.names ?? [:],
                                    coordinate: origin, chainage: stop.chainage))
            } else if index == placed.count - 1 {
                var label = MultilingualStopName(names: destinationNames, defaultTitle: destinationTitle)
                // A selected title without localized variants can still be enriched
                // when the naming source identifies the same name.
                if label == nil || destinationNames.isEmpty {
                    label = await suggestedStopNames(at: destination, reverseGeocodingOrder: reverseGeocodingOrder,
                                                     preservingTitle: destinationTitle)
                }
                guard !Task.isCancelled else { return nil }
                drafts.append(Draft(title: label?.title ?? "Destination", names: label?.names ?? [:],
                                    coordinate: destination, chainage: stop.chainage))
            } else {
                addressesDone += 1
                saveMessage = "Naming stops (\(addressesDone) of \(addressCount))…"
                var label = MultilingualStopName(names: stop.names,
                    defaultTitle: StopNaming.title(name: stop.name, detail: stop.detail))
                if label == nil {
                    label = await addressResolver.addresses(at: coordinate, order: reverseGeocodingOrder)
                }
                guard !Task.isCancelled else { return nil }
                drafts.append(Draft(title: label?.title, names: label?.names ?? [:],
                                    coordinate: coordinate, chainage: stop.chainage))
            }
        }

        var items: [(title: String, chainage: Double)] = []
        for (index, draft) in drafts.enumerated() {
            items.append((title: draft.title ?? "Stop \(index)", chainage: draft.chainage))
        }
        let titles = StopNaming.makeUnique(items)
        return drafts.enumerated().map { index, draft in
            let changed = titles[index] != items[index].title
            var names = draft.names
            if changed {
                let suffix = String(titles[index].dropFirst(items[index].title.count))
                names = names.mapValues { $0 + suffix }
            }
            return MapWaypoint(coordinate: draft.coordinate, title: titles[index], names: names)
        }
    }

    private static func formatDistance(_ meters: Double) -> String {
        meters >= 1_000 ? String(format: "%.1f km", meters / 1_000) : "\(Int(meters.rounded())) m"
    }

    func loadSavedRoute(_ route: SavedRoute, reversed: Bool = false) {
        waypointUndoStack.removeAll()
        protectsRouteEndpoints = true
        loadedPreset = route
        avoidHighwaysForCurrentRoute = route.avoidHighways
        isLoadedReverse = reversed
        let direction = reversed ? route.reverseDirection : route.forwardDirection
        let savedWaypoints = direction?.waypoints ?? Array(route.waypoints.reversed())
        waypoints = savedWaypoints.map {
            MapWaypoint(
                id: $0.id,
                coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                title: $0.title,
                names: $0.names,
                plannedDwellSeconds: $0.plannedDwellSeconds, managedWaypointID: $0.managedWaypointID
            )
        }
        manualRoadSnappingEnabled = route.manualRoadSnapping || (reversed && direction == nil)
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

        if let direction, restoreSavedGeometry(direction) {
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

    func saveRoute(routeNumber: String, name: String, color: SavedRouteColor,
                   localizedNames: [String: String]? = nil) async {
        guard !isSavingRoute, !isRefreshingRoute else { return }
        let trimmedNumber = routeNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNumber.isEmpty, !trimmedName.isEmpty, hasCompleteRoute else { return }

        do { _ = try navigationSnapshot(plannedDeparture: .now) }
        catch {
            saveMessage = "Could not save route: invalid route geometry. \(error.localizedDescription)"
            return
        }
        isSavingRoute = true
        defer { isSavingRoute = false }
        let revision = routeTaskID
        let generation = cacheGeneration
        let sourceWaypoints = waypoints
        let sourceLegs = legs
        let previousRoute = savedRoute ?? loadedPreset
        let wasReverse = isLoadedReverse && previousRoute != nil
        let departure = calculatedStartETA ?? Date()
        var elapsed: TimeInterval = 0
        var savedWaypoints: [SavedWaypoint] = []
        for (index, waypoint) in waypoints.enumerated() {
            let legTime: TimeInterval?
            if index == 0 {
                legTime = nil
            } else {
                guard let estimatedTime = estimatedLegTime(at: index) else { return }
                legTime = estimatedTime
                elapsed += estimatedTime
            }
            savedWaypoints.append(SavedWaypoint(
                id: waypoint.id,
                coordinate: waypoint.coordinate,
                title: waypoint.title,
                travelTimeFromPrevious: legTime,
                estimatedArrival: departure.addingTimeInterval(elapsed),
                names: waypoint.names, plannedDwellSeconds: waypoint.plannedDwellSeconds,
                requestedCoordinate: manualPins[waypoint.id].map(SavedCoordinate.init),
                managedWaypointID: waypoint.managedWaypointID
            ))
            if index > 0 { elapsed += TimeInterval(waypoint.plannedDwellSeconds) }
        }

        var routeCoordinates: [SavedCoordinate] = []
        for leg in legs {
            let pointCount = leg.polyline.pointCount
            guard pointCount >= 2 else { continue }
            let points = leg.polyline.points()
            for index in 0..<pointCount {
                let coordinate = points[index].coordinate
                if let previous = routeCoordinates.last {
                    let previousLocation = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                    let currentLocation = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                    if previousLocation.distance(from: currentLocation) < 1 { continue }
                }
                routeCoordinates.append(SavedCoordinate(coordinate))
            }
        }
        guard routeCoordinates.count >= 2 else {
            saveMessage = "Could not save route: route geometry is unavailable."
            return
        }

        let current = SavedRouteDirection(waypoints: savedWaypoints, polyline: routeCoordinates,
                                          drivingLegs: sourceLegs.map { SavedDrivingLeg($0) },
                                          reviewStopIDs: wasReverse ? (previousRoute?.reverseDirection?.reviewStopIDs ?? []) : [])
        var forward = current
        var reverse: SavedRouteDirection?
        var reverseFailure: String?
        if wasReverse, let previousRoute {
            // Saving an existing reverse direction must not replace the canonical forward alignment.
            forward = previousRoute.forwardDirection
            reverse = current
        } else {
            saveMessage = "Calculating reverse alignment and matching stops…"
            do {
                reverse = try await buildReverseDirection(
                    from: sourceWaypoints, forwardLegs: sourceLegs,
                    previousWaypoints: previousRoute?.reverseDirection?.waypoints ?? [])
            } catch {
                if Task.isCancelled { return }
                reverseFailure = error.localizedDescription
            }
        }
        guard !Task.isCancelled, revision == routeTaskID, generation == cacheGeneration,
              zip(sourceWaypoints, waypoints).allSatisfy({ old, current in
                  old.title == current.title && old.names == current.names &&
                      old.plannedDwellSeconds == current.plannedDwellSeconds && old.managedWaypointID == current.managedWaypointID
              }) else {
            saveMessage = "Route changed during saving. Save again."
            return
        }
        let route = SavedRoute(
            id: previousRoute?.id ?? UUID(),
            routeNumber: trimmedNumber,
            name: trimmedName,
            color: color,
            savedAt: Date(),
            waypoints: forward.waypoints,
            polyline: forward.polyline,
            manualRoadSnapping: manualRoadSnappingEnabled,
            drivingLegs: forward.drivingLegs,
            reverseDirection: reverse,
            reverseFailure: reverseFailure,
            avoidHighways: avoidHighwaysForCurrentRoute,
            names: localizedNames ?? previousRoute?.names ?? [:],
            spokenNames: previousRoute?.spokenNames ?? [:]
        )
        do {
            let route = try SavedRouteStore.append(route)
            fixedGeometryRouteID = routeTaskID
            savedRoute = route
            if loadedPreset != nil {
                loadedPreset = route
                waypointUndoStack.removeAll()
            }
            isLoadedReverse = wasReverse && reverse != nil && forward.waypoints.first?.id != waypoints.first?.id
            if let reverse {
                let count = reverse.reviewStopIDs.count
                saveMessage = count == 0
                    ? "Saved both directions of route \(trimmedNumber)."
                    : "Saved both directions of route \(trimmedNumber). \(count) reverse stops need review."
            } else {
                saveMessage = "Forward route \(trimmedNumber) saved. Reverse unavailable: \(reverseFailure ?? "Unknown error"). Save again to retry."
            }
        } catch {
            saveMessage = "Could not save route: \(error.localizedDescription)"
        }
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
        avoidHighwaysForCurrentRoute = false
        fixedGeometryRouteID = nil
        manualRoadSnappingEnabled = false
        manualPins.removeAll()
        manualCalculatedRouteID = nil
        manualCalculatedWaypointIDs.removeAll()
        waypoints.removeAll()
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

    func updateRoute(refreshAllLegs: Bool = false) async {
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

        for pair in pairsToFetch {
            while true {
                do {
                    if manualBuild {
                        let inputs = waypoints.map { waypoint in
                            MapWaypoint(id: waypoint.id, coordinate: manualPins[waypoint.id] ?? waypoint.coordinate,
                                        title: waypoint.title, names: waypoint.names,
                                        plannedDwellSeconds: waypoint.plannedDwellSeconds, managedWaypointID: waypoint.managedWaypointID)
                        }
                        let result = try await buildIncrementalManualRoute(inputs, reusePrefix: !refreshAllLegs)
                        guard !Task.isCancelled, generation == cacheGeneration,
                              calculatingRouteID == routeTaskID else { return }
                        let originalCoordinates = Dictionary(uniqueKeysWithValues: inputs.map { ($0.id, $0.coordinate) })
                        // Keep any title changes that arrived while the request was in flight.
                        waypoints = waypoints.map { waypoint in
                            MapWaypoint(id: waypoint.id,
                                        coordinate: result.snapped[waypoint.id] ?? originalCoordinates[waypoint.id] ?? waypoint.coordinate,
                                        title: waypoint.title, names: waypoint.names,
                                        plannedDwellSeconds: waypoint.plannedDwellSeconds, managedWaypointID: waypoint.managedWaypointID)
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

    /// Independently route the opposite direction, using the forward stops as logical
    /// reference points, not mandatory destinations unless no reliable projection exists.
    func buildReverseDirection(from forward: [MapWaypoint], forwardLegs: [DrivingLeg],
                               previousWaypoints: [SavedWaypoint] = []) async throws -> SavedRouteDirection {
        guard forward.count >= 2, forwardLegs.count == forward.count - 1 else {
            throw ReverseRoutePlanner.PlanningError.invalidCorridor
        }
        let reversed = Array(forward.reversed())
        let forwardGeometry = forwardLegs.map { leg in
            RouteGeometry(vertices: Self.coordinates(in: leg.polyline).map { GeoCoordinate($0) },
                          legEndVertexIndices: [])
        }
        func oppositeBearings(at index: Int) -> [Double] {
            let original = forward.count - 1 - index
            var bearings: [Double] = []
            if original > 0 {
                let g = forwardGeometry[original - 1]
                if g.totalLength > 0 { bearings.append(g.bearing(atChainage: max(0, g.totalLength - 1)) + 180) }
            }
            if original < forwardGeometry.count {
                let g = forwardGeometry[original]
                if g.totalLength > 0 { bearings.append(g.bearing(atChainage: min(1, g.totalLength)) + 180) }
            }
            return bearings
        }
        let plan = try await ReverseRoutePlanner.plan(count: reversed.count) { start, end in
            let through = try await self.fetchLeg(from: reversed[start], to: reversed[end])
            let geometry = RouteGeometry(
                vertices: Self.coordinates(in: through.polyline).map { GeoCoordinate($0) }, legEndVertexIndices: [])
            guard geometry.vertices.count >= 2, geometry.vertices.allSatisfy(\.isValidForNavigation),
                  geometry.totalLength.isFinite, geometry.totalLength > 0,
                  through.distance.isFinite, through.distance > 0,
                  through.travelTime.isFinite, through.travelTime >= 0 else {
                throw ReverseRoutePlanner.PlanningError.invalidCorridor
            }
            var candidatesByStop: [[ReverseRoutePlanner.Candidate]] = []
            for index in (start + 1)..<end {
                let bearings = oppositeBearings(at: index)
                let stopCoordinate = GeoCoordinate(reversed[index].coordinate)
                let projections = geometry.candidates(near: stopCoordinate, maxDistance: 60)
                var stopCandidates: [ReverseRoutePlanner.Candidate] = []
                for projection in projections {
                    var headingError = 180.0
                    for bearing in bearings {
                        let normalizedDifference = abs(
                            (projection.segmentBearing - bearing + 720)
                                .truncatingRemainder(dividingBy: 360) - 180
                        )
                        headingError = min(headingError, 180 - normalizedDifference)
                    }
                    let candidate = ReverseRoutePlanner.Candidate(
                        chainage: projection.chainage,
                        distance: projection.distance,
                        headingError: headingError
                    )
                    stopCandidates.append(candidate)
                }
                candidatesByStop.append(stopCandidates)
            }
            return ReverseRoutePlanner.Corridor(length: geometry.totalLength, candidates: candidatesByStop,
                                                payload: through)
        }

        var coordinates = reversed.map(\.coordinate)
        var built: [DrivingLeg] = []
        for section in plan.sections {
            let through = section.payload
            let geometry = RouteGeometry(
                vertices: Self.coordinates(in: through.polyline).map { GeoCoordinate($0) }, legEndVertexIndices: [])
            for index in section.start..<section.end {
                let local = index - section.start
                let lower = section.chainages[local]
                let upper = section.chainages[local + 1]
                // Only projected interior stops move. Mandatory anchors remain at the reference location.
                if index > section.start { coordinates[index] = geometry.coordinate(atChainage: lower).clCoordinate }
                let key = LegKey(from: reversed[index].id, to: reversed[index + 1].id)
                if section.end - section.start == 1 {
                    built.append(DrivingLeg(key: key, polyline: through.polyline,
                                            distance: through.distance, travelTime: through.travelTime))
                } else {
                    var vertices = [geometry.coordinate(atChainage: lower)]
                    for (vertex, chainage) in zip(geometry.vertices, geometry.cumulativeDistance)
                        where chainage > lower && chainage < upper { vertices.append(vertex) }
                    vertices.append(geometry.coordinate(atChainage: upper))
                    let points: [CLLocationCoordinate2D] = vertices.map { vertex in
                        vertex.clCoordinate
                    }
                    let fraction = (upper - lower) / geometry.totalLength
                    built.append(DrivingLeg(key: key, polyline: MKPolyline(coordinates: points, count: points.count),
                                            distance: through.distance * fraction, travelTime: through.travelTime * fraction))
                }
            }
        }
        let departure = Date()
        var elapsed = 0.0
        let previousDwells = Dictionary(previousWaypoints.map { ($0.id, $0.plannedDwellSeconds) },
                                        uniquingKeysWith: { first, _ in first })
        let savedStops = reversed.enumerated().map { index, stop in
            let time = index == 0 ? nil : built[index - 1].travelTime
            elapsed += time ?? 0
            let dwell = previousDwells[stop.id] ?? 0
            let arrival = departure.addingTimeInterval(elapsed)
            if index > 0 { elapsed += TimeInterval(dwell) }
            return SavedWaypoint(id: stop.id, coordinate: coordinates[index], title: stop.title,
                                 travelTimeFromPrevious: time, estimatedArrival: arrival,
                                 names: stop.names, plannedDwellSeconds: dwell, managedWaypointID: stop.managedWaypointID)
        }
        let savedLegs = built.map { SavedDrivingLeg($0) }
        let result = SavedRouteDirection(waypoints: savedStops,
            polyline: built.flatMap { Self.coordinates(in: $0.polyline).map { SavedCoordinate($0) } },
            drivingLegs: savedLegs,
            reviewStopIDs: plan.reviewIndices.sorted().map { reversed[$0].id })

        // Reuse the same validation as loading a persisted forward direction.
        let validator = RouteViewModel()
        validator.waypoints = savedStops.map {
            MapWaypoint(id: $0.id, coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                        title: $0.title, names: $0.names)
        }
        guard validator.restoreSavedGeometry(result) else {
            throw ReverseRoutePlanner.PlanningError.invalidCorridor
        }
        return result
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
            if let corrected = try await correctedManualPair(from: a, via: b, to: next,
                                                             incoming: built.last!) {
                built.removeLast()
                built.append(contentsOf: corrected.legs)
                effective[effective.count - 1] = MapWaypoint(
                    id: b.id, coordinate: corrected.snapped[b.id] ?? b.coordinate,
                    title: b.title, names: b.names, plannedDwellSeconds: b.plannedDwellSeconds, managedWaypointID: b.managedWaypointID
                )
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

        let response = try await MKDirections(request: request).calculate()
        guard let route = response.routes.first else {
            throw RouteError.noRouteFound
        }
        return DrivingLeg(
            key: LegKey(from: start.id, to: end.id),
            polyline: route.polyline,
            distance: route.distance,
            travelTime: route.expectedTravelTime
        )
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

private enum RouteError: Error {
    case noRouteFound
}
