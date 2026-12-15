import Foundation

/// Feature classes understood by automatic stop placement.
public enum StopFeatureKind: String, Codable, Sendable, Equatable, Hashable {
    case busStop
    case trainMetroStation
    /// Major tier: a signalized junction, or a junction with a trunk/primary/secondary cross street.
    /// (The case name is kept so existing code and tests still compile.)
    case signalizedMajorIntersection
    case landmark
    /// Minor tier: a junction with a tertiary/unclassified/residential cross street.
    case minorIntersection
    case highwayExit
    /// Road trip mode: a city, town or village (ranked by `StopFeature.weight`).
    case place
    /// Road trip mode: a rest area, service centre or one of the preferred chains.
    case roadsideStop

    public var representsNamedPlace: Bool {
        switch self {
        case .trainMetroStation, .landmark, .place, .roadsideStop: true
        default: false
        }
    }
}

public struct StopFeature: Sendable, Equatable {
    public let id: String
    public let coordinate: GeoCoordinate
    public let kind: StopFeatureKind
    /// Default (untagged) name.
    public let name: String?
    /// Language code -> name. The key "default" holds the untagged `name`; others come from `name:xx` tags.
    public let names: [String: String]
    public let ref: String?
    public let detail: String?
    /// Road trip mode ranking for places (larger = more important). Unused (0) for other kinds.
    public let weight: Double
    /// Optional per-feature search corridor. Used for Road Trip subtypes without changing regular-mode radii.
    public let corridorRadius: Double?
    /// Municipality supplied by the feature source itself, when available.
    public let municipality: MultilingualStopName?

    public init(id: String, coordinate: GeoCoordinate, kind: StopFeatureKind,
                name: String? = nil, ref: String? = nil, detail: String? = nil,
                names: [String: String] = [:], weight: Double = 0, corridorRadius: Double? = nil,
                municipality: MultilingualStopName? = nil) {
        var all = names
        if let name, !name.isEmpty, all["default"] == nil { all["default"] = name }
        self.id = id; self.coordinate = coordinate; self.kind = kind
        self.name = name ?? all["default"]
        self.names = all
        self.ref = ref; self.detail = detail
        self.weight = weight
        self.corridorRadius = corridorRadius
        self.municipality = municipality
    }
}

/// An OSM highway way eligible for highway-segment detection.
public struct HighwayWay: Sendable, Equatable {
    public let id: String
    public let coordinates: [GeoCoordinate]
    public let highway: String
    public let expressway: Bool

    public init(id: String, coordinates: [GeoCoordinate], highway: String, expressway: Bool) {
        self.id = id; self.coordinates = coordinates; self.highway = highway; self.expressway = expressway
    }
}

/// A route occurrence with a verified approach/departure direction, never an identity centroid.
public struct SavedStopCandidate: Sendable, Equatable {
    public let feature: StopFeature
    public let bearing: Double

    public init(feature: StopFeature, bearing: Double) {
        self.feature = feature
        self.bearing = bearing
    }
}

public struct PlacedStop: Codable, Sendable, Equatable {
    public let chainage: Double
    /// May retain the physical coordinate of a verified saved stop.
    public let coordinate: GeoCoordinate
    public let name: String?
    public let detail: String?
    public let featureID: String?
    public let isMandatory: Bool
    public let isHighwayExit: Bool
    /// Language code -> name (see `StopFeature.names`). Empty for origin, destination and address stops.
    public let names: [String: String]
    /// Feature class that produced the stop; nil for origin, destination and address stops.
    public let kind: StopFeatureKind?
    /// True for address-tier stops, which are only generated when `addressFallback` is on (online place data
    /// unavailable). The caller should reverse-geocode `coordinate` to name it, and may drop it.
    public let needsAddress: Bool
    /// A facility name without the nearby-place fallback. Allows reverse geocoding to provide the actual municipality.
    public let unqualifiedRoadTripName: MultilingualStopName?

    public init(chainage: Double, coordinate: GeoCoordinate, name: String?, detail: String?,
                featureID: String?, isMandatory: Bool, isHighwayExit: Bool,
                names: [String: String] = [:], kind: StopFeatureKind? = nil, needsAddress: Bool = false,
                unqualifiedRoadTripName: MultilingualStopName? = nil) {
        self.chainage = chainage; self.coordinate = coordinate; self.name = name; self.detail = detail
        self.featureID = featureID; self.isMandatory = isMandatory; self.isHighwayExit = isHighwayExit
        self.names = names; self.kind = kind; self.needsAddress = needsAddress
        self.unqualifiedRoadTripName = unqualifiedRoadTripName
    }
}

public struct StopPlacementResult: Sendable, Equatable {
    public let stops: [PlacedStop]
    /// The minimum spacing actually used (metres). Larger than `requestedInterval` when the stop cap forced it up.
    public let effectiveInterval: Double
    public let requestedInterval: Double

    public var wasAdjusted: Bool { effectiveInterval > requestedInterval * 1.01 }

    public init(stops: [PlacedStop], effectiveInterval: Double, requestedInterval: Double? = nil) {
        self.stops = stops
        self.effectiveInterval = effectiveInterval
        self.requestedInterval = requestedInterval ?? effectiveInterval
    }
}

public enum StopPlacementService {
    /// Hard limit on the total number of stops, including origin and destination.
    public static let maximumStops = 48
    /// The generator aims for this total (origin and destination included), leaving one spare slot.
    public static let targetStops = maximumStops

    // MARK: Tunable constants

    /// Search order inside each window: the first tier that has a valid candidate wins.
    private static let tierOrder: [StopFeatureKind] = [
        .busStop, .trainMetroStation, .signalizedMajorIntersection, .landmark, .minorIntersection
    ]
    private static let highwayExitSpacing = 2_000.0
    private static let highwayExitSlack = 100.0          // exits just past the end of a detected segment still count
    private static let highwayMinimumLength = 1_000.0
    private static let intervalGrowth = 1.05
    private static let maximumAdaptationSteps = 80

    /// Generates stop placements. `interval` is the selected MINIMUM spacing in metres.
    ///
    /// - Stops are only placed at real features: bus stop, major intersection, minor intersection, landmark.
    ///   Each stop is at least `interval` after the previous stop and at least `interval` before the destination.
    /// - The search starts at (previous stop + interval) and looks through consecutive windows, each `interval`
    ///   long. In a window the first tier with a candidate wins, in the order above; within a tier the candidate
    ///   closest to the start of the window is taken (bus stops on the right-hand side first).
    /// - If a window holds no candidate the search simply moves on to the next window, so a rural road can go a
    ///   long way without stops. Nothing is invented to fill the gap.
    /// - On a detected highway stretch the interval does not drive placement: stops go only at named exits at
    ///   least max(2 km, interval) apart.
    /// - If the result would exceed `targetStops`, the minimum grows by 5% steps and everything is recalculated.
    /// - `addressFallback` is for when online place data could not be loaded at all: instead of moving on, a
    ///   stop is placed exactly `interval` after the previous one as an address stop (`needsAddress`), which the
    ///   caller reverse-geocodes. Leave it false otherwise.
    /// - `expressMode` is kept for source compatibility. The highway rule applies whenever the route really runs
    ///   on a highway, because MapKit's highway preference is only a preference.
    public static func generate(geometry: RouteGeometry, interval: Double,
                                features: [StopFeature], highwayWays: [HighwayWay] = [],
                                expressMode: Bool = false, addressFallback: Bool = false,
                                savedStops: [SavedStopCandidate] = []) -> StopPlacementResult {
        let requested = max(interval, 1)
        let highways = expressMode ? highwaySegments(geometry, highwayWays) : []
        var pool = makePool(geometry: geometry, features: features, highways: highways)
        pool.saved = savedCandidates(savedStops, geometry: geometry, highways: highways)

        // A uniform spacing of total / 47 guarantees room for both mandatory endpoints
        // and at most 46 intermediate stops, even before feature availability is known.
        var effective = max(requested, geometry.totalLength / Double(maximumStops - 1))
        var generated = run(geometry: geometry, interval: effective, pool: pool, highways: highways,
                            addressFallback: addressFallback)
        var steps = 0
        while generated.count + 2 > maximumStops, steps < maximumAdaptationSteps {
            effective *= intervalGrowth
            generated = run(geometry: geometry, interval: effective, pool: pool, highways: highways,
                            addressFallback: addressFallback)
            steps += 1
        }

        let origin = PlacedStop(chainage: 0, coordinate: geometry.coordinate(atChainage: 0), name: nil,
                                detail: nil, featureID: nil, isMandatory: true, isHighwayExit: false)
        let destination = PlacedStop(chainage: geometry.totalLength,
                                     coordinate: geometry.coordinate(atChainage: geometry.totalLength), name: nil,
                                     detail: nil, featureID: nil, isMandatory: true, isHighwayExit: false)
        return StopPlacementResult(stops: [origin] + generated + [destination],
                                   effectiveInterval: effective, requestedInterval: requested)
    }

    /// Fraction of route chainage covered by Express Mode highway segments.
    public static func highwayFraction(geometry: RouteGeometry, highwayWays: [HighwayWay]) -> Double {
        guard geometry.totalLength > 0 else { return 0 }
        let covered = highwaySegments(geometry, highwayWays).reduce(0.0) { $0 + ($1.end - $1.start) }
        return min(covered / geometry.totalLength, 1)
    }

    // MARK: - Road trip mode

    /// Intermediate stops allowed in road trip mode (origin and destination make 50).
    public static let maximumTripStops = 48
    static let roadTripLandmarkRadius = 10_000.0
    static let roadTripServiceRadius = 1_000.0
    private static let tripWindowFraction = 0.5
    /// Tier order inside a window: roadside stops, attractions, then municipalities.
    private static let tripTierOrder: [StopFeatureKind] = [.roadsideStop, .landmark, .place]
    /// A roadside stop is named "Brand, Place" using the nearest place this far (along the route) or closer.
    private static let tripPlaceQualifierRange = 10_000.0

    public enum TripPlanError: Error, Equatable {
        case routeTooLong
    }

    public static func roadTripLegTimeRange(hours: Double) -> ClosedRange<TimeInterval>? {
        let preset = hours * 3_600
        let upper = preset * (1 + tripWindowFraction)
        guard preset > 0, upper.isFinite else { return nil }
        return preset * (1 - tripWindowFraction)...upper
    }

    /// Cheap check before any network work: true if even the sparsest possible spacing (1.5x the preset)
    /// would need more than `maximumTripStops` stops.
    public static func isTripCertainlyTooLong(expectedTravelTime: Double, hours: Double) -> Bool {
        guard let range = roadTripLegTimeRange(hours: hours) else { return false }
        return expectedTravelTime > range.upperBound * Double(maximumTripStops + 1)
    }

    /// Road trip stop placement. `hours` is the time preset (1, 2 or 4).
    ///
    /// - Time is converted to route distance with a linear model (`expectedTravelTime` spread evenly over the
    ///   route length), so one preset is `hours x 3600 x length / expectedTravelTime` metres.
    /// - Each leg is planned between 0.5x and 1.5x the preset, including the final leg.
    /// - Within a window the first tier wins. Roadside stops and landmarks closest to the preset are preferred,
    ///   while places are ranked by population. Without a candidate, use an interval waypoint (`needsAddress`).
    /// - More than `maximumTripStops` stops returns `.routeTooLong` instead of adjusting anything.
    public static func generateTrip(geometry: RouteGeometry, expectedTravelTime: Double, hours: Double,
                                    features: [StopFeature]) -> Result<StopPlacementResult, TripPlanError> {
        guard !isTripCertainlyTooLong(expectedTravelTime: expectedTravelTime, hours: hours) else { return .failure(.routeTooLong) }
        guard let spacing = RoadTripSpacing(geometry: geometry, expectedTravelTime: expectedTravelTime, hours: hours) else {
            return roadTripResult(geometry: geometry, interval: geometry.totalLength, intermediate: [])
        }
        let pool = makePool(geometry: geometry, features: features, highways: [], roadTrip: true)
        var trip = RoadTripStops()
        while let window = spacing.window(after: trip.chainage, remainingStopSlots: maximumTripStops - trip.stops.count) {
            let target = spacing.target(after: trip.chainage, in: window)
            let selected = preferredRoadTripStop(in: window, target: target, pool: pool, usedNames: trip.usedNames)
                ?? timedStop(on: geometry, at: target)
            trip.append(selected)
        }
        return roadTripResult(geometry: geometry, interval: spacing.interval, intermediate: trip.stops)
    }

    struct RoadTripSpacing {
        let total: Double
        let interval: Double
        private var minimum: Double { interval * (1 - tripWindowFraction) }
        private var maximum: Double { interval * (1 + tripWindowFraction) }

        init?(geometry: RouteGeometry, expectedTravelTime: Double, hours: Double) {
            total = geometry.totalLength
            interval = hours * 3_600 * total / expectedTravelTime
            guard total.isFinite, total > 0, expectedTravelTime > 0, hours > 0,
                  interval.isFinite, interval > 0 else { return nil }
        }

        func window(after previous: Double, remainingStopSlots: Int) -> ClosedRange<Double>? {
            guard remainingStopSlots > 0, total - previous > maximum + 0.001 else { return nil }
            let latest = min(previous + maximum, total - minimum)
            // Leave enough driving time in the remaining stop slots on exceptionally long sections.
            let earliest = max(previous + minimum, total - Double(remainingStopSlots) * maximum)
            return min(earliest, latest)...latest
        }

        func target(after previous: Double, in window: ClosedRange<Double>) -> Double {
            min(max(previous + interval, window.lowerBound), window.upperBound)
        }

        func namingRange(around window: ClosedRange<Double>) -> ClosedRange<Double> {
            max(0, window.lowerBound - tripPlaceQualifierRange)...min(total, window.upperBound + tripPlaceQualifierRange)
        }

        func forecastCacheRanges() -> [ClosedRange<Double>] {
            var ranges: [ClosedRange<Double>] = []
            var previous = 0.0
            while let window = window(after: previous, remainingStopSlots: maximumTripStops - ranges.count) {
                ranges.append(namingRange(around: window))
                previous = target(after: previous, in: window)
            }
            return ranges
        }
    }

    private struct RoadTripStops {
        var stops: [PlacedStop] = []
        var usedNames: Set<String> = []
        var chainage: Double { stops.last?.chainage ?? 0 }

        mutating func append(_ stop: PlacedStop) {
            stops.append(stop)
            if let name = stop.name { usedNames.insert(name.lowercased()) }
        }
    }

    /// Loads the search window after each chosen stop and keeps candidates within the leg bounds.
    public static func planRoadTrip(
        geometry: RouteGeometry, expectedTravelTime: Double, hours: Double,
        lookup: (ClosedRange<Double>) async throws -> [StopFeature]
    ) async throws -> Result<StopPlacementResult, TripPlanError> {
        guard !isTripCertainlyTooLong(expectedTravelTime: expectedTravelTime, hours: hours) else { return .failure(.routeTooLong) }
        guard let spacing = RoadTripSpacing(geometry: geometry, expectedTravelTime: expectedTravelTime, hours: hours) else {
            return roadTripResult(geometry: geometry, interval: geometry.totalLength, intermediate: [])
        }

        var trip = RoadTripStops()
        while let window = spacing.window(after: trip.chainage, remainingStopSlots: maximumTripStops - trip.stops.count) {
            try Task.checkCancellation()
            let features = try await lookup(spacing.namingRange(around: window))
            let pool = makePool(geometry: geometry, features: features, highways: [], roadTrip: true)
            let target = spacing.target(after: trip.chainage, in: window)
            let selected = preferredRoadTripStop(in: window, target: target, pool: pool, usedNames: trip.usedNames)
            trip.append(selected ?? timedStop(on: geometry, at: target))
        }
        return roadTripResult(geometry: geometry, interval: spacing.interval, intermediate: trip.stops)
    }

    private static func roadTripResult(geometry: RouteGeometry, interval: Double,
                                       intermediate: [PlacedStop]) -> Result<StopPlacementResult, TripPlanError> {
        guard intermediate.count <= maximumTripStops else { return .failure(.routeTooLong) }
        return .success(StopPlacementResult(
            stops: [mandatoryStop(geometry, at: 0)] + intermediate
                + [mandatoryStop(geometry, at: geometry.totalLength)],
            effectiveInterval: interval, requestedInterval: interval))
    }

    private static func mandatoryStop(_ geometry: RouteGeometry, at chainage: Double) -> PlacedStop {
        PlacedStop(chainage: chainage, coordinate: geometry.coordinate(atChainage: chainage), name: nil,
                   detail: nil, featureID: nil, isMandatory: true, isHighwayExit: false)
    }

    private static func timedStop(on geometry: RouteGeometry, at chainage: Double) -> PlacedStop {
        PlacedStop(chainage: chainage, coordinate: geometry.coordinate(atChainage: chainage), name: nil,
                   detail: nil, featureID: nil, isMandatory: false, isHighwayExit: false, needsAddress: true)
    }

    private static func preferredRoadTripStop(in window: ClosedRange<Double>, target: Double, pool: Pool,
                                               usedNames: Set<String>) -> PlacedStop? {
        let places = pool.urban[.place] ?? []
        for kind in tripTierOrder {
            guard let candidates = pool.urban[kind] else { continue }
            var qualified: [(candidate: Candidate, label: MultilingualStopName)] = []
            var index = firstIndex(in: candidates, atOrAfter: window.lowerBound)
            while index < candidates.count, candidates[index].chainage <= window.upperBound {
                let candidate = candidates[index]
                index += 1
                if let label = tripNames(for: candidate, places: places), !usedNames.contains(label.title.lowercased()) {
                    qualified.append((candidate, label))
                }
            }
            guard let best = qualified.min(by: { a, b in
                if kind == .place, a.candidate.feature.weight != b.candidate.feature.weight {
                    return a.candidate.feature.weight > b.candidate.feature.weight
                }
                return isCloser(a.candidate, than: b.candidate, to: target)
            }) else { continue }
            return tripStop(best.candidate, label: best.label)
        }
        return nil
    }

    private static func tripStop(_ candidate: Candidate, label: MultilingualStopName) -> PlacedStop {
        let feature = candidate.feature
        let unqualified = feature.kind != .place && feature.municipality == nil ? tripFeatureName(feature) : nil
        return PlacedStop(chainage: candidate.chainage,
                          coordinate: feature.kind == .place ? candidate.snapped : feature.coordinate,
                          name: label.title, detail: nil, featureID: feature.id,
                          isMandatory: false, isHighwayExit: false, names: label.names, kind: feature.kind,
                          unqualifiedRoadTripName: unqualified)
    }

    private static func tripFeatureName(_ feature: StopFeature) -> MultilingualStopName? {
        MultilingualStopName(names: feature.names, defaultTitle: usableName(feature))
    }

    /// Keep settlements as-is. Facilities and attractions can use a nearby settlement when no municipality is supplied.
    private static func tripNames(for candidate: Candidate, places: [Candidate]) -> MultilingualStopName? {
        guard let base = tripFeatureName(candidate.feature) else { return nil }
        guard candidate.feature.kind != .place else { return base }
        if let municipality = candidate.feature.municipality { return base.qualified(by: municipality) }
        var nearest: (name: MultilingualStopName, distance: Double)?
        for place in places {
            let distance = abs(place.chainage - candidate.chainage)
            guard distance <= tripPlaceQualifierRange,
                  let name = tripFeatureName(place.feature) else { continue }
            if nearest == nil || distance < nearest!.distance { nearest = (name, distance) }
        }
        if let nearest { return base.qualified(by: nearest.name) }
        return base
    }

    // MARK: - Candidate pool

    private struct Candidate {
        let feature: StopFeature
        let chainage: Double
        let snapped: GeoCoordinate
        /// Metres from the route; positive = right of the direction of travel (right-hand traffic).
        let lateral: Double
    }

    private struct Pool {
        var urban: [StopFeatureKind: [Candidate]] = [:]   // each list sorted by chainage
        var saved: [Candidate] = []
        var exits: [Candidate] = []                       // sorted by chainage
    }

    private static func corridor(for kind: StopFeatureKind) -> Double {
        switch kind {
        case .busStop, .trainMetroStation: return 60
        case .signalizedMajorIntersection, .minorIntersection: return 25
        case .landmark: return 150
        case .highwayExit: return 40
        case .place: return 10_000          // the provider already limits this per class: city 10 km, town 5, village 3
        case .roadsideStop: return 300
        }
    }

    /// Projects every feature onto the route once. Sorting makes the result independent of input order.
    private static func makePool(geometry: RouteGeometry, features: [StopFeature], highways: [Segment],
                                 roadTrip: Bool = false) -> Pool {
        let total = geometry.totalLength
        guard total > 0 else { return Pool() }
        var seen = Set<String>()
        let unique = features.sorted { $0.id < $1.id }.filter { seen.insert($0.id).inserted }
        var pool = Pool()
        for feature in unique {
            let radius = switch (roadTrip, feature.kind) {
            case (true, .landmark): roadTripLandmarkRadius
            case (true, .roadsideStop): roadTripServiceRadius
            default: corridor(for: feature.kind)
            }
            guard let projection = geometry.project(feature.coordinate, window: 0...total),
                  projection.distance <= (feature.corridorRadius ?? radius) else { continue }
            let bearing = geometry.bearing(atChainage: projection.chainage)
            let candidate = Candidate(
                feature: feature, chainage: projection.chainage, snapped: projection.snapped,
                lateral: lateralOffset(of: feature.coordinate, from: projection.snapped, bearing: bearing))
            if feature.kind == .highwayExit {
                if exitLabels(feature) != nil { pool.exits.append(candidate) }
                continue
            }
            // Urban tiers are ignored on highways; the exit rule applies there.
            if highways.contains(where: { projection.chainage >= $0.start - highwayExitSlack
                                          && projection.chainage <= $0.end + highwayExitSlack }) { continue }
            guard usableName(feature) != nil else { continue }
            pool.urban[feature.kind, default: []].append(candidate)
        }
        let ordered: (Candidate, Candidate) -> Bool = {
            $0.chainage == $1.chainage ? $0.feature.id < $1.feature.id : $0.chainage < $1.chainage
        }
        pool.exits.sort(by: ordered)
        for kind in pool.urban.keys { pool.urban[kind]?.sort(by: ordered) }
        return pool
    }

    private static func savedCandidates(_ stops: [SavedStopCandidate], geometry: RouteGeometry,
                                        highways: [Segment]) -> [Candidate] {
        stops.compactMap { stop -> Candidate? in
            let feature = stop.feature
            guard tierOrder.contains(feature.kind) || feature.kind == .highwayExit,
                  usableName(feature) != nil,
                  let hit = geometry.project(feature.coordinate, window: 0...geometry.totalLength),
                  hit.distance <= min(3, feature.corridorRadius ?? corridor(for: feature.kind)),
                  bearingDifference(stop.bearing, hit.segmentBearing) <= 30 else { return nil }
            let onHighway = highways.contains {
                hit.chainage >= $0.start - highwayExitSlack && hit.chainage <= $0.end + highwayExitSlack
            }
            guard onHighway == (feature.kind == .highwayExit) else { return nil }
            return Candidate(feature: feature, chainage: hit.chainage, snapped: feature.coordinate,
                             lateral: hit.lateralOffset)
        }.sorted { $0.chainage == $1.chainage ? $0.feature.id < $1.feature.id : $0.chainage < $1.chainage }
    }

    /// Signed distance (metres) of `point` to the right of a route heading `bearing` (degrees) at `snapped`.
    private static func lateralOffset(of point: GeoCoordinate, from snapped: GeoCoordinate, bearing: Double) -> Double {
        let east = (point.longitude - snapped.longitude) * cos(snapped.latitude * .pi / 180) * 111_320
        let north = (point.latitude - snapped.latitude) * 110_540
        let theta = bearing * .pi / 180
        return east * cos(theta) - north * sin(theta)
    }

    // MARK: - Main loop

    private static func run(geometry: RouteGeometry, interval: Double, pool: Pool, highways: [Segment],
                            addressFallback: Bool) -> [PlacedStop] {
        let total = geometry.totalLength
        let exitSpacing = max(highwayExitSpacing, interval)
        let latest = total - interval        // a stop may not be closer than `interval` to the destination
        var output: [PlacedStop] = []
        var usedNames = Set<String>()
        var cursor = 0.0                     // chainage of the previous stop (the origin counts as 0)
        var windowStart = interval           // earliest chainage the next stop may have

        while windowStart <= latest {
            // Highway rule: named exits at least `exitSpacing` apart; the interval does not apply.
            if let segment = highways.first(where: { windowStart >= $0.start && windowStart <= $0.end }) {
                let earliest = max(segment.start, cursor + exitSpacing)
                let externalExit = pool.exits.first { candidate in
                    guard candidate.chainage >= earliest,
                          candidate.chainage <= segment.end + highwayExitSlack,
                          candidate.chainage <= latest,
                          let label = exitLabels(candidate.feature),
                          !usedNames.contains(label.name.lowercased()) else { return false }
                    return true
                }
                // A historic exit is usable only alongside a currently eligible named exit.
                let savedExit = externalExit.flatMap { target in
                    pool.saved.first { stop in
                        guard stop.feature.kind == .highwayExit, stop.chainage >= earliest,
                              stop.chainage <= min(latest, segment.end + highwayExitSlack),
                              abs(stop.chainage - target.chainage) <= 50,
                              stop.snapped.distance(to: target.snapped) <= 50,
                              let label = exitLabels(stop.feature) else { return false }
                        return !usedNames.contains(label.name.lowercased())
                    }
                }
                if let exit = savedExit ?? externalExit, let label = exitLabels(exit.feature) {
                    output.append(PlacedStop(
                        chainage: exit.chainage, coordinate: exit.snapped, name: label.name, detail: label.detail,
                        featureID: exit.feature.id, isMandatory: false, isHighwayExit: true,
                        names: label.names, kind: .highwayExit))
                    usedNames.insert(label.name.lowercased())
                    cursor = exit.chainage
                    windowStart = cursor + interval
                } else {
                    // No usable exit left in this segment: carry on after it.
                    windowStart = max(cursor, segment.end - 0.5 * interval) + interval
                }
                continue
            }

            // Urban rule: one window of length `interval`, not running into the next highway segment.
            var windowEnd = windowStart + interval
            if let next = highways.first(where: { $0.start > windowStart }), next.start < windowEnd {
                windowEnd = next.start
            }
            windowEnd = min(windowEnd, latest)

            let target = geometry.coordinate(atChainage: windowStart)
            let start = firstIndex(in: pool.saved, atOrAfter: windowStart)
            let nearby = pool.saved[start...].prefix { $0.chainage <= min(windowEnd, windowStart + 50) }
            var chosen = nearby.first { candidate in
                guard candidate.feature.kind != .highwayExit, candidate.snapped.distance(to: target) <= 50,
                      let name = usableName(candidate.feature), !usedNames.contains(name.lowercased()) else { return false }
                return output.allSatisfy { candidate.snapped.distance(to: $0.coordinate) >= interval }
                    && candidate.snapped.distance(to: geometry.coordinate(atChainage: total)) >= interval
                    && candidate.snapped.distance(to: geometry.coordinate(atChainage: 0)) >= interval
            }
            for kind in tierOrder where chosen == nil {
                guard let list = pool.urban[kind] else { continue }
                var inWindow: [Candidate] = []
                var index = firstIndex(in: list, atOrAfter: windowStart)
                while index < list.count, list[index].chainage <= windowEnd {
                    let candidate = list[index]
                    index += 1
                    if let name = usableName(candidate.feature), !usedNames.contains(name.lowercased()),
                       output.allSatisfy({ candidate.snapped.distance(to: $0.coordinate) >= interval }),
                       candidate.snapped.distance(to: geometry.coordinate(atChainage: total)) >= interval {
                        inWindow.append(candidate)
                    }
                }
                if kind == .busStop {
                    // Right-hand traffic: prefer stops on the right of the direction of travel.
                    let rightSide = inWindow.filter { $0.lateral >= -3 }
                    if !rightSide.isEmpty { inWindow = rightSide }
                }
                // Closest to the start of the window keeps spacing near the minimum.
                if let best = inWindow.min(by: { isCloser($0, than: $1, to: windowStart) }) {
                    chosen = best
                    break
                }
            }

            if let chosen, let name = usableName(chosen.feature) {
                output.append(PlacedStop(
                    chainage: chosen.chainage, coordinate: chosen.snapped, name: name,
                    detail: clean(chosen.feature.detail), featureID: chosen.feature.id,
                    isMandatory: false, isHighwayExit: false,
                    names: chosen.feature.names, kind: chosen.feature.kind))
                usedNames.insert(name.lowercased())
                cursor = chosen.chainage
                windowStart = cursor + interval
            } else if addressFallback {
                output.append(PlacedStop(
                    chainage: windowStart, coordinate: geometry.coordinate(atChainage: windowStart), name: nil,
                    detail: nil, featureID: nil, isMandatory: false, isHighwayExit: false, needsAddress: true))
                cursor = windowStart
                windowStart = cursor + interval
            } else {
                // Nothing noteworthy here: slide on to the next window (always moves forward).
                windowStart = windowEnd > windowStart ? windowEnd : windowStart + 1
            }
        }
        return output
    }

    private static func isCloser(_ a: Candidate, than b: Candidate, to target: Double) -> Bool {
        let da = abs(a.chainage - target), db = abs(b.chainage - target)
        if da != db { return da < db }
        let la = abs(a.lateral), lb = abs(b.lateral)
        if la != lb { return la < lb }
        return a.feature.id < b.feature.id
    }

    /// Binary search: first index whose chainage is >= `chainage`.
    private static func firstIndex(in list: [Candidate], atOrAfter chainage: Double) -> Int {
        var low = 0, high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].chainage < chainage { low = middle + 1 } else { high = middle }
        }
        return low
    }

    // MARK: - Names

    private static func usableName(_ feature: StopFeature) -> String? {
        clean(feature.name)
    }

    /// Descriptive names take precedence over an exit number, with localized fallbacks.
    private static func exitLabels(_ feature: StopFeature) -> (name: String, detail: String?, names: [String: String])? {
        guard let label = HighwayExitNaming.label(name: feature.name, detail: feature.detail,
                                                  ref: feature.ref, names: feature.names) else { return nil }
        return (label.title, nil, label.names)
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Highway segments

    private struct Segment { let start: Double; let end: Double }

    /// A highway is a `motorway`, or a `trunk` tagged `expressway=yes` (plain motorways are not tagged
    /// `expressway`, so requiring the tag on both would miss every motorway).
    /// The route is sampled every 50 m; a sample is on a highway if a valid way lies within 25 m and runs
    /// within 30 degrees of the route's bearing. Gaps shorter than 150 m are bridged; runs shorter than
    /// 500 m are dropped.
    private static func highwaySegments(_ geometry: RouteGeometry, _ ways: [HighwayWay]) -> [Segment] {
        let valid = ways.filter { $0.highway == "motorway" || ($0.highway == "trunk" && $0.expressway) }
        guard !valid.isEmpty, geometry.totalLength > 0 else { return [] }
        var runs: [Segment] = []
        var start: Double?
        var lastMatch = 0.0
        var distance = 0.0
        while distance <= geometry.totalLength {
            let routeBearing = geometry.bearing(atChainage: distance)
            let sample = geometry.coordinate(atChainage: distance)
            let matched = valid.contains { way in
                guard let projection = polylineProjection(sample, way.coordinates) else { return false }
                let difference = bearingDifference(routeBearing, projection.bearing)
                return projection.distance <= 25 && min(difference, abs(180 - difference)) <= 30
            }
            if matched {
                if start == nil { start = distance }
                lastMatch = distance
            } else if let openStart = start, distance - lastMatch > 150 {
                appendRun(&runs, openStart, lastMatch)
                start = nil
            }
            distance += 50
        }
        if let openStart = start { appendRun(&runs, openStart, lastMatch) }
        return runs
    }

    private static func appendRun(_ runs: inout [Segment], _ start: Double, _ end: Double) {
        if end - start >= highwayMinimumLength { runs.append(Segment(start: start, end: end)) }
    }

    private static func polylineProjection(_ point: GeoCoordinate, _ vertices: [GeoCoordinate]) -> (distance: Double, bearing: Double)? {
        guard vertices.count > 1 else { return nil }
        var best: (Double, Double)?
        for pair in zip(vertices, vertices.dropFirst()) {
            let a = pair.0, b = pair.1, frame = LocalFrame(origin: a)
            let (bx, by) = frame.local(b), (px, py) = frame.local(point)
            let d = bx * bx + by * by
            let t = d > 0 ? min(max((px * bx + py * by) / d, 0), 1) : 0
            let distance = hypot(px - bx * t, py - by * t)
            if best == nil || distance < best!.0 { best = (distance, a.bearing(to: b)) }
        }
        return best.map { ($0.0, $0.1) }
    }

    private static func bearingDifference(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d)
    }
}

/// Helpers for turning placed stops into display titles that are unique within one route.
public enum StopNaming {
    private static let directionWord = #"\b(?:north|east|west|south)\p{Pd}?bound\b"#
    private static let directionPattern = #"\(\s*\#(directionWord)\s*\)|\[\s*\#(directionWord)\s*\]|\#(directionWord)"#

    /// Removes traffic-direction qualifiers from a newly created stop name.
    public static func withoutTravelDirection(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let stripped = name.replacingOccurrences(of: directionPattern, with: "", options: options)
        guard stripped != name else { return name }

        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:/@·&|–—-"))
        let cleaned = stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"\s+([,;:])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"([/@])(?:\s*[/@])+"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: separators)
            .replacingOccurrences(of: #"^at\s+|\s+at$|^at$"#, with: "", options: options)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func label(names: [String: String], defaultTitle: String? = nil) -> MultilingualStopName? {
        MultilingualStopName(names: names.reduce(into: [:]) { cleaned, entry in
            cleaned[entry.key] = StreetNameNormalizer.isMetadata(entry.key) ? entry.value : withoutTravelDirection(entry.value)
        },
                             defaultTitle: withoutTravelDirection(defaultTitle))
    }

    /// Splits the display name at intersection separators so each voice can supply its own conjunction.
    public static func announcementComponents(for name: String) -> [String] {
        name.replacingOccurrences(of: #"@|(?<!\S)at(?!\S)"#, with: "/", options: [.caseInsensitive, .regularExpression])
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// "Name · detail", or just the name.
    public static func title(name: String?, detail: String?) -> String? {
        let cleanName = withoutTravelDirection(name)
        let cleanDetail = withoutTravelDirection(detail)
        if let cleanName, let cleanDetail { return "\(cleanName) · \(cleanDetail)" }
        return cleanName ?? cleanDetail
    }

    /// Makes titles unique, ignoring case. The first use of a title is left alone; later duplicates get a
    /// kilometre marker, for example "Main St (km 12.4)", and as a last resort a counter.
    public static func makeUnique(_ items: [(title: String, chainage: Double)]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            var title = item.title
            if seen.contains(title.lowercased()) {
                title = "\(item.title) (km \(String(format: "%.1f", item.chainage / 1000)))"
                var counter = 2
                while seen.contains(title.lowercased()) {
                    title = "\(item.title) (km \(String(format: "%.1f", item.chainage / 1000)), \(counter))"
                    counter += 1
                }
            }
            seen.insert(title.lowercased())
            result.append(title)
        }
        return result
    }
}
