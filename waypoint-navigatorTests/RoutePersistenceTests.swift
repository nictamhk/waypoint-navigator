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

    private func stop(_ north: Double, _ name: String, edited: Bool = false, id: UUID = UUID()) -> SavedWaypoint {
        let point = GeoCoordinate(latitude: 45, longitude: -75).offset(eastMeters: 0, northMeters: north)
        return SavedWaypoint(id: id, coordinate: point.clCoordinate, title: name, travelTimeFromPrevious: 45,
                             estimatedArrival: Date(timeIntervalSince1970: 123), names: ["fr": "FR " + name],
                             plannedDwellSeconds: 90, stopLink: StopLink(overrides: edited ? ["default", "fr"] : []))
    }

    private func line(_ number: String, _ stops: [SavedWaypoint], roadTrip: Bool = false) -> SavedRoute {
        let points = stops.map { SavedCoordinate($0.mapWaypoint.coordinate) }
        let legs = zip(stops, stops.dropFirst()).map { a, b in
            SavedDrivingLeg(fromWaypointID: a.id, toWaypointID: b.id,
                            points: [a, b].map { SavedMapPoint(MKMapPoint($0.mapWaypoint.coordinate)) },
                            distance: 100, travelTime: 45)
        }
        return SavedRoute(routeNumber: number, name: "Test", color: .blue, waypoints: stops,
                          polyline: points, drivingLegs: legs,
                          automaticOptions: roadTrip ? .init(mode: .roadTrip, stopInterval: 500, tripHours: 2) : nil)
    }

    @Test func identityBackfillIsBoundedDeterministicAndNonDestructive() throws {
        try withLibrary { database in
            let stops = [stop(0, "A"), stop(30, "B"), stop(60, "B"), stop(90, "C")]
            let original = line("1", stops)
            _ = try database.save(original)
            let db = try database.connection()
            // Recreate v9 records, including the original automatically resolved names.
            try db.script("""
                DROP TRIGGER retire_stop_links;
                DROP TRIGGER archive_stop_links;
                DROP INDEX physical_candidates;
                DROP INDEX identity_members;
                ALTER TABLE pattern_stops DROP COLUMN stop_identity_id;
                ALTER TABLE pattern_stops DROP COLUMN name_overrides;
                ALTER TABLE pattern_stops DROP COLUMN placement_kind;
                ALTER TABLE pattern_stops DROP COLUMN road_bearing;
                DROP TABLE stop_identities;
                PRAGMA user_version = 9;
                """)
            let loaded = try #require(database.loadAll().first)
            let first = try #require(loaded.waypoints.first?.stopLink.identity)
            #expect(first.coordinate.latitude == stops[1].latitude)
            #expect(first.names["default"] == "B")
            #expect(first.number(stopCount: 1451) == "0001")
            #expect(first.number(stopCount: 10000) == "00001")
            #expect(loaded.waypoints.prefix(3).allSatisfy { $0.stopIdentityID == first.id })
            #expect(loaded.waypoints.last?.stopIdentityID != first.id)
            #expect(loaded.waypoints.map(\.originalTitle) == stops.map(\.title))
            #expect(loaded.waypoints.map(\.id) == stops.map(\.id))
            #expect(loaded.waypoints.map(\.latitude) == stops.map(\.latitude))
            #expect(loaded.waypoints.map(\.estimatedArrival) == stops.map(\.estimatedArrival))
            #expect(loaded.waypoints.map(\.plannedDwellSeconds) == stops.map(\.plannedDwellSeconds))
            #expect(loaded.drivingLegs == original.drivingLegs)
            #expect(loaded.polyline.map(\.latitude) == original.polyline.map(\.latitude))
            try db.transaction { try StopIdentityStore(db).upgrade() }
            let reopened = try #require(database.loadAll().first)
            #expect(reopened.waypoints.map(\.stopIdentityID) == loaded.waypoints.map(\.stopIdentityID))
            #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func builderSearchFindsCanonicalStopsAndKeepsExplicitSelections() throws {
        try withLibrary { database in
            let saved = try database.save(line("1", [stop(0, "Gare"), stop(500, "Market")]))
            let library = StopLibrary(routes: [saved])
            let identity = try #require(saved.waypoints[0].stopLink.identity)
            let search = { (query: String) in
                library.searchStops(query, near: identity.coordinate, language: "en", translates: true).map(\.id)
            }
            #expect(search("").first == identity.id)
            #expect(search("Gare") == [identity.id])
            #expect(search("FR Gare") == [identity.id])
            #expect(search("#" + identity.number(stopCount: library.entries.count)) == [identity.id])

            let chosen = SavedWaypoint(id: UUID(), coordinate: identity.coordinate.clCoordinate, title: "Gare",
                                       travelTimeFromPrevious: nil, estimatedArrival: nil,
                                       stopLink: StopLink(identity: identity))
            let trip = try database.save(line("2", [chosen, stop(700, "Road Trip End")], roadTrip: true))
            #expect(trip.waypoints.first?.stopIdentityID == identity.id)
            #expect(trip.waypoints.last?.stopIdentityID == nil)
        }
    }

    @Test func identityChangesFollowPhysicalEditsAndArchiveWithoutNumberReuse() throws {
        try withLibrary { database in
            let saved = try database.save(line("1", [stop(0, "Auto"), stop(10, "Custom", edited: true), stop(500, "End")]))
            let identity = try #require(saved.waypoints[0].stopLink.identity)
            #expect(identity.names["default"] == "Custom")
            #expect(identity.userDefinedLanguages == ["default", "fr"])
            let other = try database.save(line("2", [stop(500, "Return"), stop(40, "Different")]))
            #expect(other.waypoints[1].stopLink.identity == identity)
            #expect(other.waypoints[1].names["fr"] == "FR Custom")
            #expect(other.waypoints[1].latitude != identity.coordinate.latitude)
            let custom = try database.save(line("3", [stop(20, "Local", edited: true)]))
            #expect(custom.waypoints[0].title == "Local")
            #expect(custom.waypoints[0].names["fr"] == "FR Local")
            #expect(custom.waypoints[0].stopLink.identity == identity)
            let moved = stop(180, "Moved", id: custom.waypoints[0].id)
            let edited = try database.saveDirection(line("3", [moved]).forwardDirection, reversed: false, of: custom)
            let movedID = try #require(edited.waypoints[0].stopIdentityID)
            #expect(movedID != identity.id)
            #expect(edited.waypoints[0].latitude == moved.latitude)
            try database.archive(custom.id)
            try database.archive(saved.id)
            let remaining = try #require(database.loadAll().first)
            #expect(remaining.waypoints[1].stopLink.identity == identity)
            let new = try database.save(line("4", [stop(180, "New")]))
            #expect(try #require(new.waypoints[0].stopIdentityID) > movedID)
            let db = try database.connection()
            #expect(try db.query("SELECT id FROM stop_identities WHERE id = ?", [.integer(movedID)]).isEmpty)
            #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func roadTripsAndRolledBackSavesDoNotContributeStops() throws {
        try withLibrary { database in
            let trip = try database.save(line("R", [stop(0, "Town"), stop(500, "Town B")], roadTrip: true))
            #expect(trip.waypoints.allSatisfy { $0.stopIdentityID == nil })
            let db = try database.connection()
            let store = StopIdentityStore(db)
            let geometry = RouteGeometry(vertices: trip.waypoints.map { GeoCoordinate($0.mapWaypoint.coordinate) },
                                         legEndVertexIndices: [])
            #expect(try store.candidates(along: geometry).isEmpty)
            #expect(try store.match(geometry.vertices[0]) == nil)
            try db.script("""
                CREATE TRIGGER fail_link BEFORE UPDATE OF stop_identity_id ON pattern_stops
                BEGIN SELECT RAISE(ABORT, 'rollback'); END;
                """)
            #expect(throws: SQLiteDatabase.Failure.self) { try database.save(line("1", [stop(0, "Start")])) }
            #expect(try db.query("SELECT id FROM stop_identities").isEmpty)
            try db.script("DROP TRIGGER fail_link;")
            _ = try database.save(line("1", [stop(0, "Start"), stop(500, "End")]))
            let second = try database.save(line("2", [stop(20, "Drift"), stop(500, "End")]))
            let candidates = try store.candidates(along: geometry)
            #expect(candidates.count == 4)
            #expect(candidates.contains { $0.feature.coordinate.latitude == second.waypoints[0].latitude })
            #expect(try database.loadAll().first?.waypoints.first?.title == "Town")
        }
    }

    @Test func builderUsesSharedNamesWithoutMovingPinsOrChangingNavigation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = RouteDatabase(databaseURL: dir.appendingPathComponent("network.sqlite3"),
                               legacyRoutesURL: dir.appendingPathComponent("routes.json"),
                               legacySnapshotURL: dir.appendingPathComponent("snapshot.json"))
        let base = try db.save(line("1", [stop(0, "First", edited: true), stop(400, "Last")]))
        let builder = RouteViewModel(database: db) { from, to in
            let points = [from.coordinate, to.coordinate]
            return DrivingLeg(key: LegKey(from: from.id, to: to.id),
                              polyline: MKPolyline(coordinates: points, count: 2),
                              distance: GeoCoordinate(from.coordinate).distance(to: GeoCoordinate(to.coordinate)),
                              travelTime: 45)
        }
        let pin = stop(35, "Unrelated geocoder result").mapWaypoint
        let end = stop(430, "Another result").mapWaypoint
        let interval = await builder.generateAutomaticRoute(from: pin, through: [], to: end,
            stopInterval: 1000, expressMode: false, stopMode: .regular, tripHours: 2, skipModePrompt: true)
        #expect(interval == 1000)
        #expect(builder.waypoints.first?.stopIdentityID == base.waypoints.first?.stopIdentityID)
        #expect(builder.waypoints.first?.title == "First")
        #expect(builder.waypoints.last?.title == "Last")
        let original = try builder.navigationSnapshot()
        #expect(original.waypoints.first?.coordinate == GeoCoordinate(pin.coordinate))
        #expect(original.waypoints.last?.coordinate == GeoCoordinate(end.coordinate))
        let reverse = try await builder.buildReverseDirection(from: builder.waypoints, automaticOptions:
            .init(mode: .regular, stopInterval: 1000, tripHours: 2))
        #expect(reverse.waypoints.last?.title == "First")
        #expect(reverse.waypoints.last?.latitude == pin.coordinate.latitude)
        builder.updateWaypointNames(id: pin.id, title: "First", overrides: ["fr": "Premier"])
        let edited = try builder.navigationSnapshot(plannedDeparture: original.plannedDeparture)
        #expect(edited.geometry == original.geometry)
        #expect(edited.stops == original.stops)
        #expect(edited.waypoints.first?.name.values["fr"] == "Premier")
        let moved = stop(180, "Elsewhere").mapWaypoint.coordinate
        #expect(builder.relocateManualWaypoint(id: pin.id, to: moved, snapToRoad: false))
        #expect(builder.waypoints.first?.stopIdentityID == nil)
        #expect(builder.waypoints.first?.coordinate.latitude == moved.latitude)
        #expect(try db.connection().query("SELECT id FROM stop_identities").count == 2)
    }

    @Test func stopLibraryRenamesAndRefreshesConnectionsWithoutChangingDriveData() throws {
        try withLibrary { db in
            let first = try db.save(line("1", [stop(0, "Main"), stop(400, "End")]))
            let other = try db.save(line("2A", [stop(25, "Local", edited: true), stop(700, "Return")]))
            let id = try #require(first.waypoints[0].stopIdentityID)
            let stop = first.waypoints[0]
            let store = try StopIdentityStore(db.connection())
            let before = StopLibrary(routes: [first, other])
            let entry = try #require(before.byID[id])
            let impact = entry.identity.renaming(title: "Jim Mortson Drive", translations: ["en": "Jim Mortson Drive", "fr": ""])
            #expect(entry.affectedRoutes(by: impact) == 2)
            try store.rename(id: id, title: "Jim Mortson Drive", translations: ["en": "Jim Mortson Drive", "fr": ""])
            let routes = try db.loadAll()
            let renamed = try #require(routes.first)
            #expect(renamed.waypoints[0].title == "Jim Mortson Drive")
            #expect(renamed.waypoints[0].latitude == stop.latitude)
            #expect(renamed.waypoints[0].estimatedArrival == stop.estimatedArrival)
            #expect(renamed.drivingLegs == first.drivingLegs)
            #expect(renamed.waypoints[0].stopLink.identity?.userDefinedLanguages == ["default", "en", "fr"])
            let name = LocalizedText(renamed.waypoints[0].names)
            #expect(StreetNameNormalizer.displayName(name, language: "fr") == "promenade Jim-Mortson")
            #expect(StreetNameNormalizer.spokenName(name, language: "fr").map(\.text) == ["promenade Jim-Mortson"])
            #expect(routes.last?.waypoints[0].title == "Local")
            #expect(routes.last?.waypoints[0].names["fr"] == "FR Local")
            #expect(first.waypoints[0].title == "Main")

            var duplicate = other
            duplicate.id = UUID()
            duplicate.routeNumber = "2a"
            let catalog = StopLibrary(routes: routes + [duplicate])
            let ids = [stop.id: id]
            #expect(catalog.byID[id]?.numberedRoutes.map(\.routeNumber) == ["1", "2A"])
            #expect(catalog.connections(for: ids, excluding: "1")[stop.id]?.map(\.routeNumber) == ["2A"])
            #expect(catalog.connections(for: ids, excluding: "2a")[stop.id]?.map(\.routeNumber) == ["1"])
            try db.archive(other.id)
            #expect(try StopLibrary(routes: db.loadAll()).connections(for: ids, excluding: "1").isEmpty)
        }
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
            #expect(try connection.query("PRAGMA user_version").first?.first?.int == 12)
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
            #expect(try sql.query("PRAGMA user_version").first?.first?.int == 12)
            let migratedSelections = routes[0].waypoints.map(\.isSelected)
            #expect(migratedSelections == [true, true])
            #expect(try sql.query("SELECT COUNT(*) FROM leg_points").first?.first?.int == 12)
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
            #expect(try db.query("PRAGMA user_version").first?.first?.int == 12)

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
