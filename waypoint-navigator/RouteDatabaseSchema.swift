import NavigationCore

nonisolated extension RouteDatabase {
    static let driveResumeSchema = """
        CREATE TABLE IF NOT EXISTS drive_resume (
            slot INTEGER PRIMARY KEY CHECK(slot = 1),
            run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
            updated_at REAL NOT NULL,
            context BLOB NOT NULL,
            checkpoint BLOB
        );
        """

    static let roadTripRefinementSchema = """
        CREATE TABLE IF NOT EXISTS road_trip_refinement (
            slot INTEGER PRIMARY KEY CHECK(slot = 1),
            job_id TEXT NOT NULL,
            expires_at REAL NOT NULL,
            payload BLOB NOT NULL
        );
        """
    static let stopServiceIndex = """
        CREATE INDEX IF NOT EXISTS recorded_stop_service ON run_visits(stop_identity_id, actual_at DESC)
        WHERE status = 'passed' AND actual_at IS NOT NULL;
        """

    func upgradeStopServiceHistory(in db: SQLiteDatabase) throws {
        if try !db.query("PRAGMA table_info(run_visits)").contains(where: { $0[1].string == "stop_identity_id" }) {
            // Keep the recorded number even if the route or shared stop is later removed.
            try db.execute("ALTER TABLE run_visits ADD COLUMN stop_identity_id INTEGER")
        }
        try db.script(Self.stopServiceIndex)
        try db.execute("""
            UPDATE run_visits AS visit SET stop_identity_id = (
                SELECT COALESCE(s.stop_identity_id, (
                    SELECT current_stop.stop_identity_id
                    FROM pattern_versions current_version
                    JOIN pattern_stops current_stop ON current_stop.version_id = current_version.id
                    WHERE current_version.pattern_id = version.pattern_id AND current_version.is_current = 1
                      AND current_stop.editor_waypoint_id = s.editor_waypoint_id
                      AND current_stop.latitude = s.latitude AND current_stop.longitude = s.longitude
                      AND current_stop.stop_identity_id IS NOT NULL
                    ORDER BY current_stop.stop_sequence LIMIT 1
                ))
                FROM runs run JOIN navigation_plans plan ON plan.id = run.plan_id
                JOIN pattern_versions version ON version.id = plan.version_id
                JOIN pattern_stops s ON s.version_id = version.id AND s.stop_sequence = visit.sequence
                WHERE run.id = visit.run_id AND s.visit_id = visit.visit_id
                  AND COALESCE(version.automatic_stop_mode, '') <> 'Road Trip'
            )
            WHERE visit.stop_identity_id IS NULL
            """)
    }

    static let versionTwoTables = """
        CREATE TABLE leg_points (
            version_id TEXT NOT NULL, leg_sequence INTEGER NOT NULL, point_sequence INTEGER NOT NULL,
            x REAL NOT NULL, y REAL NOT NULL, PRIMARY KEY(version_id, leg_sequence, point_sequence),
            FOREIGN KEY(version_id, leg_sequence) REFERENCES pattern_legs(version_id, sequence)
        ) WITHOUT ROWID;
        CREATE TABLE recent_routes (
            position INTEGER PRIMARY KEY, route_id TEXT UNIQUE NOT NULL REFERENCES routes(id)
        );
        """

    static let tripHistorySchema = """
        CREATE TABLE run_route_identity (
            run_id TEXT PRIMARY KEY NOT NULL REFERENCES runs(id),
            number TEXT NOT NULL, name TEXT NOT NULL, destination TEXT,
            red REAL, green REAL, blue REAL, alpha REAL
        );
        CREATE INDEX runs_history_order ON runs(started_at DESC, id DESC);
        """

    static let directionOptionsUpgrade = """
        ALTER TABLE pattern_stops ADD COLUMN is_selected INTEGER NOT NULL DEFAULT 1 CHECK(is_selected IN (0, 1));
        ALTER TABLE pattern_versions ADD COLUMN automatic_stop_mode TEXT;
        ALTER TABLE pattern_versions ADD COLUMN stop_interval_m REAL;
        ALTER TABLE pattern_versions ADD COLUMN trip_interval_h REAL;
        """

    static let specialRouteNumberSchema = """
        CREATE TABLE special_route_number_cycle (
            slot INTEGER PRIMARY KEY CHECK(slot = 1),
            started_at REAL NOT NULL,
            last_number INTEGER NOT NULL CHECK(last_number BETWEEN 1 AND 999)
        );
        """

    static let branchSchema = """
        CREATE TABLE IF NOT EXISTS branch_names (
            route_id TEXT PRIMARY KEY REFERENCES routes(id), base_name TEXT NOT NULL,
            forward_qualifier TEXT NOT NULL, reverse_qualifier TEXT NOT NULL
        );
        """

    static let branchNameOverridesUpgrade = """
        ALTER TABLE branch_names ADD COLUMN forward_name_override TEXT;
        ALTER TABLE branch_names ADD COLUMN reverse_name_override TEXT;
        """

    static let schema = """
        CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL);
        CREATE TABLE agencies (
            id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, website TEXT, timezone TEXT NOT NULL
        );
        CREATE TABLE route_families (
            id TEXT PRIMARY KEY NOT NULL, agency_id TEXT NOT NULL REFERENCES agencies(id),
            base_number TEXT NOT NULL, red REAL NOT NULL, green REAL NOT NULL,
            blue REAL NOT NULL, alpha REAL NOT NULL, UNIQUE(agency_id, base_number)
        );
        CREATE TABLE routes (
            id TEXT PRIMARY KEY NOT NULL, family_id TEXT NOT NULL REFERENCES route_families(id),
            number TEXT NOT NULL, name TEXT NOT NULL, route_type INTEGER NOT NULL DEFAULT 3,
            saved_at REAL NOT NULL, reverse_failure TEXT, archived INTEGER NOT NULL DEFAULT 0,
            legacy_red REAL, legacy_green REAL, legacy_blue REAL, legacy_alpha REAL
        );
        CREATE INDEX routes_library ON routes(archived, number);
        CREATE TABLE route_names (
            route_id TEXT NOT NULL REFERENCES routes(id),
            language_tag TEXT COLLATE NOCASE NOT NULL, display_name TEXT, spoken_name TEXT,
            PRIMARY KEY(route_id, language_tag)
        );
        CREATE TABLE patterns (
            id TEXT PRIMARY KEY NOT NULL, route_id TEXT NOT NULL REFERENCES routes(id),
            pattern_key TEXT NOT NULL, direction_id INTEGER NOT NULL CHECK(direction_id IN (0, 1)),
            UNIQUE(route_id, pattern_key)
        );
        CREATE TABLE pattern_versions (
            id TEXT PRIMARY KEY NOT NULL, pattern_id TEXT NOT NULL REFERENCES patterns(id),
            revision INTEGER NOT NULL, is_current INTEGER NOT NULL,
            headsign TEXT, manual_road_snapping INTEGER NOT NULL, avoid_highways INTEGER NOT NULL,
            automatic_stop_mode TEXT, stop_interval_m REAL, trip_interval_h REAL,
            UNIQUE(pattern_id, revision)
        );
        CREATE UNIQUE INDEX current_pattern_version ON pattern_versions(pattern_id) WHERE is_current = 1;
        CREATE TABLE pattern_headsigns (
            version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            language_tag TEXT COLLATE NOCASE NOT NULL, display_name TEXT, spoken_name TEXT,
            PRIMARY KEY(version_id, language_tag)
        );
        CREATE TABLE waypoints (
            id TEXT PRIMARY KEY NOT NULL, default_name TEXT, merged_into TEXT REFERENCES waypoints(id)
        );
        CREATE TABLE waypoint_names (
            waypoint_id TEXT NOT NULL REFERENCES waypoints(id),
            language_tag TEXT COLLATE NOCASE NOT NULL, display_name TEXT, spoken_name TEXT,
            PRIMARY KEY(waypoint_id, language_tag)
        );
        CREATE TABLE waypoint_locations (
            id TEXT PRIMARY KEY NOT NULL, waypoint_id TEXT NOT NULL REFERENCES waypoints(id),
            latitude REAL NOT NULL, longitude REAL NOT NULL, osm_type TEXT, osm_id TEXT,
            UNIQUE(waypoint_id, latitude, longitude)
        );
        CREATE INDEX waypoint_location_coordinates ON waypoint_locations(latitude, longitude);
        CREATE VIRTUAL TABLE waypoint_location_index USING rtree(row_id, south, north, west, east);
        CREATE TRIGGER waypoint_location_insert AFTER INSERT ON waypoint_locations BEGIN
            INSERT INTO waypoint_location_index VALUES
                (new.rowid, new.latitude, new.latitude, new.longitude, new.longitude);
        END;
        CREATE TRIGGER waypoint_location_update AFTER UPDATE OF latitude, longitude ON waypoint_locations BEGIN
            UPDATE waypoint_location_index SET south = new.latitude, north = new.latitude,
                west = new.longitude, east = new.longitude WHERE row_id = new.rowid;
        END;
        CREATE TRIGGER waypoint_location_delete AFTER DELETE ON waypoint_locations BEGIN
            DELETE FROM waypoint_location_index WHERE row_id = old.rowid;
        END;
        CREATE TABLE waypoint_location_names (
            location_id TEXT NOT NULL REFERENCES waypoint_locations(id),
            language_tag TEXT COLLATE NOCASE NOT NULL, display_name TEXT, spoken_name TEXT,
            PRIMARY KEY(location_id, language_tag)
        );
        CREATE TABLE pattern_stops (
            version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            stop_sequence INTEGER NOT NULL CHECK(stop_sequence >= 0),
            visit_id TEXT NOT NULL, editor_waypoint_id TEXT NOT NULL,
            location_id TEXT NOT NULL REFERENCES waypoint_locations(id),
            latitude REAL NOT NULL, longitude REAL NOT NULL, pin_latitude REAL, pin_longitude REAL,
            title TEXT, leg_time REAL, estimated_arrival REAL,
            planned_dwell_s INTEGER NOT NULL DEFAULT 0 CHECK(planned_dwell_s >= 0),
            is_selected INTEGER NOT NULL DEFAULT 1 CHECK(is_selected IN (0, 1)),
            PRIMARY KEY(version_id, stop_sequence), UNIQUE(version_id, visit_id)
        );
        CREATE INDEX pattern_stops_location ON pattern_stops(location_id);
        CREATE TABLE pattern_stop_names (
            version_id TEXT NOT NULL, stop_sequence INTEGER NOT NULL,
            language_tag TEXT NOT NULL, display_name TEXT, spoken_name TEXT,
            PRIMARY KEY(version_id, stop_sequence, language_tag),
            FOREIGN KEY(version_id, stop_sequence) REFERENCES pattern_stops(version_id, stop_sequence)
        );
        CREATE TABLE pattern_reviews (
            version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            sequence INTEGER NOT NULL, editor_waypoint_id TEXT NOT NULL,
            PRIMARY KEY(version_id, sequence)
        );
        CREATE TABLE pattern_legs (
            version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            sequence INTEGER NOT NULL, from_waypoint_id TEXT NOT NULL, to_waypoint_id TEXT NOT NULL,
            distance_m REAL NOT NULL, travel_time_s REAL NOT NULL,
            PRIMARY KEY(version_id, sequence)
        );
        \(versionTwoTables)
        CREATE TABLE shape_points (
            version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            sequence INTEGER NOT NULL, latitude REAL NOT NULL, longitude REAL NOT NULL,
            PRIMARY KEY(version_id, sequence)
        );
        CREATE TABLE transfers (
            from_location_id TEXT NOT NULL REFERENCES waypoint_locations(id),
            to_location_id TEXT NOT NULL REFERENCES waypoint_locations(id),
            transfer_type INTEGER NOT NULL DEFAULT 0, minimum_time_s INTEGER CHECK(minimum_time_s >= 0),
            PRIMARY KEY(from_location_id, to_location_id)
        );
        CREATE TABLE services (
            id TEXT PRIMARY KEY NOT NULL, agency_id TEXT NOT NULL REFERENCES agencies(id),
            weekday_mask INTEGER NOT NULL CHECK(weekday_mask BETWEEN 0 AND 127),
            start_date TEXT, end_date TEXT, CHECK(start_date <= end_date)
        );
        CREATE TABLE service_dates (
            service_id TEXT NOT NULL REFERENCES services(id), service_date TEXT NOT NULL,
            exception_type INTEGER NOT NULL CHECK(exception_type IN (1, 2)),
            PRIMARY KEY(service_id, service_date)
        );
        CREATE TABLE trips (
            id TEXT PRIMARY KEY NOT NULL, version_id TEXT NOT NULL REFERENCES pattern_versions(id),
            service_id TEXT NOT NULL REFERENCES services(id), UNIQUE(id, version_id)
        );
        CREATE TABLE trip_stop_times (
            trip_id TEXT NOT NULL, version_id TEXT NOT NULL, stop_sequence INTEGER NOT NULL,
            arrival_s INTEGER NOT NULL CHECK(arrival_s >= 0), departure_s INTEGER NOT NULL CHECK(departure_s >= arrival_s),
            timepoint INTEGER NOT NULL DEFAULT 0 CHECK(timepoint IN (0, 1)),
            PRIMARY KEY(trip_id, stop_sequence),
            FOREIGN KEY(trip_id, version_id) REFERENCES trips(id, version_id),
            FOREIGN KEY(version_id, stop_sequence) REFERENCES pattern_stops(version_id, stop_sequence)
        );
        CREATE TABLE trip_occurrences (
            id TEXT PRIMARY KEY NOT NULL, trip_id TEXT NOT NULL REFERENCES trips(id),
            service_date TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'scheduled', UNIQUE(trip_id, service_date)
        );
        CREATE TABLE navigation_plans (
            id TEXT PRIMARY KEY NOT NULL, version_id TEXT REFERENCES pattern_versions(id),
            planned_departure REAL NOT NULL, snapshot BLOB NOT NULL,
            planned_distance_m REAL CHECK(planned_distance_m >= 0)
        );
        CREATE TABLE latest_navigation_plan (
            slot INTEGER PRIMARY KEY CHECK(slot = 1), plan_id TEXT NOT NULL REFERENCES navigation_plans(id)
        );
        CREATE TABLE runs (
            id TEXT PRIMARY KEY NOT NULL, plan_id TEXT NOT NULL REFERENCES navigation_plans(id),
            route_id TEXT REFERENCES routes(id), trip_occurrence_id TEXT REFERENCES trip_occurrences(id),
            started_at REAL NOT NULL, ended_at REAL, end_reason TEXT,
            schedule_offset_s REAL NOT NULL DEFAULT 0, mode TEXT NOT NULL,
            last_confirmed_at REAL, last_progress_m REAL
        );
        CREATE INDEX runs_route_start ON runs(route_id, started_at);
        \(driveResumeSchema)
        \(tripHistorySchema)
        \(specialRouteNumberSchema)
        \(branchSchema)
        \(roadTripRefinementSchema)
        \(branchNameOverridesUpgrade)
        CREATE TABLE run_visits (
            run_id TEXT NOT NULL REFERENCES runs(id), sequence INTEGER NOT NULL, visit_id TEXT NOT NULL,
            location_id TEXT REFERENCES waypoint_locations(id),
            planned_arrival REAL NOT NULL, planned_departure REAL NOT NULL,
            actual_at REAL, delay_s REAL, status TEXT NOT NULL DEFAULT 'pending', stop_identity_id INTEGER,
            PRIMARY KEY(run_id, sequence)
        );
        \(stopServiceIndex)
        CREATE TABLE run_track_points (
            run_id TEXT NOT NULL REFERENCES runs(id), sequence INTEGER NOT NULL,
            observed_at REAL NOT NULL, latitude REAL NOT NULL, longitude REAL NOT NULL,
            PRIMARY KEY(run_id, sequence)
        );
        \(StopIdentityStore.schema)
        """
}
