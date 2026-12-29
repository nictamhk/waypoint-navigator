import Foundation
import CryptoKit

public enum OSMFeatureProviderError: Error { case invalidResponse, httpStatus(Int) }

/// Fetches stop candidates and highway ways from the public Overpass API.
///
/// - The route is split into chunks of about 25 km. Each chunk is one request, sent one at a time with a
///   pause between requests, and only asks for features near that part of the route (an `around` filter on
///   the simplified polyline), not for the whole bounding box.
/// - Responses are cached on disk for 30 days, so regenerating a route does not hit the server again.
/// - Temporary failures are retried with backoff. A chunk that still fails is reported in
///   `degradedRanges` (chainage in metres) and the other chunks are still used.
public struct OSMFeatureProvider: Sendable {
    public enum RouteProgress: Sendable {
        case outsideCache
        case retrying(until: ContinuousClock.Instant)
    }
    public typealias ProgressHandler = @Sendable (RouteProgress) async -> Void

    public var endpoint: URL
    public var session: URLSession
    /// Overpass asks clients to identify themselves. Put a contact address here before any wider use.
    public var userAgent: String

    public init(endpoint: URL = URL(string: "https://overpass-api.de/api/interpreter")!,
                session: URLSession = .shared,
                userAgent: String = "waypoint-navigator/0.1 (iOS prototype)") {
        self.endpoint = endpoint; self.session = session; self.userAgent = userAgent
    }

    // MARK: - Public API

    /// Fills nearby cache gaps before the Regular feature query plans its cached and Overpass sections.
    public func cacheCorridor(for geometry: RouteGeometry, progress: ProgressHandler? = nil) async throws {
        try await cacheRouteAreas(for: geometry, profile: .regular, radius: SearchRadii.automatic.maximum,
                                  progress: progress)
    }

    private func cacheRouteAreas(for geometry: RouteGeometry, profile: OSMCache.AreaProfile,
                                 radius: Double, within ranges: [ClosedRange<Double>]? = nil,
                                 progress: ProgressHandler?) async throws {
        try Task.checkCancellation()
        let cells = Self.missingRouteCells(for: geometry, radius: radius,
                                           available: OSMCache.availableCells(profile: profile),
                                           limit: 128, within: ranges)
        guard !cells.isEmpty else { return }
        await progress?(.outsideCache)

        // Successful cells survive an import error or deadline. The feature query will
        // take a fresh inventory and use Overpass for the gaps.
        _ = try? await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { _ = try await OpenPlanetData.cache(cells, profile: profile) }
            group.addTask { try await Task.sleep(for: .seconds(18)) }
            defer { group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
    }

    static func missingRouteCells(for geometry: RouteGeometry, radius: Double, available: Set<OSMAreaCell>,
                                  limit: Int, within ranges: [ClosedRange<Double>]? = nil) -> [OSMAreaCell] {
        guard geometry.vertices.count >= 2, geometry.totalLength.isFinite, limit > 0 else { return [] }
        var seen = available
        var missing: [OSMAreaCell] = []
        for range in ranges ?? [0...geometry.totalLength] {
            var start = max(0, range.lowerBound)
            let upperBound = min(geometry.totalLength, range.upperBound)
            while start < upperBound, !Task.isCancelled {
                let end = min(start + 2_500, upperBound)
                let chunk = AreaResponses.slice(geometry, start: start, end: end)
                if let cells = AreaResponses.requiredCells(chunk, radius: radius) {
                    let centre = geometry.coordinate(atChainage: (start + end) / 2)
                    let nearestFirst = cells.subtracting(seen).sorted {
                        let a = $0.southwest.distance(to: centre)
                        let b = $1.southwest.distance(to: centre)
                        return a == b ? $0.identifier < $1.identifier : a < b
                    }
                    for cell in nearestFirst where seen.insert(cell).inserted {
                        missing.append(cell)
                        if missing.count == limit { return missing }
                    }
                }
                start = end
            }
        }
        return missing
    }

    /// `corridorRadius` nil (the default) uses the automatic per-kind radii and names intersections by their
    /// cross street. A value is used for every kind and is meant for `stopName(near:)`, where there is no
    /// real route.
    public func features(for geometry: RouteGeometry, corridorRadius: Double? = nil, cachedOnly: Bool = false,
                         progress: ProgressHandler? = nil) async throws
        -> (features: [StopFeature], highwayWays: [HighwayWay], degradedRanges: [ClosedRange<Double>], roads: [NamedRoad]) {
        guard geometry.vertices.count >= 2 else { return ([], [], [], []) }
        let radii = corridorRadius.map { SearchRadii.uniform(max($0, 1)) } ?? SearchRadii.automatic
        let routeAware = corridorRadius == nil
        let cacheGeneration = cachedOnly ? nil : try? OSMCache.generation()
        var area = AreaResponses(profile: .regular)
        let chunks = area.plan(geometry, length: 25_000, radius: radii.maximum)

        var features: [String: StopFeature] = [:]
        var ways: [String: HighwayWay] = [:]
        var routeRoads: [String: NamedRoad] = [:]
        var degraded: [ClosedRange<Double>] = []
        var lastError: Error?
        var succeeded = 0

        for (index, work) in chunks.enumerated() {
            try Task.checkCancellation()
            let chunk = work.chunk
            let query = Self.query(for: chunk, radii: radii)
            do {
                let parsed: (features: [StopFeature], ways: [HighwayWay], roads: [NamedRoad])
                var fromNetwork = false
                if let elements = area.elements(for: work, radii: radii) {
                    parsed = Self.parse(elements, chunk: chunk, geometry: geometry, routeAware: routeAware)
                } else if cachedOnly {
                    guard let data = Self.cachedResponse(for: query) else {
                        degraded.append(chunk.startChainage...chunk.endChainage)
                        continue
                    }
                    parsed = try Self.parse(data, chunk: chunk, geometry: geometry, routeAware: routeAware)
                } else {
                    let response = try await responseData(for: query, cacheGeneration: cacheGeneration, progress: progress)
                    fromNetwork = response.fromNetwork
                    parsed = try Self.parse(response.data, chunk: chunk, geometry: geometry, routeAware: routeAware)
                    if let generation = response.cacheGeneration {
                        Self.storeResponse(response.data, for: query, generation: generation, mobileBytes: response.mobileBytes)
                    }
                }
                for feature in parsed.features where features[feature.id] == nil { features[feature.id] = feature }
                for way in parsed.ways where ways[way.id] == nil { ways[way.id] = way }
                for road in parsed.roads where routeRoads[road.id] == nil { routeRoads[road.id] = road }
                succeeded += 1
                if fromNetwork, index < chunks.count - 1 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                lastError = error
                degraded.append(chunk.startChainage...chunk.endChainage)
            }
        }
        if succeeded == 0, let lastError { throw lastError }
        return (features.values.sorted { $0.id < $1.id },
                ways.values.sorted { $0.id < $1.id },
                degraded,
                routeRoads.values.sorted { $0.id < $1.id })
    }

    /// Prefetch likely stop windows, then find each stop using its actual window.
    public func roadTripPlan(for geometry: RouteGeometry, expectedTravelTime: Double, hours: Double,
                             progress: ProgressHandler? = nil) async throws
        -> (placement: Result<StopPlacementResult, StopPlacementService.TripPlanError>, degradedRanges: [ClosedRange<Double>]) {
        let cacheGeneration = try? OSMCache.generation()
        if let spacing = StopPlacementService.RoadTripSpacing(geometry: geometry,
                                                              expectedTravelTime: expectedTravelTime, hours: hours) {
            try await cacheRouteAreas(for: geometry, profile: .roadTrip, radius: Self.tripWideRadius,
                                      within: spacing.forecastCacheRanges(), progress: progress)
        }

        var area = AreaResponses(profile: .roadTrip)
        var degraded: [ClosedRange<Double>] = []
        var lastError: Error?
        var hasAnyCoverage = false
        let clock = ContinuousClock()
        var nextNetworkRequest: ContinuousClock.Instant?

        let placement = try await StopPlacementService.planRoadTrip(geometry: geometry,
                                                                    expectedTravelTime: expectedTravelTime, hours: hours) { range in
            let chunks = area.plan(geometry, length: 50_000, radius: Self.tripWideRadius, within: range)
            var features: [String: StopFeature] = [:]
            for work in chunks {
                try Task.checkCancellation()
                let chunk = work.chunk
                do {
                    let parsed: (features: [StopFeature], ways: [HighwayWay], roads: [NamedRoad])
                    if let elements = area.elements(for: work, settlementsOnly: false) {
                        parsed = Self.parse(elements, chunk: chunk, geometry: geometry, routeAware: false, trip: true)
                    } else {
                        let query = Self.tripQuery(for: chunk, settlementsOnly: false)
                        let response = try await responseData(for: query, notBefore: nextNetworkRequest,
                                                              cacheGeneration: cacheGeneration, progress: progress)
                        if response.fromNetwork { nextNetworkRequest = clock.now + .seconds(1) }
                        parsed = try Self.parse(response.data, chunk: chunk, geometry: geometry, routeAware: false, trip: true)
                        if let generation = response.cacheGeneration {
                            Self.storeResponse(response.data, for: query, generation: generation, mobileBytes: response.mobileBytes)
                        }
                    }
                    for feature in parsed.features where features[feature.id] == nil {
                        features[feature.id] = feature
                    }
                    hasAnyCoverage = true
                } catch {
                    if Task.isCancelled || error is CancellationError { throw error }
                    lastError = error
                    degraded.append(chunk.startChainage...chunk.endChainage)
                }
            }
            return features.values.sorted { $0.id < $1.id }
        }
        if !hasAnyCoverage, let lastError { throw lastError }
        return (placement, degraded)
    }

    /// Returns the highest-priority named OSM stop feature near a manually added waypoint.
    public func stopName(near coordinate: GeoCoordinate, searchRadius: Double = 100) async throws -> String? {
        try await stopNames(near: coordinate, searchRadius: searchRadius)?.title
    }

    /// The highest-priority feature, with all its language variants intact.
    public func stopNames(near coordinate: GeoCoordinate, searchRadius: Double = 100) async throws -> MultilingualStopName? {
        let latitudeOffset = searchRadius / 111_000
        let geometry = RouteGeometry(
            vertices: [
                GeoCoordinate(latitude: coordinate.latitude - latitudeOffset, longitude: coordinate.longitude),
                GeoCoordinate(latitude: coordinate.latitude + latitudeOffset, longitude: coordinate.longitude)
            ],
            legEndVertexIndices: []
        )
        let result = try await features(for: geometry, corridorRadius: searchRadius)
        let candidates = result.features.compactMap { feature -> (feature: StopFeature, label: MultilingualStopName, distance: Double)? in
            let distance = coordinate.distance(to: feature.coordinate)
            guard feature.kind != .highwayExit else { return nil }
            let allowedDistance: Double
            switch feature.kind {
            case .busStop, .trainMetroStation, .signalizedMajorIntersection, .minorIntersection: allowedDistance = 50
            case .landmark: allowedDistance = 100
            case .highwayExit, .place, .roadsideStop: allowedDistance = 0
            }
            let names = feature.kind.representsNamedPlace ? StreetNameNormalizer.markingNonStreet(feature.names) : feature.names
            guard distance <= allowedDistance,
                  let label = StopNaming.label(names: names, defaultTitle: resolvedName(for: feature)) else { return nil }
            return (feature, label, distance)
        }
        return candidates.min { lhs, rhs in
            let lhsPriority = namingPriority(lhs.feature.kind), rhsPriority = namingPriority(rhs.feature.kind)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.feature.id < rhs.feature.id
        }?.label
    }

    // MARK: - Search radii

    private struct SearchRadii {
        let busStop: Double, signal: Double, exit: Double, landmark: Double, road: Double
        var maximum: Double { max(busStop, signal, exit, landmark, road) }
        static let automatic = SearchRadii(busStop: 60, signal: 25, exit: 40, landmark: 150, road: 25)
        static func uniform(_ radius: Double) -> SearchRadii {
            SearchRadii(busStop: radius, signal: radius, exit: radius, landmark: radius, road: radius)
        }
    }

    // MARK: - Chunking and simplification

    struct RouteChunk {
        let coordinates: [GeoCoordinate]   // simplified
        let tolerance: Double              // metres; added to every search radius
        let startChainage: Double
        let endChainage: Double
    }

    private static func chunks(of vertices: [GeoCoordinate], length: Double = 25_000, overlap: Double = 100) -> [RouteChunk] {
        var cumulative = [0.0]
        cumulative.reserveCapacity(vertices.count)
        for i in 1..<vertices.count {
            cumulative.append(cumulative[i - 1] + vertices[i - 1].distance(to: vertices[i]))
        }
        var result: [RouteChunk] = []
        var start = 0
        while start < vertices.count - 1 {
            var end = start + 1
            while end < vertices.count - 1, cumulative[end] - cumulative[start] < length { end += 1 }
            let (simplified, tolerance) = simplify(Array(vertices[start...end]))
            result.append(RouteChunk(coordinates: simplified, tolerance: tolerance,
                                     startChainage: cumulative[start], endChainage: cumulative[end]))
            if end >= vertices.count - 1 { break }
            var next = end
            while next > start + 1, cumulative[end] - cumulative[next - 1] <= overlap { next -= 1 }
            start = max(next, start + 1)
        }
        return result
    }

    /// Douglas-Peucker with a tolerance that grows until the polyline has at most `maxPoints` points
    /// (long queries are slow). The tolerance is returned so the search radius can be widened by it.
    private static func simplify(_ points: [GeoCoordinate], maxPoints: Int = 300) -> ([GeoCoordinate], Double) {
        var tolerance = 15.0
        var result = douglasPeucker(points, tolerance)
        while result.count > maxPoints, tolerance < 500 {
            tolerance *= 1.5
            result = douglasPeucker(points, tolerance)
        }
        return (result, tolerance)
    }

    private static func douglasPeucker(_ points: [GeoCoordinate], _ tolerance: Double) -> [GeoCoordinate] {
        guard points.count > 2 else { return points }
        let originLatitude = points[0].latitude, originLongitude = points[0].longitude
        let kx = 111_320 * cos(originLatitude * .pi / 180), ky = 110_540.0
        let xy: [(x: Double, y: Double)] = points.map {
            (($0.longitude - originLongitude) * kx, ($0.latitude - originLatitude) * ky)
        }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (low, high) = stack.popLast() {
            guard high > low + 1 else { continue }
            let a = xy[low], b = xy[high]
            let dx = b.x - a.x, dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            var farthest = 0.0
            var farthestIndex = -1
            for i in (low + 1)..<high {
                let p = xy[i]
                var t = lengthSquared > 0 ? ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared : 0
                t = min(max(t, 0), 1)
                let d = hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
                if d > farthest { farthest = d; farthestIndex = i }
            }
            if farthestIndex >= 0, farthest > tolerance {
                keep[farthestIndex] = true
                stack.append((low, farthestIndex))
                stack.append((farthestIndex, high))
            }
        }
        return zip(points, keep).filter { $0.1 }.map { $0.0 }
    }

    // MARK: - Query

    private static func query(for chunk: RouteChunk, radii: SearchRadii) -> String {
        let line = chunk.coordinates
            .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
            .joined(separator: ",")
        func around(_ radius: Double) -> String { "(around:\(Int((radius + chunk.tolerance).rounded())),\(line))" }
        return regularQuery(radii: radii, region: around)
    }

    private static func regularQuery(radii: SearchRadii, region around: (Double) -> String) -> String {
        let landmarkFilters = [
            "[amenity~\"^(hospital|school|college|university|library|townhall|place_of_worship)$\"]",
            "[shop=mall]",
            "[tourism~\"^(attraction|museum|viewpoint)$\"]",
            "[historic]"
        ]
        var points = "node\(around(radii.busStop))[highway=bus_stop];"
        points += "node\(around(radii.busStop))[public_transport=platform][bus=yes];"
        points += "nwr\(around(radii.landmark))[railway=station];"
        points += "nwr\(around(radii.landmark))[public_transport=station][station~\"^(train|subway|metro)$\"];"
        points += "node\(around(radii.signal))[highway=traffic_signals];"
        points += "node\(around(radii.exit))[highway=motorway_junction];"
        for filter in landmarkFilters { points += "nwr\(around(radii.landmark))\(filter);" }
        let roads = "way\(around(radii.road))[highway~\"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential)$\"];"
        let motorwayLinks = "way\(around(radii.exit))[highway=motorway_link];"
        return "[out:json][timeout:60];(\(points));out center tags;(\(roads)\(motorwayLinks));out geom tags;"
    }

    private static let tripWideRadius = StopPlacementService.roadTripLandmarkRadius
    private static let tripServiceRadius = StopPlacementService.roadTripServiceRadius
    private static let tripServiceAmenities = ["cafe", "fast_food", "fuel", "charging_station", "restaurant"]
    private static let tripTourism = ["attraction", "museum", "viewpoint", "gallery", "artwork", "zoo", "theme_park"]
    private static let tripLandmarkAmenities = ["hospital", "school", "college", "university", "library", "townhall", "place_of_worship"]

    private static func tripPlaceRadius(_ place: String?) -> Double? {
        switch place {
        case "city": tripWideRadius
        case "town": 5_000
        case "village": 3_000
        default: nil
        }
    }

    static func tripSelection(type: String, tags: [String: String]) -> (kind: StopFeatureKind, radius: Double)? {
        if type == "node", let radius = tripPlaceRadius(tags["place"]) { return (.place, radius) }
        if ["rest_area", "services"].contains(tags["highway"] ?? "")
            || tripServiceAmenities.contains(tags["amenity"] ?? "") { return (.roadsideStop, tripServiceRadius) }
        if tags["shop"] == "mall" || tags["historic"] != nil
            || tripTourism.contains(tags["tourism"] ?? "")
            || tripLandmarkAmenities.contains(tags["amenity"] ?? "")
            || ["park", "nature_reserve"].contains(tags["leisure"] ?? "") { return (.landmark, tripWideRadius) }
        return nil
    }

    static func tripQuery(for chunk: RouteChunk, settlementsOnly: Bool = false) -> String {
        let line = chunk.coordinates
            .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
            .joined(separator: ",")
        func around(_ radius: Double) -> String { "(around:\(Int((radius + chunk.tolerance).rounded())),\(line))" }
        func any(_ values: [String]) -> String { "^(\(values.joined(separator: "|")))$" }
        var points = ""
        for place in ["city", "town", "village"] {
            if let radius = tripPlaceRadius(place) {
                points += "node\(around(radius))[place=\(place)];"
            }
        }
        if settlementsOnly { return "[out:json][timeout:60];(\(points));out center tags;" }
        let nearby = around(tripServiceRadius)
        let wide = around(tripWideRadius)
        points += """
            nwr\(nearby)[highway~"^(rest_area|services)$"];
            nwr\(nearby)[amenity~"\(any(tripServiceAmenities))"];
            nwr\(wide)[tourism~"\(any(tripTourism))"];
            nwr\(wide)[amenity~"\(any(tripLandmarkAmenities))"];
            nwr\(wide)[leisure~"^(park|nature_reserve)$"];
            nwr\(wide)[shop=mall];
            nwr\(wide)[historic];
            """
        return "[out:json][timeout:60];(\(points));out center tags;"
    }

    static func acceptsCachedFeature(type: String, tags: [String: String],
                                     profile: OSMCache.AreaProfile) -> (matches: Bool, road: Bool) {
        switch profile {
        case .regular:
            let selected = AreaResponses.regularSelection(type: type, tags: tags, radii: .automatic)
            return (selected != nil, selected?.road == true)
        case .roadTrip:
            return (tripSelection(type: type, tags: tags) != nil, false)
        }
    }

    // MARK: - Network, retry and cache

    private final class DownloadMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var mobileBytes: Int64?

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let bytes = metrics.transactionMetrics.filter { $0.isCellular || $0.isExpensive }
                .reduce(Int64(0)) { $0 + max(0, $1.countOfResponseBodyBytesReceived) }
            lock.withLock { mobileBytes = bytes }
        }

        func meteredBytes(fallback: Int) -> Int64 {
            lock.withLock { mobileBytes ?? Int64(fallback) }
        }
    }

    private func responseData(for query: String, notBefore: ContinuousClock.Instant? = nil,
                              cacheGeneration: Int64?, progress: ProgressHandler?) async throws
        -> (data: Data, fromNetwork: Bool, cacheGeneration: Int64?, mobileBytes: Int64) {
        if let cached = Self.cachedResponse(for: query), (try? Self.responseElements(cached)) != nil {
            return (cached, false, nil, 0)
        }
        await progress?(.outsideCache)
        if let notBefore { try await ContinuousClock().sleep(until: notBefore) }
        var request = URLRequest(url: endpoint, timeoutInterval: 70)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(("data=" + Self.formEncoded(query)).utf8)
        for attempt in 0... {
            try Task.checkCancellation()
            var retryAfter: TimeInterval?
            do {
                let metrics = DownloadMetrics()
                let (data, response) = try await session.data(for: request, delegate: metrics)
                guard let http = response as? HTTPURLResponse else { throw OSMFeatureProviderError.invalidResponse }
                retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                guard (200..<300).contains(http.statusCode) else {
                    throw OSMFeatureProviderError.httpStatus(http.statusCode)
                }
                _ = try Self.responseElements(data)
                return (data, true, cacheGeneration, metrics.meteredBytes(fallback: data.count))
            } catch {
                try Task.checkCancellation()
                guard let delay = Self.retryDelay(after: error, attempt: attempt, retryAfter: retryAfter) else {
                    throw error
                }
                let deadline = ContinuousClock.now + .seconds(delay)
                await progress?(.retrying(until: deadline))
                try await ContinuousClock().sleep(until: deadline)
                await progress?(.outsideCache)
            }
        }
        throw OSMFeatureProviderError.invalidResponse
    }

    static func retryDelay(after error: Error, attempt: Int, retryAfter: TimeInterval?) -> TimeInterval? {
        guard attempt < 2 else { return nil }
        let delay: TimeInterval = attempt == 0 ? 2 : 5
        if case OSMFeatureProviderError.httpStatus(let status) = error {
            if status == 429 || status == 504 {
                return max(attempt == 0 ? 30 : 60, retryAfter ?? 0)
            }
            guard status == 408 || (500..<600).contains(status) else { return nil }
            return max(delay, retryAfter ?? 0)
        }
        if let error = error as? URLError, error.code == .cancelled { return nil }
        return delay
    }

    private static func formEncoded(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private static func cacheKey(for query: String) -> String {
        SHA256.hash(data: Data(query.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func cachedResponse(for query: String) -> Data? {
        OSMCache.queryResponse(key: cacheKey(for: query))
    }

    private static func storeResponse(_ data: Data, for query: String, generation: Int64, mobileBytes: Int64) {
        OSMCache.storeQueryResponse(data, key: cacheKey(for: query), generation: generation, mobileBytes: mobileBytes)
    }

    // MARK: - Area cache

    private struct AreaResponses {
        struct Work {
            let chunk: RouteChunk
            let cells: Set<OSMAreaCell>?
        }

        let profile: OSMCache.AreaProfile
        let available: Set<OSMAreaCell>

        init(profile: OSMCache.AreaProfile) {
            self.profile = profile
            available = OSMCache.availableCells(profile: profile)
        }

        var decoded: [OSMAreaCell: [[String: Any]]] = [:]

        func plan(_ geometry: RouteGeometry, length: Double, radius: Double,
                  within range: ClosedRange<Double>? = nil) -> [Work] {
            let original: [RouteChunk]
            if let range {
                original = stride(from: range.lowerBound, to: range.upperBound, by: length).map { start in
                    Self.slice(geometry, start: start, end: min(start + length, range.upperBound))
                }
            } else {
                original = OSMFeatureProvider.chunks(of: geometry.vertices, length: length)
            }
            return original.flatMap { chunk -> [Work] in
                let fallback = Work(chunk: chunk, cells: nil)
                guard !available.isEmpty else { return [fallback] }
                if let cells = coveredCells(chunk, radius: radius) { return [Work(chunk: chunk, cells: cells)] }

                // Keep the original network chunks unless a shorter section can actually use the disk cache.
                var pieces: [Work] = []
                var start = chunk.startChainage
                while start < chunk.endChainage {
                    let end = min(start + 1_500, chunk.endChainage)
                    let piece = Self.slice(geometry, start: start, end: end)
                    pieces.append(Work(chunk: piece, cells: coveredCells(piece, radius: radius)))
                    start = end
                }
                guard pieces.contains(where: { $0.cells != nil }) else { return [fallback] }
                var result: [Work] = []
                var index = 0
                while index < pieces.count {
                    let covered = pieces[index].cells != nil
                    var end = index + 1
                    while end < pieces.count, (pieces[end].cells != nil) == covered { end += 1 }
                    let combined = Self.slice(geometry, start: pieces[index].chunk.startChainage,
                                              end: pieces[end - 1].chunk.endChainage)
                    if !covered {
                        result.append(Work(chunk: combined, cells: nil))
                    } else if let cells = coveredCells(combined, radius: radius) {
                        result.append(Work(chunk: combined, cells: cells))
                    } else {
                        result.append(contentsOf: pieces[index..<end])
                    }
                    index = end
                }
                return result
            }
        }

        static func slice(_ geometry: RouteGeometry, start: Double, end: Double) -> RouteChunk {
            let first = geometry.segmentIndex(containing: start)
            let last = geometry.segmentIndex(containing: end)
            var points = [geometry.coordinate(atChainage: start)]
            if first < last { points.append(contentsOf: geometry.vertices[(first + 1)...last]) }
            points.append(geometry.coordinate(atChainage: end))
            let (simplified, tolerance) = OSMFeatureProvider.simplify(points)
            return RouteChunk(coordinates: simplified, tolerance: tolerance, startChainage: start, endChainage: end)
        }

        private func coveredCells(_ chunk: RouteChunk, radius: Double) -> Set<OSMAreaCell>? {
            guard let cells = Self.requiredCells(chunk, radius: radius), cells.isSubset(of: available) else { return nil }
            return cells
        }

        static func requiredCells(_ chunk: RouteChunk, radius: Double) -> Set<OSMAreaCell>? {
            var result = Set<OSMAreaCell>()
            for (a, b) in zip(chunk.coordinates, chunk.coordinates.dropFirst()) {
                guard abs(a.longitude - b.longitude) <= 180,
                      let bounds = OSMBounds.around(a, b, padding: radius + chunk.tolerance + 1),
                      let cells = OSMAreaCell.covering(bounds, limit: 100) else { return nil }
                result.formUnion(cells)
            }
            return result.isEmpty ? nil : result
        }

        mutating func elements(for work: Work, radii: SearchRadii? = nil,
                               settlementsOnly: Bool = false) -> [[String: Any]]? {
            guard let cells = work.cells else { return nil }
            // Deduplicate objects that straddle tiles or match more than one kind of query.
            var unique: [String: [String: Any]] = [:]
            let route = RouteGeometry(vertices: work.chunk.coordinates, legEndVertexIndices: [])
            for cell in cells.sorted(by: { $0.identifier < $1.identifier }) {
                if decoded[cell] == nil {
                    guard let data = OSMCache.response(in: cell, profile: profile) else { return nil }
                    guard let elements = try? OSMFeatureProvider.responseElements(data) else {
                        OSMCache.removeInvalidResponse(in: cell, profile: profile)
                        return nil
                    }
                    if decoded.count >= 6 { decoded.removeAll(keepingCapacity: true) }
                    decoded[cell] = elements
                }
                for item in decoded[cell] ?? [] {
                    guard let type = item["type"] as? String, let id = item["id"] as? Int,
                          let tags = item["tags"] as? [String: String] else { continue }
                    let selection: (radius: Double, road: Bool)?
                    if let radii {
                        selection = Self.regularSelection(type: type, tags: tags, radii: radii)
                    } else {
                        let trip = OSMFeatureProvider.tripSelection(type: type, tags: tags)
                        if settlementsOnly, trip?.kind != .place { continue }
                        selection = trip.map { ($0.radius, false) }
                    }
                    guard let selection, Self.isNear(item, to: route, radius: selection.radius + work.chunk.tolerance,
                                                     isRoad: selection.road) else { continue }
                    unique["\(type)/\(id)"] = item
                }
            }
            return unique.sorted(by: { $0.key < $1.key }).map(\.value)
        }

        static func regularSelection(type: String, tags: [String: String],
                                     radii: SearchRadii) -> (radius: Double, road: Bool)? {
            let highway = tags["highway"] ?? ""
            if type == "way", highway == "motorway_link" { return (radii.exit, true) }
            if type == "way", OSMFeatureProvider.roadClasses.contains(highway) { return (radii.road, true) }
            var radius: Double?
            func include(_ value: Double) { radius = max(radius ?? 0, value) }
            if type == "node", OSMFeatureProvider.isBusStop(tags) { include(radii.busStop) }
            if type == "node", highway == "traffic_signals" { include(radii.signal) }
            if type == "node", highway == "motorway_junction" { include(radii.exit) }
            if OSMFeatureProvider.isTrainOrMetroStation(tags) || OSMFeatureProvider.isLandmark(tags) {
                include(radii.landmark)
            }
            return radius.map { ($0, false) }
        }

        private static func isNear(_ item: [String: Any], to route: RouteGeometry,
                                   radius: Double, isRoad: Bool) -> Bool {
            func point(_ shape: [String: Double]) -> GeoCoordinate? {
                guard let latitude = shape["lat"], let longitude = shape["lon"] else { return nil }
                return GeoCoordinate(latitude: latitude, longitude: longitude)
            }
            if isRoad {
                guard let shape = item["geometry"] as? [[String: Double]] else { return false }
                let coordinates = shape.compactMap(point)
                // Keep ways whose segments intersect the buffered route boxes. The existing
                // intersection and exit parser then checks actual route distance and direction.
                return zip(route.vertices, route.vertices.dropFirst()).contains { a, b in
                    guard let box = OSMBounds.around(a, b, padding: radius) else { return false }
                    return zip(coordinates, coordinates.dropFirst()).contains { u, v in
                        max(u.latitude, v.latitude) >= box.south && min(u.latitude, v.latitude) <= box.north &&
                        max(u.longitude, v.longitude) >= box.west && min(u.longitude, v.longitude) <= box.east
                    }
                }
            }
            let coordinate: GeoCoordinate?
            if let latitude = item["lat"] as? Double, let longitude = item["lon"] as? Double {
                coordinate = GeoCoordinate(latitude: latitude, longitude: longitude)
            } else {
                coordinate = (item["center"] as? [String: Double]).flatMap(point)
            }
            guard let coordinate, coordinate.latitude.isFinite, coordinate.longitude.isFinite else { return false }
            return route.project(coordinate).map { $0.distance <= radius } ?? false
        }
    }

    // MARK: - Parsing

    private struct VertexKey: Hashable {
        let lat: Int, lon: Int
        init(_ c: GeoCoordinate) {
            lat = Int((c.latitude * 1e7).rounded())
            lon = Int((c.longitude * 1e7).rounded())
        }
    }

    private struct RoadWay {
        let id: String
        let highway: String
        let names: [String: String]
        let coordinates: [GeoCoordinate]
        var isRouteWay = false
    }

    private static let roadClasses: Set<String> = [
        "motorway", "trunk", "primary", "secondary", "tertiary", "unclassified", "residential"
    ]
    private static let majorCrossClasses: Set<String> = ["trunk", "primary", "secondary"]

    private static func classRank(_ highway: String) -> Int {
        switch highway {
        case "trunk": return 1
        case "primary": return 2
        case "secondary": return 3
        case "tertiary": return 4
        case "unclassified": return 5
        default: return 6
        }
    }

    static func parse(_ data: Data, chunk: RouteChunk, geometry: RouteGeometry, routeAware: Bool,
                              trip: Bool = false)
        throws -> (features: [StopFeature], ways: [HighwayWay], roads: [NamedRoad]) {
        parse(try responseElements(data), chunk: chunk, geometry: geometry, routeAware: routeAware, trip: trip)
    }

    static func responseElements(_ data: Data) throws -> [[String: Any]] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["remark"] == nil,
              let elements = root["elements"] as? [[String: Any]] else { throw OSMFeatureProviderError.invalidResponse }
        return elements
    }

    private static func parse(_ elements: [[String: Any]], chunk: RouteChunk, geometry: RouteGeometry, routeAware: Bool,
                              trip: Bool = false)
        -> (features: [StopFeature], ways: [HighwayWay], roads: [NamedRoad]) {
        var features: [StopFeature] = []
        var highwayWays: [HighwayWay] = []
        var signals = Set<VertexKey>()
        var roads: [RoadWay] = []

        // Build a junction index before processing links (Overpass ordering is not guaranteed).
        // Match shared OSM vertices rather than guessing whether the closest ramp is an exit.
        var mainlineBearings: [VertexKey: [Double]] = [:]
        var junctionNumbers: [VertexKey: String] = [:]
        var exitCandidates: [VertexKey: (feature: StopFeature, numberOnly: Bool, ramp: Bool)] = [:]
        func registerExit(at vertex: GeoCoordinate, coordinate: GeoCoordinate, id: String,
                          label: HighwayExitNaming.Label, ramp: Bool) {
            let key = VertexKey(vertex)
            if let existing = exitCandidates[key] {
                // Descriptive signposts outrank bare exit numbers. Prefer a verified ramp on ties.
                if existing.numberOnly != label.isExitNumberOnly {
                    if !existing.numberOnly { return }
                } else if existing.ramp != ramp {
                    if existing.ramp { return }
                } else if existing.feature.id <= id { return }
            }
            exitCandidates[key] = (StopFeature(id: id, coordinate: coordinate, kind: .highwayExit,
                name: label.title, names: label.names), label.isExitNumberOnly, ramp)
        }
        if routeAware {
            for item in elements {
                if let tags = item["tags"] as? [String: String], tags["highway"] == "motorway_junction",
                   let lat = item["lat"] as? Double, let lon = item["lon"] as? Double,
                   let number = HighwayExitNaming.junctionNumber(tags) {
                    junctionNumbers[VertexKey(GeoCoordinate(latitude: lat, longitude: lon))] = number
                }
                guard let tags = item["tags"] as? [String: String],
                      tags["highway"] == "motorway" ||
                        (tags["highway"] == "trunk" && tags["expressway"] == "yes"),
                      let shape = item["geometry"] as? [[String: Double]] else { continue }
                let coordinates = shape.compactMap { point -> GeoCoordinate? in
                    guard let lat = point["lat"], let lon = point["lon"] else { return nil }
                    return GeoCoordinate(latitude: lat, longitude: lon)
                }
                let oneway = tags["oneway"] ?? (tags["highway"] == "motorway" ? "yes" : "no")
                for (a, b) in zip(coordinates, coordinates.dropFirst()) where a.distance(to: b) > 0.1 {
                    let bearing = a.bearing(to: b)
                    let allowed = oneway == "-1" ? [bearing + 180] :
                        (["no", "0", "false"].contains(oneway) ? [bearing, bearing + 180] : [bearing])
                    for vertex in [a, b] {
                        mainlineBearings[VertexKey(vertex), default: []].append(contentsOf: allowed)
                    }
                }
            }
        }
        func directedDifference(_ a: Double, _ b: Double) -> Double {
            let difference = abs((a - b).truncatingRemainder(dividingBy: 360))
            return min(difference, 360 - difference)
        }
        func departureProjection(_ vertex: GeoCoordinate) -> RouteGeometry.Projection? {
            guard let bearings = mainlineBearings[VertexKey(vertex)] else { return nil }
            let matches = geometry.candidates(near: vertex, maxDistance: 25).filter { point in
                bearings.contains { directedDifference($0, point.segmentBearing) <= 30 }
            }.sorted { $0.distance < $1.distance }
            guard let best = matches.first,
                  !matches.dropFirst().contains(where: {
                      $0.distance <= best.distance + 5 && abs($0.chainage - best.chainage) > 20
                  }) else { return nil }
            return best
        }

        for item in elements {
            guard let id = item["id"] as? Int else { continue }
            let type = item["type"] as? String ?? "node"
            let tags = item["tags"] as? [String: String] ?? [:]

            // An exit ramp departs a mainline vertex in the route's direction of travel.
            // Entrance ramps terminate there and must never contribute their destination labels.
            if type == "way", tags["highway"] == "motorway_link",
               let shape = item["geometry"] as? [[String: Double]] {
                guard routeAware else { continue }
                let coordinates = shape.compactMap { point -> GeoCoordinate? in
                    guard let lat = point["lat"], let lon = point["lon"] else { return nil }
                    return GeoCoordinate(latitude: lat, longitude: lon)
                }
                guard coordinates.count >= 2 else { continue }
                let oneway = tags["oneway"] ?? "yes" // motorway links are normally one-way
                guard ["yes", "1", "true", "-1"].contains(oneway) else { continue }
                let backwards = oneway == "-1"
                let departure = backwards ? coordinates.last! : coordinates.first!
                guard let projection = departureProjection(departure),
                      let label = HighwayExitNaming.label(tags: tags, direction: backwards ? "backward" : "forward",
                                                          junctionNumber: junctionNumbers[VertexKey(departure)])
                else { continue }
                registerExit(at: departure, coordinate: projection.snapped, id: "way/\(id)",
                             label: label, ramp: true)
                continue
            }

            // Other roads come back with their geometry.
            if type == "way", let highway = tags["highway"], roadClasses.contains(highway),
               let shape = item["geometry"] as? [[String: Double]] {
                let coordinates = shape.compactMap { point -> GeoCoordinate? in
                    guard let lat = point["lat"], let lon = point["lon"] else { return nil }
                    return GeoCoordinate(latitude: lat, longitude: lon)
                }
                guard coordinates.count >= 2 else { continue }
                if highway == "motorway" || highway == "trunk" {
                    highwayWays.append(HighwayWay(id: "way/\(id)", coordinates: coordinates, highway: highway,
                                                  expressway: tags["expressway"] == "yes"))
                }
                roads.append(RoadWay(id: "way/\(id)", highway: highway, names: localizedNames(tags), coordinates: coordinates))
                continue
            }

            // Everything else is a point or has a centre (landmark buildings).
            let coordinate: GeoCoordinate
            if let lat = item["lat"] as? Double, let lon = item["lon"] as? Double {
                coordinate = GeoCoordinate(latitude: lat, longitude: lon)
            } else if let center = item["center"] as? [String: Double], let lat = center["lat"], let lon = center["lon"] {
                coordinate = GeoCoordinate(latitude: lat, longitude: lon)
            } else { continue }

            let names = localizedNames(tags)
            let featureID = "\(type)/\(id)"
            if trip {
                guard let selection = tripSelection(type: type, tags: tags) else { continue }
                let label = selection.kind == .roadsideStop
                    ? roadsideNames(tags, names) : MultilingualStopName(names: names)
                guard let label else { continue }
                let weight = selection.kind == .place
                    ? Double(min(population(tags), 99_999_999)) * 4 + Double(placeScore(tags["place"] ?? "") ?? 0) : 0
                let municipality = MultilingualStopName(names: localizedNames(tags, prefix: "addr:city"),
                                                        defaultTitle: tags["addr:city"] ?? tags["addr:town"] ?? tags["addr:village"])
                features.append(StopFeature(id: featureID, coordinate: coordinate, kind: selection.kind,
                                            name: label.title, names: label.names, weight: weight,
                                            corridorRadius: selection.radius, municipality: municipality))
            } else if tags["highway"] == "motorway_junction" {
                if let label = HighwayExitNaming.label(tags: tags) {
                    // Junctions are a fallback when a valid directional exit ramp has no label.
                    // Where mainline geometry is available, reject opposite-direction junctions.
                    if routeAware, mainlineBearings[VertexKey(coordinate)] != nil,
                       departureProjection(coordinate) == nil { continue }
                    registerExit(at: coordinate, coordinate: coordinate, id: featureID, label: label, ramp: false)
                }
            } else if tags["highway"] == "traffic_signals" {
                signals.insert(VertexKey(coordinate))
            } else if isBusStop(tags), let name = names["default"] {
                features.append(StopFeature(id: featureID, coordinate: coordinate, kind: .busStop,
                                            name: name, names: names))
            } else if isTrainOrMetroStation(tags), let name = names["default"] {
                features.append(StopFeature(id: featureID, coordinate: coordinate, kind: .trainMetroStation,
                                            name: name, names: names))
            } else if isLandmark(tags), let name = names["default"] {
                features.append(StopFeature(id: featureID, coordinate: coordinate, kind: .landmark,
                                            name: name, names: names))
            }
        }

        features += exitCandidates.values.map { $0.feature }
        let intersections = intersections(roads: roads, signals: signals, chunk: chunk, geometry: geometry, routeAware: routeAware)
        features += intersections.features
        let namedRoads = intersections.routeRoads.compactMap { road -> NamedRoad? in
            guard let name = road.names["default"] else { return nil }
            return NamedRoad(id: road.id, name: name, highway: road.highway, coordinates: road.coordinates)
        }
        return (features, highwayWays, namedRoads)
    }

    private static func placeScore(_ place: String) -> Int? {
        switch place {
        case "city": return 3
        case "town": return 2
        case "village": return 1
        default: return nil
        }
    }

    private static func population(_ tags: [String: String]) -> Int {
        Int((tags["population"] ?? "").filter(\.isNumber)) ?? 0
    }

    /// Brand first ("Tim Hortons"), then the place's own name; unnamed rest areas become "Rest Area".
    private static func roadsideNames(_ tags: [String: String], _ names: [String: String]) -> MultilingualStopName? {
        let brandNames = localizedNames(tags, prefix: "brand")
        if let brand = MultilingualStopName(names: brandNames) { return brand }
        if let name = MultilingualStopName(names: names) { return name }
        if tags["highway"] == "rest_area" {
            return MultilingualStopName(names: ["en": "Rest Area", "fr": "Aire de repos"])
        }
        if tags["highway"] == "services" {
            return MultilingualStopName(names: ["en": "Service Area", "fr": "Aire de service"])
        }
        switch tags["amenity"] {
        case "fuel": return MultilingualStopName(names: ["en": "Fuel Station", "fr": "Station-service"])
        case "charging_station": return MultilingualStopName(names: ["en": "EV Charging", "fr": "Borne de recharge"])
        default: return nil
        }
    }

    private static func isBusStop(_ tags: [String: String]) -> Bool {
        tags["highway"] == "bus_stop" || (tags["public_transport"] == "platform" && tags["bus"] == "yes")
    }

    private static func isTrainOrMetroStation(_ tags: [String: String]) -> Bool {
        if tags["railway"] == "station" { return true }
        return tags["public_transport"] == "station"
            && ["train", "subway", "metro"].contains(tags["station"] ?? "")
    }

    private static func isLandmark(_ tags: [String: String]) -> Bool {
        if tags["shop"] == "mall" || tags["historic"] != nil { return true }
        if let tourism = tags["tourism"], ["attraction", "museum", "viewpoint"].contains(tourism) { return true }
        if let amenity = tags["amenity"],
           ["hospital", "school", "college", "university", "library", "townhall", "place_of_worship"].contains(amenity) { return true }
        return false
    }

    /// "default" holds the untagged name; `name:en`, `name:fr`, ... become "en", "fr", ...
    static func localizedNames(_ tags: [String: String], prefix: String = "name") -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in tags {
            if key == prefix { result["default"] = value }
            else if key.hasPrefix(prefix + ":") {
                let language = String(key.dropFirst(prefix.count + 1))
                // Exclude metadata such as name:etymology and name:pronunciation.
                if language.range(of: "^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil {
                    result[language] = value
                }
            }
        }
        return MultilingualStopName(names: result)?.names ?? [:]
    }

    // MARK: Intersections

    /// Route-aware mode (automatic generation): a junction is where a way running along the route meets at
    /// least one other way; the stop is named after the cross street only. Major = signals or a
    /// trunk/primary/secondary cross street.
    /// Otherwise (naming a tapped point, no real route): any junction of two named roads, named "A & B".
    private static func intersections(roads inputRoads: [RoadWay], signals: Set<VertexKey>, chunk: RouteChunk,
                                      geometry: RouteGeometry, routeAware: Bool)
        -> (features: [StopFeature], routeRoads: [RoadWay]) {
        var roads = inputRoads
        let low = max(0, chunk.startChainage - 200)
        let high = min(geometry.totalLength, chunk.endChainage + 200)
        let canProject = routeAware && low <= high

        if canProject {
            for index in roads.indices {
                roads[index].isRouteWay = runsAlongRoute(roads[index].coordinates, geometry: geometry, window: low...high)
            }
        }

        var waysAtVertex: [VertexKey: Set<Int>] = [:]
        var coordinateAtVertex: [VertexKey: GeoCoordinate] = [:]
        for (index, road) in roads.enumerated() {
            for coordinate in road.coordinates {
                let key = VertexKey(coordinate)
                waysAtVertex[key, default: []].insert(index)
                coordinateAtVertex[key] = coordinate
            }
        }

        var result: [StopFeature] = []
        for (key, indices) in waysAtVertex where indices.count >= 2 {
            guard let coordinate = coordinateAtVertex[key] else { continue }
            let here = indices.sorted().map { roads[$0] }
            let ranked: ([RoadWay]) -> [RoadWay] = { list in
                list.filter { $0.names["default"] != nil }.sorted {
                    let a = classRank($0.highway), b = classRank($1.highway)
                    if a != b { return a < b }
                    return ($0.names["default"] ?? "") < ($1.names["default"] ?? "")
                }
            }

            let name: String
            var names: [String: String] = [:]
            let isMajor: Bool
            if canProject {
                let along = here.filter(\.isRouteWay), cross = here.filter { !$0.isRouteWay && $0.highway != "motorway" }
                guard !along.isEmpty, !cross.isEmpty,
                      let projection = geometry.project(coordinate, window: low...high), projection.distance <= 20,
                      let best = ranked(cross).first, let defaultName = best.names["default"] else { continue }
                name = defaultName
                names = best.names
                isMajor = signals.contains(key) || cross.contains { majorCrossClasses.contains($0.highway) }
            } else {
                var seenNames = Set<String>()
                let top = ranked(here).filter { seenNames.insert($0.names["default"] ?? "").inserted }.prefix(2)
                guard top.count == 2 else { continue }
                guard let label = MultilingualStopName.combining(
                    top.compactMap { MultilingualStopName(names: $0.names) }, separator: " & ", streetIntersection: true
                ) else { continue }
                name = label.title
                names = label.names
                isMajor = signals.contains(key) || here.contains { majorCrossClasses.contains($0.highway) }
            }
            names["default"] = name
            result.append(StopFeature(id: "intersection/\(key.lat),\(key.lon)", coordinate: coordinate,
                                      kind: isMajor ? .signalizedMajorIntersection : .minorIntersection,
                                      name: name, names: names))
        }
        return (result, roads.filter { $0.isRouteWay })
    }

    /// True if some segment of the way lies within 20 m of the route and runs within 30 degrees of it.
    private static func runsAlongRoute(_ coordinates: [GeoCoordinate], geometry: RouteGeometry,
                                       window: ClosedRange<Double>) -> Bool {
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            let middle = GeoCoordinate(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
            guard let projection = geometry.project(middle, window: window), projection.distance <= 20 else { continue }
            let raw = abs(a.bearing(to: b) - geometry.bearing(atChainage: projection.chainage)).truncatingRemainder(dividingBy: 360)
            let difference = min(raw, 360 - raw)
            if min(difference, abs(180 - difference)) <= 30 { return true }
        }
        return false
    }

    // MARK: - Naming (manual waypoints)

    private func resolvedName(for feature: StopFeature) -> String? {
        let name = feature.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        if feature.kind == .highwayExit {
            let destination = feature.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let destination, !destination.isEmpty { return destination }
            let ref = feature.ref?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ref, !ref.isEmpty { return "Exit \(ref)" }
        }
        return nil
    }

    /// Naming order for a tapped point: bus stop, cross street (major, then minor), landmark.
    private func namingPriority(_ kind: StopFeatureKind) -> Int {
        switch kind {
        case .busStop: return 0
        case .trainMetroStation: return 1
        case .signalizedMajorIntersection: return 2
        case .minorIntersection: return 3
        case .landmark: return 4
        case .highwayExit, .place, .roadsideStop: return 5
        }
    }
}
