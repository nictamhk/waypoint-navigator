import MapKit
import NavigationCore

nonisolated func intermediateDwellDuration<Waypoint>(in waypoints: [Waypoint], seconds: KeyPath<Waypoint, Int>) -> TimeInterval {
    waypoints.dropFirst().dropLast().reduce(0) { total, waypoint in
        total + TimeInterval(max(0, waypoint[keyPath: seconds]))
    }
}

/// The locally saved form of a route being assembled in the map editor.
nonisolated struct SavedWaypoint: Codable, Sendable {
    let id: UUID
    let latitude: Double
    let longitude: Double
    let originalTitle: String?
    var stopLink: StopLink
    var stopIdentityID: Int64? { stopLink.identity?.id }
    var title: String? {
        if stopLink.overrides.contains("default") { return originalTitle }
        return stopLink.identity?.names["default"] ?? originalTitle
    }
    /// Estimated drive time from the previous waypoint; nil for the route origin.
    let travelTimeFromPrevious: TimeInterval?
    let estimatedArrival: Date?
    let plannedDwellSeconds: Int
    let managedWaypointID: UUID?
    let requestedCoordinate: SavedCoordinate?
    let isSelected: Bool
    /// Language code -> stop name, for bilingual announcements. "default" is the untagged name.
    /// Keep the underlying route data separate from the current canonical label.
    let originalNames: [String: String]
    var names: [String: String] { stopLink.displayNames(original: originalNames, title: originalTitle) }

    init(id: UUID, coordinate: CLLocationCoordinate2D, title: String?,
         travelTimeFromPrevious: TimeInterval?, estimatedArrival: Date?,
         names: [String: String] = [:], plannedDwellSeconds: Int = 0,
         requestedCoordinate: SavedCoordinate? = nil, managedWaypointID: UUID? = nil,
         isSelected: Bool = true, stopLink: StopLink = StopLink()) {
        self.id = id
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.originalTitle = title
        self.stopLink = stopLink
        self.travelTimeFromPrevious = travelTimeFromPrevious
        self.estimatedArrival = estimatedArrival
        self.plannedDwellSeconds = plannedDwellSeconds
        self.requestedCoordinate = requestedCoordinate
        self.managedWaypointID = managedWaypointID
        self.isSelected = isSelected
        self.originalNames = names
    }

    private enum CodingKeys: String, CodingKey {
        case id, latitude, longitude, travelTimeFromPrevious, estimatedArrival, plannedDwellSeconds, stopLink
        case originalTitle = "title", originalNames = "names"
        case requestedCoordinate, managedWaypointID, isSelected
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        latitude = try values.decode(Double.self, forKey: .latitude)
        longitude = try values.decode(Double.self, forKey: .longitude)
        originalTitle = try values.decodeIfPresent(String.self, forKey: .originalTitle)
        stopLink = try values.decodeIfPresent(StopLink.self, forKey: .stopLink) ?? StopLink()
        travelTimeFromPrevious = try values.decodeIfPresent(TimeInterval.self, forKey: .travelTimeFromPrevious)
        estimatedArrival = try values.decodeIfPresent(Date.self, forKey: .estimatedArrival)
        originalNames = try values.decodeIfPresent([String: String].self, forKey: .originalNames) ?? [:]
        plannedDwellSeconds = try values.decodeIfPresent(Int.self, forKey: .plannedDwellSeconds) ?? 0
        requestedCoordinate = try values.decodeIfPresent(SavedCoordinate.self, forKey: .requestedCoordinate)
        managedWaypointID = try values.decodeIfPresent(UUID.self, forKey: .managedWaypointID)
        // Older routes did not record how their stops were created. Keep them when routing the other direction.
        isSelected = try values.decodeIfPresent(Bool.self, forKey: .isSelected) ?? true
    }

    @MainActor var mapWaypoint: MapWaypoint {
        MapWaypoint(id: id, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                    title: originalTitle, names: originalNames, plannedDwellSeconds: plannedDwellSeconds,
                    managedWaypointID: managedWaypointID, isSelected: isSelected, stopLink: stopLink)
    }
}

nonisolated struct SavedCoordinate: Codable, Sendable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }
}

/// Preserve MapKit's original projected vertices without coordinate conversion or simplification.
nonisolated struct SavedMapPoint: Codable, Equatable, Sendable {
    let x: Double
    let y: Double

    init(_ point: MKMapPoint) {
        x = point.x
        y = point.y
    }

    var mapPoint: MKMapPoint { MKMapPoint(x: x, y: y) }
}

nonisolated struct SavedDrivingLeg: Codable, Equatable, Sendable {
    let fromWaypointID: UUID
    let toWaypointID: UUID
    let points: [SavedMapPoint]
    let distance: CLLocationDistance
    let travelTime: TimeInterval

    init(fromWaypointID: UUID, toWaypointID: UUID, points: [SavedMapPoint],
         distance: CLLocationDistance, travelTime: TimeInterval) {
        self.fromWaypointID = fromWaypointID
        self.toWaypointID = toWaypointID
        self.points = points
        self.distance = distance
        self.travelTime = travelTime
    }

    @MainActor init(_ leg: DrivingLeg) {
        fromWaypointID = leg.key.from
        toWaypointID = leg.key.to
        points = (0..<leg.polyline.pointCount).map { SavedMapPoint(leg.polyline.points()[$0]) }
        distance = leg.distance
        travelTime = leg.travelTime
    }

    @MainActor func restore() -> DrivingLeg? {
        guard points.count >= 2, distance.isFinite, distance >= 0,
              travelTime.isFinite, travelTime >= 0,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite &&
                  CLLocationCoordinate2DIsValid($0.mapPoint.coordinate) }) else { return nil }
        let vertices = points.map(\.mapPoint)
        return DrivingLeg(key: LegKey(from: fromWaypointID, to: toWaypointID),
                          polyline: MKPolyline(points: vertices, count: vertices.count),
                          distance: distance, travelTime: travelTime)
    }
}

nonisolated struct SavedRouteColor: Codable, Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    static let blue = SavedRouteColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
}

/// How automatic stops are placed.
nonisolated enum AutomaticStopMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case regular = "Regular"
    case roadTrip = "Road Trip"
    var id: String { rawValue }
}

nonisolated struct AutomaticRouteOptions: Codable, Equatable, Sendable {
    let mode: AutomaticStopMode
    let stopInterval: CLLocationDistance
    let tripHours: Double
}

/// An independently routed direction. Only explicitly selected waypoints share IDs between directions.
nonisolated struct SavedRouteDirection: Codable, Sendable {
    let waypoints: [SavedWaypoint]
    let polyline: [SavedCoordinate]
    let drivingLegs: [SavedDrivingLeg]
    /// Stops that required mandatory routing rather than an unambiguous corridor projection.
    let reviewStopIDs: [UUID]
    var automaticOptions: AutomaticRouteOptions? = nil

    var destinationName: String? {
        guard let terminus = waypoints.last else { return nil }
        return [terminus.title, terminus.names["default"], terminus.names["en"], terminus.names["fr"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    var plannedDuration: TimeInterval? {
        let legCount = waypoints.count - 1
        guard legCount > 0 else { return nil }
        func total(_ times: [TimeInterval]) -> TimeInterval? {
            guard times.count == legCount, times.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            let sum = times.reduce(0, +)
            return sum.isFinite && sum > 0 ? sum : nil
        }
        guard let driveTime = total(drivingLegs.map(\.travelTime))
            ?? total(waypoints.dropFirst().compactMap(\.travelTimeFromPrevious)) else { return nil }
        return driveTime + intermediateDwellDuration(in: waypoints, seconds: \.plannedDwellSeconds)
    }
}

nonisolated struct SavedRoute: Codable, Identifiable, Sendable {
    var id: UUID
    var routeNumber: String
    var name: String
    var names: [String: String]
    var branchNames: BranchNames?
    var spokenNames: [String: String]
    var color: SavedRouteColor
    let savedAt: Date
    let waypoints: [SavedWaypoint]
    let polyline: [SavedCoordinate]
    /// Exact ordered geometry and timing metadata for each leg. Empty in legacy routes.
    let drivingLegs: [SavedDrivingLeg]
    /// Manual stops are projected onto directed through routes when recalculating.
    let manualRoadSnapping: Bool
    let reverseDirection: SavedRouteDirection?
    let reverseFailure: String?
    let avoidHighways: Bool
    let automaticOptions: AutomaticRouteOptions?

    var forwardDirection: SavedRouteDirection {
        SavedRouteDirection(waypoints: waypoints, polyline: polyline, drivingLegs: drivingLegs, reviewStopIDs: [],
                            automaticOptions: automaticOptions)
    }

    init(id: UUID = UUID(), routeNumber: String, name: String, color: SavedRouteColor,
         savedAt: Date = .now, waypoints: [SavedWaypoint], polyline: [SavedCoordinate],
         manualRoadSnapping: Bool = false, drivingLegs: [SavedDrivingLeg] = [],
         reverseDirection: SavedRouteDirection? = nil, reverseFailure: String? = nil,
         avoidHighways: Bool = false, names: [String: String] = [:], spokenNames: [String: String] = [:],
         automaticOptions: AutomaticRouteOptions? = nil, branchNames: BranchNames? = nil) {
        self.branchNames = branchNames
        self.id = id
        self.routeNumber = routeNumber
        self.name = name
        self.names = names
        self.spokenNames = spokenNames
        self.color = color
        self.savedAt = savedAt
        self.waypoints = waypoints
        self.polyline = polyline
        self.manualRoadSnapping = manualRoadSnapping
        self.drivingLegs = drivingLegs
        self.reverseDirection = reverseDirection
        self.reverseFailure = reverseFailure
        self.avoidHighways = avoidHighways
        self.automaticOptions = automaticOptions
    }

    private enum CodingKeys: String, CodingKey {
        case id, routeNumber, name, color, savedAt, waypoints, polyline, manualRoadSnapping, drivingLegs
        case branchNames, reverseDirection, reverseFailure, avoidHighways, names, spokenNames, automaticOptions
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        branchNames = try values.decodeIfPresent(BranchNames.self, forKey: .branchNames)
        routeNumber = try values.decodeIfPresent(String.self, forKey: .routeNumber) ?? ""
        name = try values.decode(String.self, forKey: .name)
        names = try values.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        spokenNames = try values.decodeIfPresent([String: String].self, forKey: .spokenNames) ?? [:]
        color = try values.decodeIfPresent(SavedRouteColor.self, forKey: .color) ?? .blue
        savedAt = try values.decodeIfPresent(Date.self, forKey: .savedAt) ?? .now
        waypoints = try values.decode([SavedWaypoint].self, forKey: .waypoints)
        polyline = try values.decodeIfPresent([SavedCoordinate].self, forKey: .polyline) ?? []
        manualRoadSnapping = try values.decodeIfPresent(Bool.self, forKey: .manualRoadSnapping) ?? false
        drivingLegs = try values.decodeIfPresent([SavedDrivingLeg].self, forKey: .drivingLegs) ?? []
        reverseDirection = try values.decodeIfPresent(SavedRouteDirection.self, forKey: .reverseDirection)
        reverseFailure = try values.decodeIfPresent(String.self, forKey: .reverseFailure)
        avoidHighways = try values.decodeIfPresent(Bool.self, forKey: .avoidHighways) ?? false
        automaticOptions = try values.decodeIfPresent(AutomaticRouteOptions.self, forKey: .automaticOptions)
    }
}

nonisolated struct RouteNumberParts {
    let prefix: String
    let digits: String
    let suffix: String

    static func sanitizedAffix(_ input: String) -> String {
        String(input.lazy.filter { $0.isASCII && $0.isLetter }.prefix(2)).uppercased()
    }

    init(_ value: String) {
        let characters = Array(value)
        digits = String(characters.filter(\.isNumber))
        if let first = characters.firstIndex(where: \.isNumber),
           let last = characters.lastIndex(where: \.isNumber) {
            prefix = String(characters[..<first].filter(\.isLetter)).uppercased()
            suffix = String(characters[(last + 1)...].filter(\.isLetter)).uppercased()
        } else {
            prefix = ""
            suffix = ""
        }
    }
}

enum SavedRouteStore {
    static func loadAll() throws -> [SavedRoute] { try RouteDatabase.local.loadAll() }

    @discardableResult
    static func append(_ route: SavedRoute) throws -> SavedRoute { try RouteDatabase.local.save(route) }

    static func delete(id: UUID) throws { try RouteDatabase.local.archive(id) }

    nonisolated static func sortedByRouteNumber(_ routes: [SavedRoute]) -> [SavedRoute] {
        routes.sorted { lhs, rhs in
            let lhsNumber = Int(String(lhs.routeNumber.filter(\.isNumber))) ?? Int.max
            let rhsNumber = Int(String(rhs.routeNumber.filter(\.isNumber))) ?? Int.max
            if lhsNumber != rhsNumber { return lhsNumber < rhsNumber }
            let numberOrder = lhs.routeNumber.localizedStandardCompare(rhs.routeNumber)
            if numberOrder != .orderedSame { return numberOrder == .orderedAscending }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

/// One tapped point on the map.
/// (Named MapWaypoint so it cannot clash with a Waypoint type in NavigationCore.)
struct MapWaypoint: Identifiable {
    let id: UUID
    let coordinate: CLLocationCoordinate2D
    let originalTitle: String?
    var stopLink: StopLink
    var stopIdentityID: Int64? { stopLink.identity?.id }
    var isCanonicalStop: Bool { stopLink.identity?.coordinate == GeoCoordinate(coordinate) }
    var title: String? {
        if stopLink.overrides.contains("default") { return originalTitle }
        return stopLink.identity?.names["default"] ?? originalTitle
    }
    /// Language code -> stop name ("default" = untagged name), filled for automatically generated stops.
    /// Explicit language overrides are recorded on the route occurrence.
    let originalNames: [String: String]
    var names: [String: String] { stopLink.displayNames(original: originalNames, title: originalTitle) }
    let plannedDwellSeconds: Int
    let managedWaypointID: UUID?
    let isSelected: Bool

    func at(_ coordinate: CLLocationCoordinate2D, selected: Bool? = nil) -> MapWaypoint {
        MapWaypoint(id: id, coordinate: coordinate, title: originalTitle, names: originalNames,
                    plannedDwellSeconds: plannedDwellSeconds, managedWaypointID: managedWaypointID,
                    isSelected: selected ?? isSelected, stopLink: stopLink)
    }

    init(id: UUID = UUID(), coordinate: CLLocationCoordinate2D, title: String? = nil,
         names: [String: String] = [:], plannedDwellSeconds: Int = 0, managedWaypointID: UUID? = nil,
         isSelected: Bool = true, stopLink: StopLink = StopLink()) {
        self.id = id
        self.coordinate = coordinate
        self.originalTitle = title
        self.stopLink = stopLink
        self.originalNames = names
        self.plannedDwellSeconds = plannedDwellSeconds
        self.managedWaypointID = managedWaypointID
        self.isSelected = isSelected
    }
}

/// Identifies one leg of the route: "from this waypoint to that waypoint".
struct LegKey: Hashable {
    let from: UUID
    let to: UUID
}

/// The driving route between two consecutive waypoints, as returned by Apple Maps.
struct DrivingLeg: Identifiable {
    let key: LegKey
    let polyline: MKPolyline
    let distance: CLLocationDistance   // metres
    let travelTime: TimeInterval       // seconds, includes expected traffic

    var id: LegKey { key }
}

/// How a marker is drawn, following the wireframe: START, numbered stops, END.
enum MarkerKind {
    case start
    case stop(Int)
    case end

    var isIntermediate: Bool {
        if case .stop = self { return true }
        return false
    }
}
