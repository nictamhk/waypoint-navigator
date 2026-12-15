import XCTest
@testable import NavigationCore

final class SavedStopPlacementTests: XCTestCase {
    private let origin = GeoCoordinate(latitude: 45, longitude: -75)

    private func point(_ north: Double, east: Double = 0) -> GeoCoordinate {
        origin.offset(eastMeters: east, northMeters: north)
    }

    private func saved(_ north: Double, east: Double = 0, bearing: Double = 0,
                       kind: StopFeatureKind = .busStop) -> SavedStopCandidate {
        SavedStopCandidate(feature: StopFeature(id: "saved", coordinate: point(north, east: east),
                                               kind: kind, name: "West Park"), bearing: bearing)
    }

    func testSavedPhysicalLocationWinsOnlyInsideEligibleWindow() {
        let geometry = RouteGeometry(vertices: [origin, point(1_500)], legEndVertexIndices: [])
        let bus = StopFeature(id: "osm", coordinate: point(501), kind: .busStop, name: "Park")
        func place(_ stops: [SavedStopCandidate]) -> [PlacedStop] {
            StopPlacementService.generate(geometry: geometry, interval: 500, features: [bus], savedStops: stops).stops
        }
        let expected = place([])
        XCTAssertEqual(expected[1].featureID, "osm")
        let valid = saved(525, east: 1)
        let placed = place([valid])
        XCTAssertEqual(placed[1].featureID, "saved")
        XCTAssertEqual(placed[1].coordinate, valid.feature.coordinate)
        XCTAssertEqual(placed.first, expected.first)
        XCTAssertEqual(placed.last, expected.last)
        for invalid in [saved(490), saved(551), saved(510, east: 9), saved(515, bearing: 180),
                        saved(510, bearing: 90), saved(510, kind: .roadsideStop), saved(510, kind: .highwayExit)] {
            XCTAssertEqual(place([invalid]), expected)
        }
        let fallback = StopPlacementService.generate(geometry: geometry, interval: 500, features: [],
                                                      addressFallback: true, savedStops: [valid])
        XCTAssertEqual(fallback.stops[1].coordinate, valid.feature.coordinate)
    }

    func testHighwayReuseRequiresAnEligibleExitAndMatchingDirection() {
        let geometry = RouteGeometry(vertices: [origin, point(5_000)], legEndVertexIndices: [])
        let way = HighwayWay(id: "road", coordinates: geometry.vertices, highway: "motorway", expressway: true)
        let exit = StopFeature(id: "exit", coordinate: point(2_300), kind: .highwayExit, name: "West Park")
        func stops(_ candidates: [SavedStopCandidate], features: [StopFeature]) -> [PlacedStop] {
            StopPlacementService.generate(geometry: geometry, interval: 500, features: features, highwayWays: [way],
                                          expressMode: true, savedStops: candidates).stops
        }
        let compatible = saved(2_310, kind: .highwayExit)
        XCTAssertEqual(stops([compatible], features: [exit])[1].featureID, "saved")
        XCTAssertEqual(stops([compatible], features: []).count, 2)
        for invalid in [saved(2_310), saved(2_310, bearing: 180, kind: .highwayExit), saved(2_365, kind: .highwayExit)] {
            XCTAssertEqual(stops([invalid], features: [exit])[1].featureID, "exit")
        }
    }
}
