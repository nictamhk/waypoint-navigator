import Foundation
import XCTest
@testable import NavigationCore

final class OSMCacheStoreTests: XCTestCase {
    func testRoadTripCoverageDoesNotReplaceRegularCells() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OSMCacheStore(databaseURL: root.appendingPathComponent("osm.sqlite3"),
                                  legacyArea: root.appendingPathComponent("areas"),
                                  legacyQuery: root.appendingPathComponent("queries"))
        let cell = try XCTUnwrap(OSMAreaCell(identifier: "2000-4000"))
        let roadTrip = OSMCache.AreaProfile.roadTrip.key(for: cell)
        let regular = OSMCache.AreaProfile.regular.key(for: cell)
        let payload = Data(#"{"elements":[]}"#.utf8)
        let now = Date()
        try store.put(payload, key: roadTrip, kind: .area, fetchedAt: now)
        XCTAssertNil(try store.response(key: regular, kind: .area, now: now))
        try store.put(payload, key: regular, kind: .area, fetchedAt: now)
        let coverage = try store.coverage(now: now)
        XCTAssertEqual(Set(coverage.map(\.id)), Set([regular, roadTrip]))
        XCTAssertEqual(coverage.filter(\.isRoadTrip).map(\.cell), [cell])
    }

    func testMigratesBothLegacyCachesAndPreservesExpiry() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let area = root.appendingPathComponent("areas")
        let query = root.appendingPathComponent("queries")
        let store = OSMCacheStore(databaseURL: root.appendingPathComponent("cache/osm.sqlite3"),
                                  legacyArea: area, legacyQuery: query)
        let payload = Data(#"{"elements":[]}"#.utf8)
        let fetched = Date()
        try fm.createDirectory(at: area, withIntermediateDirectories: true)
        try fm.createDirectory(at: query, withIntermediateDirectories: true)
        for (folder, fileName) in [(area, "2000-4000.json"), (query, "digest.json")] {
            let file = folder.appendingPathComponent(fileName)
            try payload.write(to: file)
            try fm.setAttributes([.modificationDate: fetched], ofItemAtPath: file.path)
        }

        XCTAssertEqual(try store.response(key: "2000-4000", kind: .area, now: fetched), payload)
        XCTAssertEqual(try store.response(key: "digest", kind: .query, now: fetched), payload)
        let usage = try store.usage(now: fetched)
        XCTAssertEqual(usage.responses, 2)
        XCTAssertEqual(usage.areaCells, 1)
        XCTAssertEqual(usage.bytes, Int64(2 * payload.count))
        XCTAssertEqual(try store.coverage(now: fetched).first?.cell.identifier, "2000-4000")

        let expired = fetched.addingTimeInterval(31 * 24 * 3600)
        XCTAssertNil(try store.response(key: "digest", kind: .query, now: expired))
        try store.prune(now: expired)
        XCTAssertEqual(try store.usage(now: expired).responses, 0)
        XCTAssertNil(try store.response(key: "digest", kind: .query, now: fetched))
    }
}
