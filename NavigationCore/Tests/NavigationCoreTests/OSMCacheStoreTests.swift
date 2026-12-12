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

    func testNearbyCellsStartAtFixAndReachTwentyKilometresAcrossDateLine() throws {
        let origin = GeoCoordinate(latitude: 45.01, longitude: 179.985)
        let cells = OSMCache.nearbyCells(around: origin)
        func contains(_ point: GeoCoordinate, in cell: OSMAreaCell) -> Bool {
            (cell.bounds.south...cell.bounds.north).contains(point.latitude) &&
            (cell.bounds.west...cell.bounds.east).contains(point.longitude)
        }
        XCTAssertTrue(contains(origin, in: try XCTUnwrap(cells.first)))
        let acrossDateLine = GeoCoordinate(latitude: origin.latitude, longitude: -179.78)
        XCTAssertTrue(cells.contains { contains(acrossDateLine, in: $0) })
        let outside = origin.offset(eastMeters: 0, northMeters: 30_000)
        XCTAssertFalse(cells.contains { contains(outside, in: $0) })
        let diagonal = origin.offset(eastMeters: -19_000, northMeters: 19_000)
        XCTAssertFalse(cells.contains { contains(diagonal, in: $0) })
    }

    func testStorageLimitEvictsOldEntriesAcrossAreaAndQueryCaches() throws {
        try withStore { store in
            let now = Date.now
            let data = Data(repeating: 1, count: 45_000)
            let area = "2000-4000"
            try store.put(data, key: "old-query", kind: .query, fetchedAt: now)
            try store.put(data, key: area, kind: .area, fetchedAt: now.addingTimeInterval(1))

            XCTAssertNil(try store.response(key: "old-query", kind: .query, now: now))
            XCTAssertEqual(try store.response(key: area, kind: .area, now: now), data)
            XCTAssertLessThanOrEqual(try store.usage(now: now).storageBytes, store.storageLimit)

            XCTAssertThrowsError(try store.put(data, key: "2000-4001", kind: .area, fetchedAt: now,
                                               preserving: [area]))
            XCTAssertEqual(try store.response(key: area, kind: .area, now: now), data)
            XCTAssertNil(try store.response(key: "2000-4001", kind: .area, now: now))
        }
    }

    func testClearFreesStorageAndKeepsRollingMobileLimit() throws {
        try withStore { store in
            let now = Date.now
            let generation = try store.generation()
            let data = Data(repeating: 2, count: 30_000)
            let almostLimit = OSMCache.mobileDownloadLimit - 1_000
            XCTAssertTrue(try store.reserveMobileDownload(bytes: almostLimit, generation: generation, now: now))
            XCTAssertFalse(try store.reserveMobileDownload(bytes: 1_000, generation: generation, now: now))
            try store.put(data, key: "query", kind: .query, fetchedAt: now, generation: generation, mobileBytes: 1_000)
            XCTAssertNil(try store.response(key: "query", kind: .query, now: now))
            try store.put(data, key: "query", kind: .query, fetchedAt: now, generation: generation, mobileBytes: 500)
            let before = try store.usage(now: now)
            XCTAssertEqual(before.mobileBytes, almostLimit + 500)

            try store.clear()
            let after = try store.usage(now: now)
            XCTAssertEqual(after.responses, 0)
            XCTAssertLessThan(after.storageBytes, before.storageBytes)
            XCTAssertEqual(after.mobileBytes, before.mobileBytes)
            XCTAssertThrowsError(try store.put(data, key: "stale", kind: .query, fetchedAt: now, generation: generation))

            let newGeneration = try store.generation()
            XCTAssertFalse(try store.reserveMobileDownload(bytes: 500, generation: newGeneration,
                                                           now: now.addingTimeInterval(86_399)))
            XCTAssertTrue(try store.reserveMobileDownload(bytes: 500, generation: newGeneration,
                                                          now: now.addingTimeInterval(86_400)))
        }
    }

    func testUpgradingAnOversizedCacheReleasesSpace() throws {
        try withStore { limited in
            var original = limited
            original.storageLimit *= 2
            let now = Date.now
            let data = Data(repeating: 3, count: 130_000)
            try original.put(data, key: "old-query", kind: .query, fetchedAt: now)
            let db = try SQLiteDatabase(url: original.databaseURL)
            try db.script("""
                PRAGMA auto_vacuum = INCREMENTAL;
                DROP TABLE cache_state;
                DROP TABLE mobile_downloads;
                PRAGMA user_version = 1;
                """)
            XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: original.databaseURL.path)[.size] as? Int64 ?? 0,
                                 limited.storageLimit)

            let upgraded = try limited.usage(now: now)
            XCTAssertLessThanOrEqual(upgraded.storageBytes, limited.storageLimit)
            XCTAssertEqual(upgraded.responses, 0)
            XCTAssertEqual(try limited.generation(), 0)
        }
    }

    private func withStore(_ run: (OSMCacheStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OSMCacheStore(databaseURL: root.appendingPathComponent("osm.sqlite3"),
                                  legacyArea: root.appendingPathComponent("areas"),
                                  legacyQuery: root.appendingPathComponent("queries"),
                                  storageLimit: 96 * 1024)
        try run(store)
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
