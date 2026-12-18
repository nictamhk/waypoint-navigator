import Foundation
import MapKit
import NavigationCore

nonisolated struct RouteDatabase: Sendable {
    static let local = RouteDatabase(
        databaseURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("waypoint-network.sqlite3"),
        legacyRoutesURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("saved-routes.json"),
        legacySnapshotURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("route-snapshot.json")
    )

    let databaseURL: URL
    let legacyRoutesURL: URL
    let legacySnapshotURL: URL

    typealias Value = SQLiteDatabase.Value
    private static let localAgency = Value.text("local")
    private static let invalidRecord = SQLiteDatabase.Failure("A saved route contains invalid database records.")

    func connection() throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(url: databaseURL)
        try db.initialize(version: 12, schema: Self.schema) { version in
            if version == 1 { try upgradeVersionOne(in: db) }
            if version < 3 { try db.script(Self.tripHistorySchema) }
            if version < 4 { try db.script(Self.directionOptionsUpgrade) }
            if version < 5 { try db.script(Self.branchSchema) }
            if version < 6 { try backfillPlanDistances(in: db) }
            if version < 7 { try db.script(Self.specialRouteNumberSchema) }
            if version < 8 { try db.script(Self.branchNameOverridesUpgrade) }
            if version < 9 { try db.script(Self.roadTripRefinementSchema) }
            if version < 10 { try StopIdentityStore(db).upgrade() }
            if version < 11 { try upgradeStopServiceHistory(in: db) }
            if version < 12 { try db.script(Self.driveResumeSchema) }
        }
        try importLegacyFile(at: legacyRoutesURL, marker: "route-library-cutover-v2", in: db) { data in
            let reconciling = try !db.query("SELECT 1 FROM migrations WHERE name = 'legacy-json-v1'").isEmpty
            for record in try JSONDecoder().decode([LegacyRouteRecord].self, from: data) {
                if reconciling {
                    try reconcile(record, in: db)
                } else {
                    try write(record.route, to: db, importing: true)
                }
            }
            try StopIdentityStore(db).associate()
        }
        return db
    }

    // Cutover and its marker commit together. A leftover source after an interruption is inert.
    func importLegacyFile(at url: URL, marker: String, in db: SQLiteDatabase,
                          importData: (Data) throws -> Void) throws {
        let lookup = "SELECT 1 FROM migrations WHERE name = ?"
        guard try db.query(lookup, [.text(marker)]).isEmpty else { return }
        let imported = try db.transaction {
            guard try db.query(lookup, [.text(marker)]).isEmpty else { return false }
            let data: Data?
            do { data = try Data(contentsOf: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                data = nil
            }
            if let data { try importData(data) }
            try db.execute("INSERT INTO migrations VALUES (?)", [.text(marker)])
            return data != nil
        }
        if imported {
            // Keep a recovery copy. Failure to rename does not invalidate the committed import.
            var backup = url.appendingPathExtension("migrated")
            if FileManager.default.fileExists(atPath: backup.path) {
                backup = url.appendingPathExtension(UUID().uuidString).appendingPathExtension("migrated")
            }
            try? FileManager.default.moveItem(at: url, to: backup)
        }
    }

    private struct LegacyRouteRecord: Decodable {
        let route: SavedRoute
        let id: UUID?
        let savedAt: Date?
        enum Keys: String, CodingKey { case id, savedAt }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Keys.self)
            id = try keys.decodeIfPresent(UUID.self, forKey: .id)
            savedAt = try keys.decodeIfPresent(Date.self, forKey: .savedAt)
            route = try SavedRoute(from: decoder)
        }
    }

    private func reconcile(_ record: LegacyRouteRecord, in db: SQLiteDatabase) throws {
        let route = record.route
        if let id = record.id {
            if let row = try db.query("SELECT archived, saved_at FROM routes WHERE id = ?", [.text(id.uuidString)]).first {
                guard row[0].int == 0, let storedAt = row[1].double,
                      let savedAt = record.savedAt, savedAt.timeIntervalSince1970 > storedAt else { return }
            }
        } else {
            // The original importer generated IDs for these older records.
            let matches = try db.query("SELECT 1 FROM routes WHERE number = ? AND name = ? LIMIT 1",
                                       [.text(route.routeNumber), .text(route.name)])
            if !matches.isEmpty { return }
        }

        // The legacy editor could replace a numbered route with a different UUID.
        // Keep both identities for history and expose the most recently saved one.
        let conflicts = route.routeNumber.isEmpty ? [] : try db.query("""
            SELECT id, saved_at FROM routes WHERE number = ? COLLATE NOCASE AND id <> ? AND archived = 0
            """, [.text(route.routeNumber), .text(route.id.uuidString)])
        try write(route, to: db, importing: true)
        if conflicts.isEmpty { return }
        if let date = record.savedAt, conflicts.allSatisfy({ ($0[1].double ?? 0) < date.timeIntervalSince1970 }) {
            for row in conflicts { try archive(row[0], in: db) }
        } else {
            try archive(.text(route.id.uuidString), in: db)
        }
    }

    private func upgradeVersionOne(in db: SQLiteDatabase) throws {
        try db.script(Self.versionTwoTables)
        // Read one geometry or snapshot at a time, including retired versions and completed drives.
        for key in try db.query("SELECT version_id, sequence FROM pattern_legs") {
            guard let data = try db.query("SELECT projected_points FROM pattern_legs WHERE version_id = ? AND sequence = ?",
                                          key).first?.first?.data else { throw Self.invalidRecord }
            try writeLegPoints(JSONDecoder().decode([SavedMapPoint].self, from: data),
                               version: key[0], sequence: key[1], in: db)
        }
        try db.script("ALTER TABLE pattern_legs DROP COLUMN projected_points")
        for key in try db.query("SELECT id FROM navigation_plans") {
            guard let data = try db.query("SELECT snapshot FROM navigation_plans WHERE id = ?", key).first?.first?.data
            else { throw Self.invalidRecord }
            let snapshot = try JSONDecoder().decode(RouteSnapshot.self, from: data)
            try db.execute("UPDATE navigation_plans SET snapshot = ? WHERE id = ?",
                           [.blob(try Self.encodePlan(snapshot)), key[0]])
        }
    }

    private func backfillPlanDistances(in db: SQLiteDatabase) throws {
        try db.script("ALTER TABLE navigation_plans ADD COLUMN planned_distance_m REAL CHECK(planned_distance_m >= 0)")
        let decoder = PropertyListDecoder()
        for key in try db.query("SELECT id FROM navigation_plans") {
            guard let data = try db.query("SELECT snapshot FROM navigation_plans WHERE id = ?", key).first?.first?.data,
                  let snapshot = try? decoder.decode(RouteSnapshot.self, from: data) else { continue }
            try db.execute("UPDATE navigation_plans SET planned_distance_m = ? WHERE id = ?",
                           [Self.real(Self.plannedDistance(of: snapshot)), key[0]])
        }
    }

    func loadAll() throws -> [SavedRoute] {
        let db = try connection()
        // An old debug snapshot is independent of the route library. Keep the source
        // file and allow the library to load even when that snapshot cannot decode.
        try? SQLiteSnapshotStore(database: self).importLegacy(in: db)
        return try loadAll(in: db)
    }

    func loadAll(in db: SQLiteDatabase) throws -> [SavedRoute] {
        return try db.transaction(writing: false) { try readRoutes(from: db) }
    }

    private func readRoutes(from db: SQLiteDatabase, matching id: Value = .null) throws -> [SavedRoute] {
        try db.query("""
            SELECT r.id, r.number, r.name, r.saved_at, r.reverse_failure,
                   COALESCE(r.legacy_red, f.red), COALESCE(r.legacy_green, f.green),
                   COALESCE(r.legacy_blue, f.blue), COALESCE(r.legacy_alpha, f.alpha),
                   COALESCE(base.name, b.base_name), b.forward_qualifier, b.reverse_qualifier,
                   b.forward_name_override, b.reverse_name_override
            FROM routes r JOIN route_families f ON f.id = r.family_id
            LEFT JOIN branch_names b ON b.route_id = r.id
            LEFT JOIN routes base ON base.id = (SELECT id FROM routes
                WHERE family_id = r.family_id AND number = f.base_number COLLATE NOCASE AND archived = 0 LIMIT 1)
            WHERE r.archived = 0 AND (?1 IS NULL OR r.id = ?1) ORDER BY r.rowid
            """, [id]).map { row in
                guard let id = Self.uuid(row[0]), let number = row[1].string, let name = row[2].string,
                      let date = row[3].double, let color = Self.color(row, at: 5) else { throw Self.invalidRecord }
                let patterns = try db.query("""
                    SELECT p.pattern_key, v.id, v.manual_road_snapping, v.avoid_highways
                    FROM patterns p JOIN pattern_versions v ON v.pattern_id = p.id AND v.is_current = 1
                    WHERE p.route_id = ? AND p.pattern_key IN ('forward', 'reverse')
                    """, [row[0]])
                guard let forward = patterns.first(where: { $0[0].string == "forward" }) else { throw Self.invalidRecord }
                let direction = try readDirection(forward[1], from: db)
                let reverse = try patterns.first(where: { $0[0].string == "reverse" })
                    .map { try readDirection($0[1], from: db) }
                var names: [String: String] = [:]
                var spokenNames: [String: String] = [:]
                for translation in try db.query("""
                    SELECT language_tag, display_name, spoken_name FROM route_names WHERE route_id = ?
                    """, [row[0]]) {
                    if let language = translation[0].string {
                        names[language] = translation[1].string
                        spokenNames[language] = translation[2].string
                    }
                }
                let branch = row[10].string.map {
                    BranchNames(base: row[9].string ?? name, forward: $0, reverse: row[11].string ?? "",
                                forwardNameOverride: row[12].string, reverseNameOverride: row[13].string)
                }
                return SavedRoute(id: id, routeNumber: number, name: branch?.name(reversed: false) ?? name, color: color,
                                  savedAt: Date(timeIntervalSince1970: date), waypoints: direction.waypoints,
                                  polyline: direction.polyline, manualRoadSnapping: forward[2].int == 1,
                                  drivingLegs: direction.drivingLegs, reverseDirection: reverse,
                                  reverseFailure: row[4].string, avoidHighways: forward[3].int == 1,
                                  names: names, spokenNames: spokenNames, automaticOptions: direction.automaticOptions, branchNames: branch)
            }
    }

    func save(_ route: SavedRoute, newBranch: Bool = false, replacingSpecialTripID: UUID? = nil) throws -> SavedRoute {
        let db = try connection()
        return try db.transaction {
            var stored = route
            if newBranch, try !db.query("SELECT 1 FROM routes WHERE number = ? COLLATE NOCASE AND archived = 0",
                                        [.text(route.routeNumber)]).isEmpty {
                throw SQLiteDatabase.Failure("This branch number is already in use. Choose an available route number.")
            }
            stored.id = try existingID(for: route, in: db) ?? route.id
            try write(stored, to: db, importing: false)
            try StopIdentityStore(db).associate(routeID: stored.id.uuidString)
            guard let saved = try readRoutes(from: db, matching: .text(stored.id.uuidString)).first else {
                throw Self.invalidRecord
            }
            if let replacingSpecialTripID {
                try linkSpecialTrip(replacingSpecialTripID, to: saved, in: db)
            }
            try Task.checkCancellation()
            return saved
        }
    }

    private func linkSpecialTrip(_ tripID: UUID, to route: SavedRoute, in db: SQLiteDatabase) throws {
        let run = Value.text(tripID.uuidString)
        guard try !db.query("SELECT 1 FROM runs WHERE id = ? AND mode = 'live' AND route_id IS NULL", [run]).isEmpty else { return }
        try db.execute("UPDATE runs SET route_id = ? WHERE id = ?", [.text(route.id.uuidString), run])
        try db.execute("""
            UPDATE run_route_identity SET number = ?, name = ?, red = ?, green = ?, blue = ?, alpha = ?
            WHERE run_id = ?
            """, [.text(route.routeNumber), .text(route.displayName(reversed: false)), .real(route.color.red),
                  .real(route.color.green), .real(route.color.blue), .real(route.color.alpha), run])
    }

    /// Updates only the edited direction. Route metadata and the other direction's current revision stay intact.
    func saveDirection(_ direction: SavedRouteDirection, reversed: Bool, of route: SavedRoute) throws -> SavedRoute {
        let db = try connection()
        let id = Value.text(route.id.uuidString)
        return try db.transaction {
            guard try !db.query("SELECT 1 FROM routes WHERE id = ? AND archived = 0", [id]).isEmpty else {
                throw SQLiteDatabase.Failure("The route is no longer in the library.")
            }
            var links = try waypointLinks(for: id, including: direction.waypoints, in: db)
            try writeDirection(direction, reversed: reversed, route: route, links: &links, to: db)
            try db.execute("""
                UPDATE routes SET saved_at = ?, reverse_failure = CASE WHEN ? = 1 THEN NULL ELSE reverse_failure END
                WHERE id = ?
                """, [.real(Date().timeIntervalSince1970), .integer(reversed ? 1 : 0), id])
            try StopIdentityStore(db).associate(routeID: route.id.uuidString)
            guard let stored = try readRoutes(from: db, matching: id).first else { throw Self.invalidRecord }
            try Task.checkCancellation()
            return stored
        }
    }

    private func existingID(for route: SavedRoute, in db: SQLiteDatabase) throws -> UUID? {
        let routes = try db.query("SELECT id, number FROM routes WHERE archived = 0 ORDER BY rowid")
        if routes.contains(where: { Self.uuid($0[0]) == route.id }) { return route.id }
        return routes.first { $0[1].string?.caseInsensitiveCompare(route.routeNumber) == .orderedSame }
            .flatMap { Self.uuid($0[0]) }
    }

    func archive(_ id: UUID) throws {
        let db = try connection()
        try db.transaction {
            try archive(.text(id.uuidString), in: db)
            try StopIdentityStore(db).removeOrphans()
        }
    }

    private func archive(_ id: Value, in db: SQLiteDatabase) throws {
        try db.execute("UPDATE routes SET archived = 1 WHERE id = ?", [id])
        try db.execute("DELETE FROM recent_routes WHERE route_id = ?", [id])
    }

    func recentRouteIDs(defaults: UserDefaults = .standard) throws -> [UUID] {
        try recentRouteIDs(in: connection(), defaults: defaults)
    }

    func recentRouteIDs(in db: SQLiteDatabase, defaults: UserDefaults = .standard) throws -> [UUID] {
        try importRecentRoutes(defaults: defaults, in: db)
        return try recentIDs(in: db)
    }

    private func importRecentRoutes(defaults: UserDefaults, in db: SQLiteDatabase) throws {
        let marker = "SELECT 1 FROM migrations WHERE name = 'recent-route-activity-v1'"
        if try db.query(marker).isEmpty {
            try db.transaction {
                guard try db.query(marker).isEmpty else { return }
                let ids = defaults.stringArray(forKey: "recentRouteActivity") ?? []
                for id in ids.prefix(24).reversed() {
                    try insertActivity(id, in: db)
                }
                try db.execute("INSERT INTO migrations VALUES ('recent-route-activity-v1')")
            }
        }
    }

    func recordActivity(_ id: UUID) throws -> [UUID] {
        // Import the old list before a drive or edit can change its order.
        let db = try connection()
        try importRecentRoutes(defaults: .standard, in: db)
        return try db.transaction {
            try insertActivity(id.uuidString, in: db)
            try db.execute("""
                DELETE FROM recent_routes WHERE position NOT IN
                    (SELECT position FROM recent_routes ORDER BY position DESC LIMIT 24)
                """)
            return try recentIDs(in: db)
        }
    }

    private func insertActivity(_ id: String, in db: SQLiteDatabase) throws {
        try db.execute("""
            INSERT OR REPLACE INTO recent_routes(route_id) SELECT id FROM routes WHERE id = ? AND archived = 0
            """, [.text(id)])
    }

    private func recentIDs(in db: SQLiteDatabase) throws -> [UUID] {
        try db.query("""
            SELECT route_id FROM recent_routes JOIN routes ON routes.id = route_id
            WHERE archived = 0 ORDER BY position DESC
            """).compactMap { Self.uuid($0[0]) }
    }

    private func write(_ route: SavedRoute, to db: SQLiteDatabase, importing: Bool) throws {
        let id = Value.text(route.id.uuidString)
        let routes = try db.query("SELECT id, number FROM routes WHERE archived = 0")
        if !importing {
            for row in routes where row[0].string != id.string &&
                row[1].string?.caseInsensitiveCompare(route.routeNumber) == .orderedSame {
                try archive(row[0], in: db)
            }
        }

        try db.execute("INSERT OR IGNORE INTO agencies VALUES (?, ?, NULL, ?)",
                       [Self.localAgency, .text("Local routes"), .text(TimeZone.current.identifier)])
        let number = RouteNumberParts(route.routeNumber)
        let base = number.digits.isEmpty ? route.routeNumber.uppercased() : number.prefix + number.digits
        let family = Value.text(base.isEmpty ? route.id.uuidString : base)
        let color = [route.color.red, route.color.green, route.color.blue, route.color.alpha].map(Value.real)
        try db.execute("INSERT OR IGNORE INTO route_families VALUES (?, ?, ?, ?, ?, ?, ?)",
                       [family, Self.localAgency, .text(base.isEmpty ? route.id.uuidString : base)] + color)

        let previous = try db.query("""
            SELECT r.family_id, COALESCE(r.legacy_red, f.red), COALESCE(r.legacy_green, f.green),
                   COALESCE(r.legacy_blue, f.blue), COALESCE(r.legacy_alpha, f.alpha)
            FROM routes r JOIN route_families f ON f.id = r.family_id WHERE r.id = ?
            """, [id]).first
        let shared = try db.query("SELECT red, green, blue, alpha FROM route_families WHERE id = ?", [family]).first
        var legacyColor: [Value] = Array(repeating: .null, count: 4)
        if let shared, Self.color(shared, at: 0) != route.color {
            if importing || (previous?[0].string == family.string && previous.flatMap({ Self.color($0, at: 1) }) == route.color) {
                legacyColor = color
            } else if previous?[0].string == family.string {
                try db.execute("UPDATE route_families SET red = ?, green = ?, blue = ?, alpha = ? WHERE id = ?", color + [family])
                try db.execute("""
                    UPDATE routes SET legacy_red = NULL, legacy_green = NULL, legacy_blue = NULL, legacy_alpha = NULL
                    WHERE family_id = ?
                    """, [family])
            } else if try db.query("SELECT 1 FROM routes WHERE family_id = ? AND archived = 0 LIMIT 1", [family]).isEmpty {
                // Reusing a number with no active family members starts with the new route's colour.
                try db.execute("""
                    UPDATE routes SET legacy_red = COALESCE(legacy_red, ?), legacy_green = COALESCE(legacy_green, ?),
                                      legacy_blue = COALESCE(legacy_blue, ?), legacy_alpha = COALESCE(legacy_alpha, ?)
                    WHERE family_id = ?
                    """, shared + [family])
                try db.execute("UPDATE route_families SET red = ?, green = ?, blue = ?, alpha = ? WHERE id = ?", color + [family])
            }
        }
        try db.execute("""
            INSERT INTO routes (id, family_id, number, name, saved_at, reverse_failure,
                                legacy_red, legacy_green, legacy_blue, legacy_alpha)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET family_id=excluded.family_id, number=excluded.number, name=excluded.name,
                saved_at=excluded.saved_at, reverse_failure=excluded.reverse_failure, archived=0,
                legacy_red=excluded.legacy_red, legacy_green=excluded.legacy_green,
                legacy_blue=excluded.legacy_blue, legacy_alpha=excluded.legacy_alpha
            """, [id, family, .text(route.routeNumber), .text(route.name), .real(route.savedAt.timeIntervalSince1970),
                  Self.text(route.reverseFailure)] + legacyColor)

        if let names = route.branchNames {
            try db.execute("""
                INSERT OR REPLACE INTO branch_names
                (route_id, base_name, forward_qualifier, reverse_qualifier, forward_name_override, reverse_name_override)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [id, .text(names.base), .text(names.forward), .text(names.reverse),
                      Self.text(names.forwardNameOverride), Self.text(names.reverseNameOverride)])
        } else {
            try db.execute("DELETE FROM branch_names WHERE route_id = ?", [id])
        }
        try db.execute("DELETE FROM route_names WHERE route_id = ?", [id])
        try db.executeMany("INSERT OR REPLACE INTO route_names VALUES (?, ?, ?, ?)",
                           Set(route.names.keys).union(route.spokenNames.keys).sorted().map { language in
                               [id, .text(language), Self.text(route.names[language]), Self.text(route.spokenNames[language])]
                           })

        var links = try waypointLinks(for: id, including: route.waypoints + (route.reverseDirection?.waypoints ?? []), in: db)
        try writeDirection(route.forwardDirection, reversed: false, route: route, links: &links, to: db)
        if let reverse = route.reverseDirection {
            try writeDirection(reverse, reversed: true, route: route, links: &links, to: db)
        } else {
            try db.execute("""
                UPDATE pattern_versions SET is_current = 0 WHERE is_current = 1 AND pattern_id IN
                    (SELECT id FROM patterns WHERE route_id = ? AND pattern_key = 'reverse')
                """, [id])
        }
    }

    private func waypointLinks(for id: Value, including waypoints: [SavedWaypoint], in db: SQLiteDatabase) throws -> [UUID: Value] {
        // Capture existing route-local identity before retiring the current versions.
        var links: [UUID: Value] = [:]
        for row in try db.query("""
            SELECT s.editor_waypoint_id, l.waypoint_id
            FROM pattern_stops s JOIN waypoint_locations l ON l.id = s.location_id
            JOIN pattern_versions v ON v.id = s.version_id AND v.is_current = 1
            JOIN patterns p ON p.id = v.pattern_id WHERE p.route_id = ? AND p.pattern_key IN ('forward', 'reverse')
            """, [id]) {
            if let uuid = Self.uuid(row[0]) { links[uuid] = row[1] }
        }
        let originalLinks = links
        for waypoint in waypoints {
            guard let managedID = waypoint.managedWaypointID else { continue }
            let value = Value.text(managedID.uuidString)
            if originalLinks[waypoint.id]?.string != value.string { links[waypoint.id] = value }
        }
        return links
    }

    private func writeDirection(_ direction: SavedRouteDirection, reversed: Bool, route: SavedRoute,
                                links: inout [UUID: Value], to db: SQLiteDatabase) throws {
        let key = reversed ? "reverse" : "forward"
        let pattern = Value.text("\(route.id.uuidString)/\(key)")
        let version = Value.text(UUID().uuidString)
        try db.execute("INSERT OR IGNORE INTO patterns VALUES (?, ?, ?, ?)",
                       [pattern, .text(route.id.uuidString), .text(key), .integer(reversed ? 1 : 0)])
        // Keep unchanged occurrences in their established groups even if another group is now closer.
        let previous = try db.query("""
            SELECT s.editor_waypoint_id, s.latitude, s.longitude, s.stop_identity_id, s.road_bearing, s.placement_kind
            FROM pattern_versions v JOIN pattern_stops s ON s.version_id = v.id
            WHERE v.pattern_id = ? AND v.is_current = 1 AND s.stop_identity_id IS NOT NULL
            """, [pattern])
        let priorStops = Dictionary(grouping: previous, by: { $0[0].string })
        try db.execute("UPDATE pattern_versions SET is_current = 0 WHERE pattern_id = ? AND is_current = 1", [pattern])
        try db.execute("""
            INSERT INTO pattern_versions (id, pattern_id, revision, is_current, headsign, manual_road_snapping,
                                          avoid_highways, automatic_stop_mode, stop_interval_m, trip_interval_h)
            VALUES (?, ?, (SELECT COALESCE(MAX(revision), 0) + 1 FROM pattern_versions WHERE pattern_id = ?), 1, ?, ?, ?, ?, ?, ?)
            """, [version, pattern, pattern, .text(direction.destinationName ?? "Destination"),
                  .integer(route.manualRoadSnapping ? 1 : 0), .integer(route.avoidHighways ? 1 : 0),
                  Self.text(direction.automaticOptions?.mode.rawValue), Self.real(direction.automaticOptions?.stopInterval),
                  Self.real(direction.automaticOptions?.tripHours)])
        if let terminal = direction.waypoints.last {
            try db.executeMany("INSERT OR REPLACE INTO pattern_headsigns VALUES (?, ?, ?, NULL)",
                               terminal.names.sorted(by: { $0.key < $1.key }).filter { $0.key != "default" }.map {
                                   [version, .text($0.key), .text($0.value)]
                               })
        }
        for (index, waypoint) in direction.waypoints.enumerated() {
            let match = links[waypoint.id] ?? waypoint.managedWaypointID.map { Value.text($0.uuidString) }
            let location = try location(for: waypoint, linkedTo: match, database: db)
            // Preserve old editor IDs, including the forward/reverse pairing. Navigation
            // still uses those IDs per route while the network uses the separate location.
            links[waypoint.id] = location.waypoint
            let sequence = Value.integer(Int64(index))
            let isRoadTrip = direction.automaticOptions?.mode == .roadTrip
            let link = isRoadTrip ? StopLink() : waypoint.stopLink
            let prior = isRoadTrip ? nil : priorStops[waypoint.id.uuidString]?.first {
                $0[1].double == waypoint.latitude && $0[2].double == waypoint.longitude && $0[5].string == link.kind?.rawValue
            }
            // An explicitly selected canonical pin can disambiguate colocated stop identities.
            let selectedIdentity: Value?
            if waypoint.isSelected, let id = waypoint.stopIdentityID, prior?[3].int != id {
                selectedIdentity = try db.query("""
                    SELECT id FROM stop_identities WHERE id = ? AND latitude = ? AND longitude = ?
                    """, [.integer(id), .real(waypoint.latitude), .real(waypoint.longitude)]).first?.first
            } else {
                selectedIdentity = nil
            }
            try db.execute("""
                INSERT INTO pattern_stops (version_id, stop_sequence, visit_id, editor_waypoint_id, location_id,
                                           latitude, longitude, title, leg_time, estimated_arrival, planned_dwell_s,
                                           pin_latitude, pin_longitude, is_selected, name_overrides, placement_kind,
                                           stop_identity_id, road_bearing)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [version, sequence, .text("\(pattern.string ?? key)/\(waypoint.id.uuidString)/\(index)"),
                      .text(waypoint.id.uuidString), location.id, .real(waypoint.latitude), .real(waypoint.longitude),
                      Self.text(waypoint.originalTitle), Self.real(waypoint.travelTimeFromPrevious),
                      Self.real(waypoint.estimatedArrival?.timeIntervalSince1970),
                      .integer(Int64(waypoint.plannedDwellSeconds)), Self.real(waypoint.requestedCoordinate?.latitude),
                      Self.real(waypoint.requestedCoordinate?.longitude), .integer(waypoint.isSelected ? 1 : 0),
                      .blob(try JSONEncoder().encode(link.overrides.sorted())), Self.text(link.kind?.rawValue),
                      selectedIdentity ?? prior?[3] ?? .null, prior?[4] ?? .null])
            try db.executeMany("INSERT OR REPLACE INTO pattern_stop_names VALUES (?, ?, ?, ?, NULL)",
                               waypoint.originalNames.sorted(by: { $0.key < $1.key }).map {
                                   [version, sequence, .text($0.key), .text($0.value)]
                               })
        }
        for (index, leg) in direction.drivingLegs.enumerated() {
            let sequence = Value.integer(Int64(index))
            try db.execute("INSERT INTO pattern_legs VALUES (?, ?, ?, ?, ?, ?)",
                           [version, sequence, .text(leg.fromWaypointID.uuidString), .text(leg.toWaypointID.uuidString),
                            .real(leg.distance), .real(leg.travelTime)])
            try writeLegPoints(leg.points, version: version, sequence: sequence, in: db)
        }
        try db.executeMany("INSERT INTO shape_points VALUES (?, ?, ?, ?)",
                           direction.polyline.enumerated().lazy.map { index, point in
                               [version, .integer(Int64(index)), .real(point.latitude), .real(point.longitude)]
                           })
        try db.executeMany("INSERT INTO pattern_reviews VALUES (?, ?, ?)",
                           direction.reviewStopIDs.enumerated().map { [version, .integer(Int64($0.offset)), .text($0.element.uuidString)] })
    }

    private func writeLegPoints(_ points: [SavedMapPoint], version: Value, sequence: Value, in db: SQLiteDatabase) throws {
        try db.executeMany("INSERT INTO leg_points VALUES (?, ?, ?, ?, ?)", points.enumerated().lazy.map { index, point in
            [version, sequence, .integer(Int64(index)), .real(point.x), .real(point.y)]
        })
    }

    private func location(for waypoint: SavedWaypoint, linkedTo existing: Value?, database db: SQLiteDatabase) throws
        -> (id: Value, waypoint: Value) {
        let latitude = waypoint.requestedCoordinate?.latitude ?? waypoint.latitude
        let longitude = waypoint.requestedCoordinate?.longitude ?? waypoint.longitude
        let coordinate: [Value] = [.real(latitude), .real(longitude)]
        let matches = try db.query("""
            SELECT id, waypoint_id FROM waypoint_locations WHERE latitude = ? AND longitude = ? ORDER BY rowid
            """, coordinate)
        if let match = matches.first(where: { existing == nil || $0[1].string == existing?.string }) {
            return (match[0], match[1])
        }
        if let existing {
            let close = try nearbyLocations(latitude: latitude, longitude: longitude, radius: 5, in: db)
            if let match = close.first(where: { $0.waypointID.uuidString == existing.string }) {
                return (.text(match.locationID), existing)
            }
        }
        let waypointID = existing ?? .text(UUID().uuidString)
        if try db.query("SELECT 1 FROM waypoints WHERE id = ?", [waypointID]).isEmpty {
            try db.execute("INSERT INTO waypoints (id, default_name) VALUES (?, ?)", [waypointID, Self.text(waypoint.title)])
            try db.executeMany("INSERT OR REPLACE INTO waypoint_names VALUES (?, ?, ?, NULL)",
                               waypoint.names.sorted(by: { $0.key < $1.key }).filter { $0.key != "default" }.map {
                                   [waypointID, .text($0.key), .text($0.value)]
                               })
        }
        let location = Value.text(UUID().uuidString)
        try db.execute("INSERT INTO waypoint_locations (id, waypoint_id, latitude, longitude) VALUES (?, ?, ?, ?)",
                       [location, waypointID] + coordinate)
        return (location, waypointID)
    }

    private func readDirection(_ version: Value, from db: SQLiteDatabase) throws -> SavedRouteDirection {
        let names = Dictionary(grouping: try db.query("""
            SELECT stop_sequence, language_tag, display_name FROM pattern_stop_names WHERE version_id = ?
            """, [version]), by: { $0[0].int })
        let waypoints = try db.query("""
            SELECT stop_sequence, editor_waypoint_id, s.latitude, s.longitude, title, leg_time, estimated_arrival,
                   planned_dwell_s, pin_latitude, pin_longitude, l.waypoint_id, s.is_selected, s.name_overrides, s.placement_kind,
                   i.id, i.latitude, i.longitude, i.names, i.user_languages
            FROM pattern_stops s JOIN waypoint_locations l ON l.id = s.location_id
            LEFT JOIN stop_identities i ON i.id = s.stop_identity_id
            WHERE version_id = ? ORDER BY stop_sequence
            """, [version]).map { row in
                guard let id = Self.uuid(row[1]), let lat = row[2].double, let lon = row[3].double else {
                    throw Self.invalidRecord
                }
                var translations: [String: String] = [:]
                for entry in names[row[0].int] ?? [] {
                    if let language = entry[1].string, let name = entry[2].string { translations[language] = name }
                }
                let pin = row[8].double.flatMap { latitude in
                    row[9].double.map { SavedCoordinate(CLLocationCoordinate2D(latitude: latitude, longitude: $0)) }
                }
                let overrides = try row[12].data.map { try JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
                let link = StopLink(identity: try StopIdentityStore.decode(row[14...]), overrides: overrides,
                                    kind: row[13].string.flatMap(StopFeatureKind.init))
                return SavedWaypoint(id: id, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                     title: row[4].string, travelTimeFromPrevious: row[5].double,
                                     estimatedArrival: row[6].double.map(Date.init(timeIntervalSince1970:)), names: translations,
                                     plannedDwellSeconds: Int(row[7].int ?? 0), requestedCoordinate: pin,
                                     managedWaypointID: Self.uuid(row[10]), isSelected: row[11].int != 0, stopLink: link)
            }
        let points = try db.query("""
            SELECT latitude, longitude FROM shape_points WHERE version_id = ? ORDER BY sequence
            """, [version]).map { row in
                guard let lat = row[0].double, let lon = row[1].double else { throw Self.invalidRecord }
                return SavedCoordinate(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        let legs = try db.query("""
            SELECT from_waypoint_id, to_waypoint_id, distance_m, travel_time_s, sequence
            FROM pattern_legs WHERE version_id = ? ORDER BY sequence
            """, [version]).map { row in
                guard let from = Self.uuid(row[0]), let to = Self.uuid(row[1]), let distance = row[2].double,
                      let travelTime = row[3].double else { throw Self.invalidRecord }
                let points = try db.query("""
                    SELECT x, y FROM leg_points WHERE version_id = ? AND leg_sequence = ? ORDER BY point_sequence
                    """, [version, row[4]]).map { point in
                        guard let x = point[0].double, let y = point[1].double else { throw Self.invalidRecord }
                        return SavedMapPoint(MKMapPoint(x: x, y: y))
                    }
                return SavedDrivingLeg(fromWaypointID: from, toWaypointID: to,
                                       points: points,
                                       distance: distance, travelTime: travelTime)
            }
        let reviews = try db.query("""
            SELECT editor_waypoint_id FROM pattern_reviews WHERE version_id = ? ORDER BY sequence
            """, [version]).map { row in
                guard let id = Self.uuid(row[0]) else { throw Self.invalidRecord }
                return id
            }
        let options = try db.query("""
            SELECT automatic_stop_mode, stop_interval_m, trip_interval_h FROM pattern_versions WHERE id = ?
            """, [version]).first.flatMap { row -> AutomaticRouteOptions? in
                guard let rawMode = row[0].string, let mode = AutomaticStopMode(rawValue: rawMode),
                      let interval = row[1].double, let hours = row[2].double else { return nil }
                return AutomaticRouteOptions(mode: mode, stopInterval: interval, tripHours: hours)
            }
        return SavedRouteDirection(waypoints: waypoints, polyline: points, drivingLegs: legs, reviewStopIDs: reviews,
                                   automaticOptions: options)
    }

    private static func uuid(_ value: Value) -> UUID? { value.string.flatMap(UUID.init(uuidString:)) }
    static func text(_ string: String?) -> Value { string.map(Value.text) ?? .null }
    static func real(_ number: Double?) -> Value { number.map(Value.real) ?? .null }

    static func color(_ row: [Value], at index: Int) -> SavedRouteColor? {
        guard let red = row[index].double, let green = row[index + 1].double,
              let blue = row[index + 2].double, let alpha = row[index + 3].double else { return nil }
        return SavedRouteColor(red: red, green: green, blue: blue, alpha: alpha)
    }
}

/// A location can be suggested for grouping while the route keeps its own exact navigation point.
struct NearbyWaypoint: Identifiable {
    var id: UUID { waypointID }
    let waypointID: UUID
    let locationID: String
    let name: String?
    let distance: Double
}

nonisolated extension RouteDatabase {
    func nearbyWaypoints(at coordinate: CLLocationCoordinate2D) throws -> [NearbyWaypoint] {
        var seen = Set<UUID>()
        return try nearbyLocations(latitude: coordinate.latitude, longitude: coordinate.longitude,
                                   radius: 50, in: connection()).filter { seen.insert($0.waypointID).inserted }
    }

    private func nearbyLocations(latitude: Double, longitude: Double, radius: Double, in db: SQLiteDatabase)
        throws -> [NearbyWaypoint] {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return [] }
        let latPadding = radius / 110_000
        let lonPadding = min(180, latPadding / max(0.000001, cos(latitude * .pi / 180)))
        let west = longitude - lonPadding
        let east = longitude + lonPadding
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        return try db.query("""
            SELECT l.id, w.id, w.default_name, l.latitude, l.longitude
            FROM waypoint_location_index i JOIN waypoint_locations l ON l.rowid = i.row_id
            JOIN waypoints w ON w.id = l.waypoint_id
            WHERE i.south <= ?1 AND i.north >= ?2
              AND ((i.west <= ?3 AND i.east >= ?4) OR i.west <= ?3 - 360 OR i.east >= ?4 + 360)
            """, [.real(latitude + latPadding), .real(latitude - latPadding), .real(east), .real(west)])
            .compactMap { row -> NearbyWaypoint? in
                guard let id = Self.uuid(row[1]), let location = row[0].string, let lat = row[3].double,
                      let lon = row[4].double else { return nil }
                let distance = origin.distance(from: CLLocation(latitude: lat, longitude: lon))
                guard distance <= radius else { return nil }
                return NearbyWaypoint(waypointID: id, locationID: location, name: row[2].string, distance: distance)
            }
            .sorted { ($0.distance, $0.locationID) < ($1.distance, $1.locationID) }
    }
}
