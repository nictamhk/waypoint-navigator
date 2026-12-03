import XCTest
@testable import NavigationCore

final class HighwayExitNamingTests: XCTestCase {
    func testDescriptiveNamesExcludeExitNumberButKeepConnectingHighway() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "ref": "127", "destination:street:en": "Woodroffe Avenue",
            "destination:street:fr": "avenue Woodroffe", "destination:ref": "16"
        ], direction: "forward"))
        XCTAssertEqual(label.names["en"], "Woodroffe Avenue · 16")
        XCTAssertEqual(label.names["fr"], "avenue Woodroffe · 16")
        XCTAssertFalse(label.title.contains("127"))
    }

    func testExitNumberFallbackIsBilingual() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: ["ref": "127A"]))
        XCTAssertEqual(label.names["en"], "Exit 127A")
        XCTAssertEqual(label.names["fr"], "Sortie 127A")
        XCTAssertTrue(label.isExitNumberOnly)
    }

    func testDirectionalAndLaneTagsDoNotMixOppositeDirections() throws {
        let tags = ["destination:lanes:forward": "Ottawa;Ottawa|Kanata",
                    "destination:lanes:backward": "Montréal", "ref": "42"]
        XCTAssertEqual(HighwayExitNaming.label(tags: tags, direction: "forward")?.title,
                       "Ottawa · Kanata")
        XCTAssertEqual(HighwayExitNaming.label(tags: tags, direction: "backward")?.title,
                       "Montréal")
    }

    func testNamedJunctionTakesPriorityOverRef() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "ref": "12", "name:en": "West Interchange", "name:fr": "Échangeur Ouest"
        ]))
        XCTAssertEqual(label.names["en"], "West Interchange")
        XCTAssertEqual(label.names["fr"], "Échangeur Ouest")
    }

    func testOnlyDirectionalExitRampsAndDescriptiveLabelsAreSelected() throws {
        let route = [
            GeoCoordinate(latitude: 45.0, longitude: -75.0),
            GeoCoordinate(latitude: 45.01, longitude: -75.0),
            GeoCoordinate(latitude: 45.02, longitude: -75.0),
            GeoCoordinate(latitude: 45.03, longitude: -75.0)
        ]
        let geometry = RouteGeometry(vertices: route, legEndVertexIndices: [])
        func shape(_ coords: [GeoCoordinate]) -> [[String: Double]] {
            coords.map { ["lat": $0.latitude, "lon": $0.longitude] }
        }
        func way(_ id: Int, _ coords: [GeoCoordinate], _ tags: [String: String]) -> [String: Any] {
            ["type": "way", "id": id, "geometry": shape(coords), "tags": tags]
        }
        let east = GeoCoordinate(latitude: 45.011, longitude: -74.999)
        let west = GeoCoordinate(latitude: 45.019, longitude: -75.001)
        let opposite = route.reversed().map {
            GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude - 0.0001)
        }
        let elements: [[String: Any]] = [
            // A descriptive entry ramp must not be selected.
            way(1, [east, route[1]], ["highway": "motorway_link", "destination": "Entrance"]),
            // A reversed OSM way with oneway=-1 departs the motorway.
            way(2, [west, route[2]], ["highway": "motorway_link", "oneway": "-1",
                                      "destination:backward": "Correct Reverse Way"]),
            way(3, [route[1], east], ["highway": "motorway_link",
                                      "destination:street:en": "Main Street",
                                      "destination:street:fr": "rue Main", "junction:ref": "12"]),
            ["type": "node", "id": 4, "lat": route[1].latitude, "lon": route[1].longitude,
             "tags": ["highway": "motorway_junction", "ref": "12"]],
            way(5, route, ["highway": "motorway", "oneway": "yes"]),
            way(6, opposite, ["highway": "motorway", "oneway": "yes"]),
            way(7, [opposite[1], west], ["highway": "motorway_link", "destination": "Opposite carriageway"])
        ]
        let chunk = OSMFeatureProvider.RouteChunk(coordinates: route, tolerance: 0,
                                                   startChainage: 0, endChainage: geometry.totalLength)
        let data = try JSONSerialization.data(withJSONObject: ["elements": elements])
        let exits = try OSMFeatureProvider.parse(data, chunk: chunk, geometry: geometry, routeAware: true)
            .features.filter { $0.kind == .highwayExit }
        XCTAssertEqual(Set(exits.map(\.id)), Set(["way/2", "way/3"]))
        let main = try XCTUnwrap(exits.first { $0.id == "way/3" })
        XCTAssertEqual(main.names["en"], "Main Street")
        XCTAssertEqual(main.names["fr"], "rue Main")
    }
}
