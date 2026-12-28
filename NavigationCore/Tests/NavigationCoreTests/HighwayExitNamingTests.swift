import XCTest
@testable import NavigationCore

final class HighwayExitNamingTests: XCTestCase {
    func testExplicitExitNumberAndConnectingHighway() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "ref": "127", "destination:street:en": "Woodroffe Avenue",
            "destination:street:fr": "avenue Woodroffe", "destination:ref": "16"
        ], direction: "forward"))
        XCTAssertEqual(label.names["en"], "Exit 127: Woodroffe Avenue - 16")
        XCTAssertEqual(label.names["fr"], "Sortie 127 : avenue Woodroffe - 16")
    }

    func testBilingualSignAndLocalizedExitNumber() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "destination:ref": "16", "destination:street": "Woodroffe Avenue; Avenue Woodroffe",
            "destination": "Nepean"
        ]))
        XCTAssertEqual(label.title, "Exit 16: Woodroffe Avenue - Nepean")
        XCTAssertEqual(label.names["fr"], "Sortie 16 : avenue Woodroffe - Nepean")
        XCTAssertEqual(label.names["yue"], "16號出口：Woodroffe Avenue - Nepean")
    }

    func testEachStreetUsesCurrentPreferenceAndPreservesOverrides() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "junction:ref": "16", "destination:street": "Pinecrest Road; Greenbank Road", "destination": "Nepean"
        ]))
        var names = LocalizedText(label.names)
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr"),
                       "Sortie 16 : ch Pinecrest; ch Greenbank - Nepean")
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr", translates: false),
                       "Sortie 16 : Pinecrest Road; Greenbank Road - Nepean")
        XCTAssertEqual(StreetNameNormalizer.spokenName(names, language: "fr").first?.text,
                       "Sortie 16 : Chemin Pinecrest; Chemin Greenbank - Nepean")
        names.values["fr"] = "Mon arrêt"
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr", translates: false), "Mon arrêt")
    }

    func testExitNumberFallbackIsBilingual() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: ["ref": "127A"]))
        XCTAssertEqual(label.names["en"], "Exit 127A")
        XCTAssertEqual(label.names["fr"], "Sortie 127A")
        XCTAssertEqual(label.names["yue"], "127A號出口")
        XCTAssertEqual(StreetNameNormalizer.displayName(LocalizedText(label.names), language: "zh-Hant"), "127A號出口")
        XCTAssertTrue(label.isExitNumberOnly)
    }

    func testDirectionalAndLaneTagsDoNotMixOppositeDirections() throws {
        let tags = ["destination:lanes:forward": "Ottawa;Ottawa|Kanata",
                    "destination:lanes:backward": "Montréal", "ref": "42"]
        XCTAssertEqual(HighwayExitNaming.label(tags: tags, direction: "forward")?.title,
                       "Exit 42: Ottawa · Kanata")
        XCTAssertEqual(HighwayExitNaming.label(tags: tags, direction: "backward")?.title,
                       "Exit 42: Montréal")
    }

    func testNamedJunctionRetainsItsNameAfterRef() throws {
        let label = try XCTUnwrap(HighwayExitNaming.label(tags: [
            "ref": "12", "name:en": "West Interchange", "name:fr": "Échangeur Ouest"
        ]))
        XCTAssertEqual(label.names["en"], "Exit 12: West Interchange")
        XCTAssertEqual(label.names["fr"], "Sortie 12 : Échangeur Ouest")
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
                                      "destination:street:fr": "rue Main"]),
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
        XCTAssertEqual(main.names["en"], "Exit 12: Main Street")
        XCTAssertEqual(main.names["fr"], "Sortie 12 : rue Main")
    }
}
