import Foundation
import MapKit
import NavigationCore
import Testing
@testable import waypoint_navigator

@MainActor
struct RoutePersistenceTests {
    private func withLibrary(_ test: (RouteDatabase) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try test(RouteDatabase(databaseURL: dir.appendingPathComponent("network.sqlite3"),
                               legacyRoutesURL: dir.appendingPathComponent("saved-routes.json"),
                               legacySnapshotURL: dir.appendingPathComponent("route-snapshot.json")))
    }

    private func route(_ number: String, id: UUID = UUID(), name: String = "Terminal", time: Double = 100) -> SavedRoute {
        let start = SavedWaypoint(id: UUID(), coordinate: .init(latitude: 45, longitude: -75), title: "Start",
                                  travelTimeFromPrevious: nil, estimatedArrival: nil)
        let end = SavedWaypoint(id: UUID(), coordinate: .init(latitude: 45.01, longitude: -75), title: "Shop",
                                travelTimeFromPrevious: 120, estimatedArrival: nil, names: ["fr": "Magasin"],
                                plannedDwellSeconds: 900)
        let leg = SavedDrivingLeg(fromWaypointID: start.id, toWaypointID: end.id,
                                  points: [SavedMapPoint(MKMapPoint(x: 1.25, y: 2)), SavedMapPoint(MKMapPoint(x: 3, y: 4.5))],
                                  distance: 1000, travelTime: 120)
        return SavedRoute(id: id, routeNumber: number, name: name, color: .blue, savedAt: Date(timeIntervalSince1970: time),
                          waypoints: [start, end], polyline: [], drivingLegs: [leg],
                          reverseDirection: .init(waypoints: [end, start], polyline: [], drivingLegs: [], reviewStopIDs: [end.id]))
    }

    @Test func routeAffixesAcceptOnlyTwoASCIILetters() {
        #expect(RouteNumberParts.sanitizedAffix("a2-bc") == "AB")
        #expect(RouteNumberParts.sanitizedAffix("Ａßé9") == "")
        #expect(RouteNumberParts.sanitizedAffix("A\u{0301}z") == "Z")
    }

    @Test func roadTripRefinementSurvivesReopeningAndCancellationCannotReviveIt() throws {
        try withLibrary { database in
            let connection = try database.connection()
            try connection.script("DROP TABLE road_trip_refinement; PRAGMA user_version = 8;")
            let baseline = route("19").forwardDirection
            var job = RoadTripRefinement(baseline: baseline, expressMode: true)
            try database.saveRoadTripRefinement(job, replacing: true)
            job.placedSections[0] = [PlacedStop(chainage: 500, coordinate: .init(latitude: 45, longitude: -75),
                                               name: "Rest area", detail: nil, featureID: "rest",
                                               isMandatory: false, isHighwayExit: false, kind: .roadsideStop)]
            try database.saveRoadTripRefinement(job)
            let loadedJob = try database.loadRoadTripRefinement()
            let resumed = try #require(loadedJob)
            #expect(resumed.id == job.id)
            #expect(resumed.expiresAt == job.expiresAt)
            #expect(resumed.baseline.drivingLegs == baseline.drivingLegs)
            #expect(resumed.placedSections == job.placedSections)
            #expect(resumed.result == nil)

            job.result = baseline
            try database.saveRoadTripRefinement(job)
            #expect(try database.loadRoadTripRefinement()?.result?.drivingLegs == baseline.drivingLegs)
            try database.deleteRoadTripRefinement(id: job.id)
            try database.saveRoadTripRefinement(job)
            #expect(try database.loadRoadTripRefinement() == nil)
            #expect(try connection.query("PRAGMA user_version").first?.first?.int == 9)
        }
    }

    @Test func suggestedBranchNumbersStayWithinTwoLetters() {
        let base = route("139")
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let suffixes = letters.map { String($0) } + letters.flatMap { first in letters.map { "\(first)\($0)" } }
        let used = suffixes.map { suffix in
            var branch = base
            branch.routeNumber += suffix
            return branch
        }
        #expect(base.nextBranchNumber(in: Array(used.prefix(26))) == "139AA")
        #expect(base.nextBranchNumber(in: Array(used.dropLast())) == "139ZZ")
        #expect(base.nextBranchNumber(in: used) == nil)
    }

    @Test func importsOnceThenSavesEditsAndDeletesWithoutJSON() throws {
        try withLibrary { db in
            let old = route("19")
            let source = try JSONEncoder().encode([old])
            try source.write(to: db.legacyRoutesURL)
            let loaded = try #require(db.loadAll().first)
            #expect(loaded.id == old.id && loaded.drivingLegs == old.drivingLegs)
            #expect(loaded.reverseDirection?.reviewStopIDs == old.reverseDirection?.reviewStopIDs)
            #expect(loaded.waypoints.last?.plannedDwellSeconds == 900 && loaded.waypoints.last?.names["fr"] == "Magasin")
            let backup = db.legacyRoutesURL.appendingPathExtension("migrated")
            #expect(try Data(contentsOf: backup) == source)
            try FileManager.default.removeItem(at: backup)

            var edit = loaded
            edit.name = "Edited"
            _ = try db.save(edit)
            let added = try db.save(route("19A"))
            #expect(try db.loadAll().map(\.name) == ["Edited", added.name])
            try db.archive(old.id)
            #expect(!FileManager.default.fileExists(atPath: db.legacyRoutesURL.path))
            try source.write(to: db.legacyRoutesURL) // A restored/stale file cannot bring back a deleted route.
            #expect(try db.loadAll().map(\.id) == [added.id])
            #expect(try Data(contentsOf: db.legacyRoutesURL) == source)
        }
    }

    @Test func versionOneUpgradePreservesPlansGeometryAndRecoversLaterLegacyWrites() throws {
        try withLibrary { db in
            let current = try db.save(route("19", name: "New SQLite name", time: 250))
            let edited = try db.save(route("20"))
            let archived = try db.save(route("21"))
            try db.archive(archived.id)
            let new = route("22")
            let snapshot = RouteSnapshot(plannedDeparture: Date(timeIntervalSince1970: 123.125), waypoints: [], legs: [],
                                         geometry: RouteGeometry(vertices: [], legEndVertexIndices: []), stops: [], warnings: [])
            let sql = try SQLiteDatabase(url: db.databaseURL)
            // Reproduce the installed v1 storage and its completed first import.
            try sql.script("""
                DROP TABLE leg_points;
                DROP TABLE recent_routes;
                DROP TABLE run_route_identity;
                DROP TABLE special_route_number_cycle;
                DROP TABLE branch_names;
                DROP INDEX runs_history_order;
                ALTER TABLE pattern_stops DROP COLUMN is_selected;
                ALTER TABLE pattern_versions DROP COLUMN automatic_stop_mode;
                ALTER TABLE pattern_versions DROP COLUMN stop_interval_m;
                ALTER TABLE pattern_versions DROP COLUMN trip_interval_h;
                ALTER TABLE navigation_plans DROP COLUMN planned_distance_m;
                ALTER TABLE pattern_legs ADD COLUMN projected_points BLOB NOT NULL DEFAULT X'';
                DELETE FROM migrations;
                INSERT INTO migrations VALUES ('legacy-json-v1'), ('legacy-snapshot-v1');
                PRAGMA user_version = 1;
                """)
            try sql.execute("UPDATE pattern_legs SET projected_points = ?", [.blob(try JSONEncoder().encode(current.drivingLegs[0].points))])
            try sql.execute("INSERT INTO navigation_plans VALUES (?, NULL, ?, ?)",
                            [.text(snapshot.id.uuidString), .real(123.125), .blob(try JSONEncoder().encode(snapshot))])
            try sql.execute("INSERT INTO latest_navigation_plan VALUES (1, ?)", [.text(snapshot.id.uuidString)])
            try JSONEncoder().encode([route("19", id: current.id, time: 100), route("20", id: edited.id, name: "Updated", time: 300),
                                      archived, new]).write(to: db.legacyRoutesURL)

            let routes = try db.loadAll()
            #expect(routes.map(\.id) == [current.id, edited.id, new.id])
            #expect(routes.map(\.name) == [current.name, "Updated", new.name])
            #expect(routes[0].drivingLegs == current.drivingLegs)
            #expect(try SQLiteSnapshotStore(database: db).load() == snapshot)
            #expect(try sql.query("PRAGMA user_version").first?.first?.int == 9)
            let migratedSelections = routes[0].waypoints.map(\.isSelected)
            #expect(migratedSelections == [true, true])
            #expect(try sql.query("SELECT COUNT(*) FROM leg_points").first?.first?.int == 10)
            #expect(try sql.query("PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func savesExplicitBranchNamesAndKeepsLegacyQualifiersFollowingTheBase() throws {
        try withLibrary { database in
            var base = try database.save(route("139", name: "Gimli Link"))
            var branch = route("139C", name: "Gimli Link via PTH 9")
            branch.branchNames = BranchNames(base: base.name, forward: "via PTH 9", reverse: "to Winnipeg")
            _ = try database.save(branch, newBranch: true)

            let db = try database.connection()
            try db.script("""
                ALTER TABLE branch_names DROP COLUMN forward_name_override;
                ALTER TABLE branch_names DROP COLUMN reverse_name_override;
                PRAGMA user_version = 7;
                """)
            let migrated = try #require(database.loadAll().first { $0.id == branch.id })
            #expect(migrated.displayName(reversed: false) == "Gimli Link via PTH 9")
            #expect(migrated.displayName(reversed: true) == "Gimli Link to Winnipeg")
            #expect(try db.query("PRAGMA user_version").first?.first?.int == 9)

            var names = try #require(migrated.branchNames)
            names.setName("Lakeshore Express", reversed: false)
            names.setName("Gimli Link via Selkirk", reversed: true)
            branch.branchNames = names
            branch.name = names.name(reversed: false)
            branch.names = ["fr": "Express du littoral"]
            _ = try database.save(branch)
            base.name = "Interlake Link"
            _ = try database.save(base)
            let loaded = try #require(database.loadAll().first { $0.id == branch.id })
            #expect(loaded.name == "Lakeshore Express")
            #expect(loaded.displayName(reversed: true) == "Interlake Link via Selkirk")
            #expect(loaded.names["fr"] == "Express du littoral")
        }
    }

    @Test func savesDirectionWithoutOverwritingMetadataOrTheOtherRevision() throws {
        try withLibrary { db in
            var original = route("19")
            original.names = ["fr": "Ligne 19"]
            original.spokenNames = ["en": "Nineteen"]
            let saved = try db.save(original)
            let sql = try db.connection()
            func revisions() throws -> [[SQLiteDatabase.Value]] {
                try sql.query("""
                    SELECT p.direction_id, v.id, v.headsign FROM pattern_versions v
                    JOIN patterns p ON p.id = v.pattern_id WHERE v.is_current = 1 ORDER BY p.direction_id
                    """)
            }
            let before = try revisions()
            let reverse = try #require(saved.reverseDirection)
            let stop = SavedWaypoint(id: UUID(), coordinate: .init(latitude: 45.005, longitude: -75), title: "Generated Stop",
                                     travelTimeFromPrevious: nil, estimatedArrival: nil, isSelected: false)
            let options = AutomaticRouteOptions(mode: .roadTrip, stopInterval: 1_000, tripHours: 2)
            let edited = SavedRouteDirection(waypoints: [reverse.waypoints[0], stop, reverse.waypoints[1]],
                                           polyline: [], drivingLegs: [], reviewStopIDs: [], automaticOptions: options)
            let updated = try db.saveDirection(edited, reversed: true, of: saved)
            let after = try revisions()
            #expect(after[0][1].string == before[0][1].string)
            #expect(after[1][1].string != before[1][1].string)
            #expect(after.map { $0[2].string } == ["Shop", "Start"])
            #expect(updated.routeNumber == saved.routeNumber && updated.name == saved.name && updated.color == saved.color)
            #expect(updated.names == saved.names && updated.spokenNames == saved.spokenNames)
            #expect(updated.reverseDirection?.waypoints[1].isSelected == false)
            #expect(updated.reverseDirection?.automaticOptions == options)
        }
    }

    @Test func savesOneWayRoutesWithOnlyTheForwardDestination() throws {
        try withLibrary { db in
            let fixture = route("19")
            let oneWay = SavedRoute(routeNumber: fixture.routeNumber, name: fixture.name, color: fixture.color,
                                    waypoints: fixture.waypoints, polyline: fixture.polyline,
                                    drivingLegs: fixture.drivingLegs)
            _ = try db.save(oneWay)
            let loaded = try #require(db.loadAll().first)
            #expect(loaded.reverseDirection == nil)
            #expect(loaded.reverseFailure == nil)
            let versions = try db.connection().query("SELECT headsign FROM pattern_versions WHERE is_current = 1")
            #expect(versions.compactMap { $0.first?.string } == ["Shop"])
        }
    }

    @Test func failedImportKeepsSourceAndRetriesWithoutPartialRows() throws {
        try withLibrary { db in
            let good = route("1")
            var invalid = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(route("2"))) as? [String: Any])
            var stops = try #require(invalid["waypoints"] as? [[String: Any]])
            stops[0]["plannedDwellSeconds"] = -1
            invalid["waypoints"] = stops
            let data = try JSONSerialization.data(withJSONObject: [JSONSerialization.jsonObject(with: JSONEncoder().encode(good)), invalid])
            try data.write(to: db.legacyRoutesURL)
            #expect(throws: (any Error).self) { try db.loadAll() }
            #expect(try Data(contentsOf: db.legacyRoutesURL) == data)
            let sql = try SQLiteDatabase(url: db.databaseURL)
            #expect(try sql.query("SELECT id FROM routes").isEmpty)
            try JSONEncoder().encode([good]).write(to: db.legacyRoutesURL)
            #expect(try db.loadAll().map(\.id) == [good.id])
        }
    }

    @Test func migratesRecentActivityAndKeepsItsOrderInSQLite() throws {
        try withLibrary { db in
            let first = try db.save(route("1"))
            let second = try db.save(route("2"))
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set([second.id.uuidString, first.id.uuidString], forKey: "recentRouteActivity")
            #expect(try db.recentRouteIDs(defaults: defaults) == [second.id, first.id])
            defaults.removeObject(forKey: "recentRouteActivity")
            #expect(try db.recordActivity(first.id) == [first.id, second.id])
            try db.archive(first.id)
            #expect(try db.recentRouteIDs(defaults: defaults) == [second.id])
            #expect(!FileManager.default.fileExists(atPath: db.legacyRoutesURL.path))
        }
    }
}
