import Foundation
import XCTest
@testable import NavigationCore

final class OSMCorridorTests: XCTestCase {
    func testTemporaryOSMFailuresRetryWithBackoffAndRespectRateLimits() {
        XCTAssertEqual(OSMFeatureProvider.retryDelay(after: URLError(.notConnectedToInternet),
                                                     attempt: 0, retryAfter: nil), 2)
        XCTAssertEqual(OSMFeatureProvider.retryDelay(after: OSMFeatureProviderError.httpStatus(503),
                                                     attempt: 1, retryAfter: nil), 5)
        XCTAssertEqual(OSMFeatureProvider.retryDelay(after: OSMFeatureProviderError.httpStatus(429),
                                                     attempt: 0, retryAfter: 45), 45)
        XCTAssertNil(OSMFeatureProvider.retryDelay(after: OSMFeatureProviderError.httpStatus(503),
                                                   attempt: 2, retryAfter: nil))
        XCTAssertNil(OSMFeatureProvider.retryDelay(after: OSMFeatureProviderError.httpStatus(400),
                                                   attempt: 0, retryAfter: nil))
        XCTAssertNil(OSMFeatureProvider.retryDelay(after: URLError(.cancelled), attempt: 0, retryAfter: nil))
    }

    func testRoadTripCacheForecastSkipsCorridorBeforeFirstLikelyStop() throws {
        let start = GeoCoordinate(latitude: 45, longitude: -75)
        let route = RouteGeometry(vertices: [start, start.offset(eastMeters: 0, northMeters: 240_000)],
                                  legEndVertexIndices: [])
        let spacing = try XCTUnwrap(StopPlacementService.RoadTripSpacing(geometry: route,
                                                                        expectedTravelTime: 43_200, hours: 2))
        let windows = spacing.forecastCacheRanges()
        XCTAssertGreaterThanOrEqual(windows.count, 2)
        let first = try XCTUnwrap(windows.first)
        XCTAssertEqual(first.lowerBound, spacing.interval - 10_000, accuracy: 1)
        XCTAssertEqual(first.upperBound, 1.5 * spacing.interval + 10_000, accuracy: 1)
        let entireRoute = OSMFeatureProvider.missingRouteCells(for: route, radius: 10_000, available: [], limit: 10_000)
        let forecast = OSMFeatureProvider.missingRouteCells(for: route, radius: 10_000, available: [],
                                                           limit: 10_000, within: windows)
        XCTAssertFalse(forecast.isEmpty)
        XCTAssertTrue(Set(forecast).isSubset(of: Set(entireRoute)))
        XCTAssertGreaterThan(entireRoute.count, forecast.count)
        XCTAssertFalse(forecast.contains(try XCTUnwrap(entireRoute.first)))
    }

    func testRoadTripLooksUpTheNextWindowFromTheStopItActuallyChose() async throws {
        let start = GeoCoordinate(latitude: 45, longitude: -75)
        let route = RouteGeometry(vertices: [start, start.offset(eastMeters: 0, northMeters: 200_000)],
                                  legEndVertexIndices: [])
        let interval = route.totalLength / 5
        let first = StopFeature(id: "fuel", coordinate: route.coordinate(atChainage: 1.45 * interval),
                                kind: .roadsideStop, name: "Fuel")
        let second = StopFeature(id: "rest", coordinate: route.coordinate(atChainage: 2.9 * interval),
                                 kind: .roadsideStop, name: "Rest Area")
        var windows: [ClosedRange<Double>] = []

        let result = try await StopPlacementService.planRoadTrip(geometry: route, expectedTravelTime: 36_000, hours: 2) {
            range, settlementsOnly in
            XCTAssertFalse(settlementsOnly)
            windows.append(range)
            switch windows.count {
            case 1: return ([first], true)
            case 2: return ([second], true)
            default: return ([], false)
            }
        }.get()

        XCTAssertEqual(result.stops.dropFirst().prefix(2).map(\.featureID), ["fuel", "rest"])
        XCTAssertGreaterThanOrEqual(windows.count, 2)
        XCTAssertEqual(windows[1].lowerBound, 2.45 * interval - 10_000, accuracy: 1)
    }

    func testCorridorPlansOnlyMissingCellsAndHonoursBudget() {
        let origin = GeoCoordinate(latitude: 45, longitude: -75)
        let destination = origin.offset(eastMeters: 20_000, northMeters: 0)
        let route = RouteGeometry(vertices: [origin, destination], legEndVertexIndices: [])
        let regular = OSMFeatureProvider.missingRouteCells(for: route, radius: 150, available: [], limit: 128)
        let roadTrip = OSMFeatureProvider.missingRouteCells(for: route, radius: 10_000, available: [], limit: 128)

        XCTAssertFalse(regular.isEmpty)
        XCTAssertTrue(Set(regular).isSubset(of: Set(roadTrip)))
        XCTAssertGreaterThan(roadTrip.count, regular.count)
        XCTAssertEqual(OSMFeatureProvider.missingRouteCells(for: route, radius: 10_000, available: [], limit: 2),
                       Array(roadTrip.prefix(2)))
        XCTAssertTrue(OSMFeatureProvider.missingRouteCells(for: route, radius: 150,
                                                          available: Set(regular), limit: 128).isEmpty)
        XCTAssertEqual(OSMFeatureProvider.missingRouteCells(for: route, radius: 150,
                                                           available: Set(regular.dropFirst()), limit: 128),
                       Array(regular.prefix(1)))
    }

    func testRoadTripSourcesAgreeOnFeaturesAndKeepingRoadsOutOfTheCache() throws {
        let origin = GeoCoordinate(latitude: 45, longitude: -75)
        let destination = origin.offset(eastMeters: 100_000, northMeters: 0)
        let route = RouteGeometry(vertices: [origin, destination], legEndVertexIndices: [])
        let chunk = OSMFeatureProvider.RouteChunk(coordinates: route.vertices, tolerance: 15,
                                                  startChainage: 0, endChainage: route.totalLength)
        let query = OSMFeatureProvider.tripQuery(for: chunk)
        for amenity in ["cafe", "fast_food", "fuel", "charging_station", "restaurant"] {
            XCTAssertTrue(OSMFeatureProvider.acceptsCachedFeature(type: "node", tags: ["amenity": amenity],
                                                                  profile: .roadTrip).matches)
            XCTAssertTrue(query.contains(amenity))
        }
        XCTAssertTrue(query.contains("nwr(around:1015,"))
        XCTAssertTrue(query.contains("nwr(around:10015,"))
        XCTAssertFalse(OSMFeatureProvider.acceptsCachedFeature(type: "way", tags: ["highway": "primary"],
                                                               profile: .roadTrip).matches)
        XCTAssertTrue(OSMFeatureProvider.acceptsCachedFeature(type: "way", tags: ["highway": "primary"],
                                                              profile: .regular).road)

        let items: [[String: Any]] = [
            ["id": 1, "type": "node", "lat": 45.0, "lon": -74.8,
             "tags": ["amenity": "charging_station", "name:fr": "Recharge"]],
            ["id": 2, "type": "node", "lat": 45.0, "lon": -74.7, "tags": ["tourism": "museum", "name": "Museum"]],
            ["id": 3, "type": "node", "lat": 45.0, "lon": -74.6, "tags": ["place": "village", "name": "Village"]],
            ["id": 4, "type": "node", "lat": 45.0, "lon": -74.5, "tags": ["highway": "bus_stop", "name": "Bus"]]
        ]
        let result = try OSMFeatureProvider.parse(JSONSerialization.data(withJSONObject: ["elements": items]),
                                                  chunk: chunk, geometry: route, routeAware: false, trip: true).features
        XCTAssertEqual(result.map(\.kind), [.roadsideStop, .landmark, .place])
        XCTAssertEqual(result.map(\.corridorRadius), [1_000, 10_000, 3_000])
        XCTAssertEqual(result.first?.names["fr"], "Recharge")
    }

    func testSelectedRoadTripDestinationsUseActualCoordinatesAndRespectRadius() throws {
        let origin = GeoCoordinate(latitude: 45, longitude: -75)
        let destination = origin.offset(eastMeters: 0, northMeters: 100_000)
        let route = RouteGeometry(vertices: [origin, destination], legEndVertexIndices: [])
        let atWindow = route.coordinate(atChainage: route.totalLength * 0.45)
        let fuel = atWindow.offset(eastMeters: 900, northMeters: 0)
        let museum = atWindow.offset(eastMeters: 9_000, northMeters: 0)
        let tooFarForFuel = atWindow.offset(eastMeters: 1_100, northMeters: 0)
        let tooFarForMuseum = atWindow.offset(eastMeters: 11_000, northMeters: 0)
        func features(fuel: GeoCoordinate, museum: GeoCoordinate) -> [StopFeature] {
            [
                StopFeature(id: "fuel", coordinate: fuel, kind: .roadsideStop, name: "Fuel"),
                StopFeature(id: "museum", coordinate: museum, kind: .landmark, name: "Museum")
            ]
        }
        func selected(_ features: [StopFeature]) throws -> PlacedStop {
            let result = try StopPlacementService.generateTrip(geometry: route, expectedTravelTime: 9_000,
                                                               hours: 1, features: features).get()
            return try XCTUnwrap(result.stops.dropFirst().dropLast().first)
        }
        let serviceStop = try selected(features(fuel: fuel, museum: museum))
        XCTAssertEqual(serviceStop.featureID, "fuel")
        XCTAssertEqual(serviceStop.coordinate, fuel)
        let landmark = try selected(features(fuel: tooFarForFuel, museum: museum))
        XCTAssertEqual(landmark.featureID, "museum")
        XCTAssertEqual(landmark.coordinate, museum)
        XCTAssertTrue(try selected(features(fuel: tooFarForFuel, museum: tooFarForMuseum)).needsAddress)
    }
}
