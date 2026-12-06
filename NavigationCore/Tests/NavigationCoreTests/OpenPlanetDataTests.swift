import Foundation
import XCTest
@testable import NavigationCore

final class OpenPlanetDataTests: XCTestCase {
    func testTileKeepsLocalizedExitDestinationsAndRoadGeometry() throws {
        var decoder = makeDecoder(data: tile)
        var features: [OpenPlanetData.CacheFeature] = []
        try decoder.read { feature, _ in features.append(feature) }

        XCTAssertEqual(features.map(\.type), ["node", "way"])
        XCTAssertEqual(features.first?.tags["highway"], "bus_stop")
        XCTAssertEqual(features.last?.tags["destination:street:fr"], "Rive-Sud")
        XCTAssertEqual(features.last?.tags["highway"], "motorway_link")
        XCTAssertEqual(features.last?.geometry?.count, 2)
        XCTAssertEqual(features.last?.geometry?.first?.lat, 0)
        XCTAssertGreaterThan(features.last?.geometry?.last?.lat ?? 0, 0)
    }

    func testCorruptSnapshotCannotBeAcceptedAsComplete() {
        var decoder = makeDecoder(data: Data(tile.dropLast()))
        XCTAssertThrowsError(try decoder.read { _, _ in })
        XCTAssertEqual(OpenPlanetData.checksum(Data("123456789".utf8)), 0xe3069283)
    }

    private func makeDecoder(data: Data) -> OpenPlanetData.TileDecoder {
        let root = OpenPlanetData.Tile(zoom: 0, row: 0, column: 0)
        return OpenPlanetData.TileDecoder(data: data, tile: root,
                                          globalStrings: ["", "highway", "bus_stop", "motorway_link"],
                                          targetBoxes: [root.bounds])
    }

    private var tile: Data {
        // Base snapshot with a bus stop, a 2-point ramp, and a local tag key and value.
        var result = Data([2, 85, 0, 35, 2])
        for string in ["destination:street:fr", "Rive-Sud"] {
            result.append(UInt8(string.utf8.count))
            result.append(contentsOf: string.utf8)
        }
        result.append(contentsOf: [0, 0, 9, 4, 5, 2]) // Shared tables, node flags and highway=bus_stop.
        result.append(contentsOf: [128, 128, 128, 128, 16, 128, 128, 128, 128, 16]) // Node at (0, 0).
        result.append(contentsOf: [9, 13, 4, 3, 1, 5, 3, 2, 0, 0, 20, 40, 0, 0]) // Way and snapshot footer.
        return result
    }
}
