import MapKit

/// The locally saved form of a route being assembled in the map editor.
struct SavedWaypoint: Codable {
    let id: UUID
    let latitude: Double
    let longitude: Double
    let title: String?
    /// Estimated drive time from the previous waypoint; nil for the route origin.
    let travelTimeFromPrevious: TimeInterval?
    let estimatedArrival: Date?
    /// Language code -> stop name, for bilingual announcements. "default" is the untagged name.
    /// Empty for routes saved before this field existed, and for stops the user renamed.
    let names: [String: String]

    init(id: UUID, coordinate: CLLocationCoordinate2D, title: String?,
         travelTimeFromPrevious: TimeInterval?, estimatedArrival: Date?,
         names: [String: String] = [:]) {
        self.id = id
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.title = title
        self.travelTimeFromPrevious = travelTimeFromPrevious
        self.estimatedArrival = estimatedArrival
        self.names = names
    }

    private enum CodingKeys: String, CodingKey {
        case id, latitude, longitude, title, travelTimeFromPrevious, estimatedArrival, names
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        latitude = try values.decode(Double.self, forKey: .latitude)
        longitude = try values.decode(Double.self, forKey: .longitude)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        travelTimeFromPrevious = try values.decodeIfPresent(TimeInterval.self, forKey: .travelTimeFromPrevious)
        estimatedArrival = try values.decodeIfPresent(Date.self, forKey: .estimatedArrival)
        names = try values.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
    }
}

struct SavedCoordinate: Codable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }
}

/// Preserve MapKit's original projected vertices without coordinate conversion or simplification.
struct SavedMapPoint: Codable, Equatable {
    let x: Double
    let y: Double

    init(_ point: MKMapPoint) {
        x = point.x
        y = point.y
    }

    var mapPoint: MKMapPoint { MKMapPoint(x: x, y: y) }
}

struct SavedDrivingLeg: Codable, Equatable {
    let fromWaypointID: UUID
    let toWaypointID: UUID
    let points: [SavedMapPoint]
    let distance: CLLocationDistance
    let travelTime: TimeInterval

    init(_ leg: DrivingLeg) {
        fromWaypointID = leg.key.from
        toWaypointID = leg.key.to
        points = (0..<leg.polyline.pointCount).map { SavedMapPoint(leg.polyline.points()[$0]) }
        distance = leg.distance
        travelTime = leg.travelTime
    }

    func restore() -> DrivingLeg? {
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

struct SavedRouteColor: Codable, Equatable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    static let blue = SavedRouteColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
}

/// One independently routed direction, sharing logical waypoint IDs with its counterpart.
struct SavedRouteDirection: Codable {
    let waypoints: [SavedWaypoint]
    let polyline: [SavedCoordinate]
    let drivingLegs: [SavedDrivingLeg]
    /// Stops that required mandatory routing rather than an unambiguous corridor projection.
    let reviewStopIDs: [UUID]
}

struct SavedRoute: Codable, Identifiable {
    let id: UUID
    var routeNumber: String
    var name: String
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

    var forwardDirection: SavedRouteDirection {
        SavedRouteDirection(waypoints: waypoints, polyline: polyline, drivingLegs: drivingLegs, reviewStopIDs: [])
    }

    init(id: UUID = UUID(), routeNumber: String, name: String, color: SavedRouteColor,
         savedAt: Date = .now, waypoints: [SavedWaypoint], polyline: [SavedCoordinate],
         manualRoadSnapping: Bool = false, drivingLegs: [SavedDrivingLeg] = [],
         reverseDirection: SavedRouteDirection? = nil, reverseFailure: String? = nil,
         avoidHighways: Bool = false) {
        self.id = id
        self.routeNumber = routeNumber
        self.name = name
        self.color = color
        self.savedAt = savedAt
        self.waypoints = waypoints
        self.polyline = polyline
        self.manualRoadSnapping = manualRoadSnapping
        self.drivingLegs = drivingLegs
        self.reverseDirection = reverseDirection
        self.reverseFailure = reverseFailure
        self.avoidHighways = avoidHighways
    }

    private enum CodingKeys: String, CodingKey {
        case id, routeNumber, name, color, savedAt, waypoints, polyline, manualRoadSnapping, drivingLegs
        case reverseDirection, reverseFailure, avoidHighways
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        routeNumber = try values.decodeIfPresent(String.self, forKey: .routeNumber) ?? ""
        name = try values.decode(String.self, forKey: .name)
        color = try values.decodeIfPresent(SavedRouteColor.self, forKey: .color) ?? .blue
        savedAt = try values.decodeIfPresent(Date.self, forKey: .savedAt) ?? .now
        waypoints = try values.decode([SavedWaypoint].self, forKey: .waypoints)
        polyline = try values.decodeIfPresent([SavedCoordinate].self, forKey: .polyline) ?? []
        manualRoadSnapping = try values.decodeIfPresent(Bool.self, forKey: .manualRoadSnapping) ?? false
        drivingLegs = try values.decodeIfPresent([SavedDrivingLeg].self, forKey: .drivingLegs) ?? []
        reverseDirection = try values.decodeIfPresent(SavedRouteDirection.self, forKey: .reverseDirection)
        reverseFailure = try values.decodeIfPresent(String.self, forKey: .reverseFailure)
        avoidHighways = try values.decodeIfPresent(Bool.self, forKey: .avoidHighways) ?? false
    }
}

/// Small local JSON store for routes finalized in the current prototype.
enum SavedRouteStore {
    private static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("saved-routes.json")
    }

    static func loadAll() throws -> [SavedRoute] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode([SavedRoute].self, from: Data(contentsOf: fileURL))
    }

    static func append(_ route: SavedRoute) throws {
        let routes = try loadAll().filter { $0.routeNumber.caseInsensitiveCompare(route.routeNumber) != .orderedSame }
        let updatedRoutes = routes + [route]
        let data = try JSONEncoder().encode(updatedRoutes)
        try data.write(to: fileURL, options: .atomic)
    }

    static func delete(id: UUID) throws {
        let updatedRoutes = try loadAll().filter { $0.id != id }
        let data = try JSONEncoder().encode(updatedRoutes)
        try data.write(to: fileURL, options: .atomic)
    }

    static func sortedByRouteNumber(_ routes: [SavedRoute]) -> [SavedRoute] {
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
    let title: String?
    /// Language code -> stop name ("default" = untagged name), filled for automatically generated stops.
    /// Renaming a stop by hand clears it, because the typed title then replaces every language.
    let names: [String: String]

    init(id: UUID = UUID(), coordinate: CLLocationCoordinate2D, title: String? = nil,
         names: [String: String] = [:]) {
        self.id = id
        self.coordinate = coordinate
        self.title = title
        self.names = names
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
}
