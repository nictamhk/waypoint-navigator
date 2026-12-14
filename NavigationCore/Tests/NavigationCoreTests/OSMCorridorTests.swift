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
        let route = RouteGeometry(vertices: [start, start.offset(eastMeters: 0, northMeters: 600_000)],
                                  legEndVertexIndices: [])
        let spacing = try XCTUnwrap(StopPlacementService.RoadTripSpacing(geometry: route,
                                                                        expectedTravelTime: 43_200, hours: 2))
        let windows = spacing.forecastCacheRanges()
        XCTAssertGreaterThanOrEqual(windows.count, 2)
        let first = try XCTUnwrap(windows.first)
        XCTAssertEqual(first.lowerBound, 0.5 * spacing.interval - 10_000, accuracy: 1)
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

        let result = try await StopPlacementService.planRoadTrip(geometry: route, expectedTravelTime: 36_000, hours: 2) { range in
            windows.append(range)
            switch windows.count {
            case 1: return [first]
            case 2: return [second]
            default: return []
            }
        }.get()

        XCTAssertEqual(result.stops.dropFirst().prefix(2).map(\.featureID), ["fuel", "rest"])
        XCTAssertGreaterThanOrEqual(windows.count, 2)
        XCTAssertEqual(windows[1].lowerBound, 1.95 * interval - 10_000, accuracy: 1)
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

    func testRoadTripCanLimitSearchToStopWindowsAndFallBackToTimedStops() async throws {
        let start = GeoCoordinate(latitude: 45, longitude: -75)
        let route = RouteGeometry(vertices: [start, start.offset(eastMeters: 0, northMeters: 600_000)],
                                  legEndVertexIndices: [])
        let interval = route.totalLength / 6
        var ranges: [ClosedRange<Double>] = []
        let result = try await StopPlacementService.planRoadTrip(geometry: route, expectedTravelTime: 21_600,
                                                               hours: 1) { range in
            ranges.append(range)
            return []
        }.get()
        XCTAssertFalse(ranges.isEmpty)
        XCTAssertEqual(ranges[0].lowerBound, 0.5 * interval - 10_000, accuracy: 1)
        XCTAssertEqual(result.stops[1].chainage, interval, accuracy: 1)
        XCTAssertTrue(result.stops[1].needsAddress)
        XCTAssertTrue(ranges.allSatisfy { $0.upperBound - $0.lowerBound <= interval + 20_001 })
    }

    func testTwoHourRoadTripBoundsIncludeTheFinalLeg() throws {
        let start = GeoCoordinate(latitude: 45, longitude: -75)
        let route = RouteGeometry(vertices: [start, start.offset(eastMeters: 0, northMeters: 190_000)],
                                  legEndVertexIndices: [])
        let duration = 3.8 * 3_600
        let latePoint = route.coordinate(atChainage: route.totalLength * 2.9 / 3.8)
        let tooLate = StopFeature(id: "late", coordinate: latePoint, kind: .roadsideStop, name: "Late rest area")
        let earlyPoint = route.coordinate(atChainage: route.totalLength * 1.2 / 3.8)
        let early = StopFeature(id: "early", coordinate: earlyPoint, kind: .roadsideStop, name: "Early rest area")
        let result = try StopPlacementService.generateTrip(geometry: route, expectedTravelTime: duration, hours: 2,
                                                           features: [early, tooLate]).get()
        let bounds = try XCTUnwrap(StopPlacementService.roadTripLegTimeRange(hours: 2))
        XCTAssertEqual(bounds, 3_600...10_800)
        XCTAssertEqual(result.stops.count, 3)
        XCTAssertEqual(result.stops[1].featureID, "early")
        for (from, to) in zip(result.stops, result.stops.dropFirst()) {
            XCTAssertTrue(bounds.contains((to.chainage - from.chainage) / route.totalLength * duration))
        }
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
             "tags": ["amenity": "charging_station", "name:fr": "Recharge", "addr:city": "Saint-Jérôme"]],
            ["id": 2, "type": "node", "lat": 45.0, "lon": -74.7, "tags": ["tourism": "museum", "name": "Museum"]],
            ["id": 3, "type": "node", "lat": 45.0, "lon": -74.6, "tags": ["place": "village", "name": "Village"]],
            ["id": 4, "type": "node", "lat": 45.0, "lon": -74.5, "tags": ["highway": "bus_stop", "name": "Bus"]]
        ]
        let result = try OSMFeatureProvider.parse(JSONSerialization.data(withJSONObject: ["elements": items]),
                                                  chunk: chunk, geometry: route, routeAware: false, trip: true).features
        XCTAssertEqual(result.map(\.kind), [.roadsideStop, .landmark, .place])
        XCTAssertEqual(result.map(\.corridorRadius), [1_000, 10_000, 3_000])
        XCTAssertEqual(result.first?.names["fr"], "Recharge")
        XCTAssertEqual(result.first?.municipality?.title, "Saint-Jérôme")
    }

    func testRoadTripQualifiesFacilitiesAndAttractionsButLeavesMunicipalitiesAlone() throws {
        let origin = GeoCoordinate(latitude: 45, longitude: -75)
        let route = RouteGeometry(vertices: [origin, origin.offset(eastMeters: 0, northMeters: 100_000)],
                                  legEndVertexIndices: [])
        let coordinate = route.coordinate(atChainage: route.totalLength * 0.45)
        let city = try XCTUnwrap(MultilingualStopName(names: [:], defaultTitle: "Saint-Jérôme"))
        let fuel = StopFeature(id: "fuel", coordinate: coordinate, kind: .roadsideStop, name: "Petro-Canada",
                               municipality: city)
        let museum = StopFeature(id: "museum", coordinate: coordinate, kind: .landmark, name: "Museum",
                                 names: ["en": "Museum", "fr": "Musée"])
        let nearby = StopFeature(id: "town", coordinate: coordinate, kind: .place, name: "Prévost")

        func stop(_ features: [StopFeature]) throws -> PlacedStop {
            let result = try StopPlacementService.generateTrip(geometry: route, expectedTravelTime: 9_000,
                                                               hours: 1, features: features).get()
            return try XCTUnwrap(result.stops.dropFirst().dropLast().first)
        }
        XCTAssertEqual(try stop([fuel, nearby]).name, "Petro-Canada, Saint-Jérôme")
        let landmark = try stop([museum, nearby])
        XCTAssertEqual(landmark.names["fr"], "Musée, Prévost")
        XCTAssertEqual(landmark.unqualifiedRoadTripName?.qualified(by: city).names["fr"], "Musée, Saint-Jérôme")
        XCTAssertEqual(try stop([nearby]).name, "Prévost")
        let alreadyQualified = try XCTUnwrap(MultilingualStopName(names: [:], defaultTitle: "Petro-Canada, Saint-Jérôme"))
        XCTAssertEqual(alreadyQualified.qualified(by: city), alreadyQualified)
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
