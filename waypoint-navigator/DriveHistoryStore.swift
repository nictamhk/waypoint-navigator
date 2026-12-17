import Foundation
import NavigationCore

nonisolated struct DriveResumeContext: Codable, Sendable {
    let identity: DriveIdentity
    let stopIdentities: [UUID: Int64]
    let specialDraft: RouteViewModel.DriveSaveDraft?
}

nonisolated struct DriveResumeCheckpoint: Codable, Equatable, Sendable {
    let activeStopoverID: UUID?
    let lastStopoverSequence: Int
    let departureWarningRequested: Bool
    let skippedStopIDs: Set<UUID>
    let announcementsMuted: Bool
    let welcomeStarted: Bool
    let announcements: AnnouncementEngine.ResumeState
    let unobservedThrough: Double?
}

nonisolated struct InterruptedDrive: Sendable {
    static let lifetime: TimeInterval = 24 * 60 * 60
    let id: UUID
    let context: DriveResumeContext
    let snapshot: RouteSnapshot
    let number: String
    let progress: Double?
    let scheduleOffset: TimeInterval
    let nextHistoryVisit: Int
    let checkpoint: DriveResumeCheckpoint?
    let expiresAt: Date
    var lastSavedAt: Date { expiresAt.addingTimeInterval(-Self.lifetime) }
}

nonisolated struct DriveHistoryStore: Sendable {
    enum Outcome: String { case passed, skipped, unknown }

    struct Visit {
        let stop: StopPlan
        let outcome: Outcome
        var observedAt: Date? = nil
    }

    struct StopService {
        let visits: Int
        let averageDelay: TimeInterval?
        let lastServed: Date?
        let routeNumber: String?
        let routeName: String?
    }

    let database: RouteDatabase

    func service(at stopID: Int64) throws -> StopService {
        let db = try database.connection()
        let row = try db.query("""
            WITH service AS (
                SELECT v.run_id, v.sequence, v.actual_at, v.delay_s, run.route_id
                FROM run_visits v JOIN runs run ON run.id = v.run_id
                WHERE v.stop_identity_id = ? AND v.status = 'passed' AND v.actual_at IS NOT NULL AND run.mode = 'live'
            ), latest AS (
                SELECT * FROM service ORDER BY actual_at DESC, run_id DESC, sequence DESC LIMIT 1
            )
            SELECT stats.visits, stats.delay, latest.actual_at,
                   COALESCE(identity.number, r.number), COALESCE(identity.name, r.name)
            FROM (SELECT COUNT(*) AS visits, AVG(delay_s) AS delay FROM service) stats
            LEFT JOIN latest ON 1
            LEFT JOIN run_route_identity identity ON identity.run_id = latest.run_id
            LEFT JOIN routes r ON r.id = latest.route_id
            """, [.integer(stopID)]).first
        guard let row, let visits = row[0].int else {
            throw SQLiteDatabase.Failure("Could not read stop service history.")
        }
        return StopService(visits: Int(visits), averageDelay: row[1].double,
                           lastServed: row[2].double.map(Date.init(timeIntervalSince1970:)),
                           routeNumber: row[3].string, routeName: row[4].string)
    }

    @discardableResult
    func start(id: UUID, snapshot: RouteSnapshot, routeID: UUID?, patternKey: String?,
               number: String, name: String, color: SavedRouteColor?, at date: Date,
               assignsSpecialNumber: Bool = false, stopIdentities: [UUID: Int64] = [:],
               resumeContext: DriveResumeContext? = nil) throws -> String {
        let db = try database.connection()
        return try db.transaction {
            let number = assignsSpecialNumber ? try nextSpecialNumber(at: date, in: db) : number
            let route = try db.query("SELECT id FROM routes WHERE id = ?",
                                     [RouteDatabase.text(routeID?.uuidString)]).first?.first ?? .null
            let candidate = try db.query("""
                SELECT v.id FROM pattern_versions v JOIN patterns p ON p.id = v.pattern_id
                WHERE p.route_id = ? AND p.pattern_key = ? AND v.is_current = 1
                """, [route, RouteDatabase.text(patternKey)]).first?.first?.string
            var visits: [[SQLiteDatabase.Value]] = []
            if let candidate {
                visits = try db.query("""
                    SELECT editor_waypoint_id, visit_id, location_id, latitude, longitude, stop_identity_id
                    FROM pattern_stops WHERE version_id = ? ORDER BY stop_sequence
                    """, [.text(candidate)])
            }
            let matchesSavedPattern = visits.count == snapshot.waypoints.count &&
                zip(visits, snapshot.waypoints).allSatisfy { row, waypoint in
                    row[0].string == waypoint.id.uuidString && row[3].double == waypoint.coordinate.latitude &&
                        row[4].double == waypoint.coordinate.longitude
                }
            try database.insertPlan(snapshot, versionID: matchesSavedPattern ? candidate : nil, in: db)
            let run = SQLiteDatabase.Value.text(id.uuidString)
            try db.execute("""
                INSERT INTO runs (id, plan_id, route_id, started_at, mode) VALUES (?, ?, ?, ?, 'live')
                """, [run, .text(snapshot.id.uuidString), route, .real(date.timeIntervalSince1970)])
            let destination = snapshot.waypoints.last?.name.historyDisplayName
            try db.execute("""
                INSERT INTO run_route_identity (run_id, number, name, destination, red, green, blue, alpha)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, [run, .text(number), .text(name), RouteDatabase.text(destination),
                      RouteDatabase.real(color?.red), RouteDatabase.real(color?.green),
                      RouteDatabase.real(color?.blue), RouteDatabase.real(color?.alpha)])
            try db.executeMany("""
                INSERT INTO run_visits (run_id, sequence, visit_id, location_id, planned_arrival, planned_departure, stop_identity_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, snapshot.stops.map { stop in
                    let visit = matchesSavedPattern && visits.indices.contains(stop.index) ? visits[stop.index] : nil
                    let identity = stopIdentities[stop.waypointID].map(SQLiteDatabase.Value.integer) ?? visit?[5] ?? .null
                    return [run, .integer(Int64(stop.index)), visit?[1] ?? .text(stop.waypointID.uuidString),
                            visit?[2] ?? .null, .real(stop.baselineArrival.timeIntervalSince1970),
                            .real(stop.baselineDeparture.timeIntervalSince1970), identity]
                })
            if let resumeContext {
                try db.execute("INSERT INTO drive_resume (slot, run_id, updated_at, context) VALUES (1, ?, ?, ?)",
                               [run, .real(date.timeIntervalSince1970), .blob(try encode(resumeContext))])
            }
            return number
        }
    }

    private func nextSpecialNumber(at date: Date, in db: SQLiteDatabase) throws -> String {
        let cycle = try db.query("SELECT started_at, last_number FROM special_route_number_cycle WHERE slot = 1").first
        let now = date.timeIntervalSince1970
        let startedAt = cycle?[0].double ?? now
        let lastNumber = cycle?[1].int ?? 999
        let restarts = lastNumber == 999 || now - startedAt >= 30 * 86_400
        let number = restarts ? 1 : lastNumber + 1
        try db.execute("""
            INSERT INTO special_route_number_cycle (slot, started_at, last_number) VALUES (1, ?, ?)
            ON CONFLICT(slot) DO UPDATE SET started_at = excluded.started_at, last_number = excluded.last_number
            """, [.real(restarts ? now : startedAt), .integer(number)])
        return "S\(number)"
    }

    func record(id: UUID, visits: [Visit], scheduleOffset: TimeInterval,
                progress: Double, at date: Date, checkpoint: DriveResumeCheckpoint? = nil,
                savedAt: Date? = nil, arrivedAt: Date? = nil) throws {
        let db = try database.connection()
        let run = SQLiteDatabase.Value.text(id.uuidString)
        try db.transaction {
            try db.execute("""
                UPDATE runs SET schedule_offset_s = ?, last_progress_m = ?, last_confirmed_at = ?
                WHERE id = ? AND ended_at IS NULL
                """, [.real(scheduleOffset), .real(progress), .real(date.timeIntervalSince1970), run])
            try db.executeMany("""
                UPDATE run_visits SET status = ?, actual_at = ?, delay_s = ?
                WHERE run_id = ? AND sequence = ? AND status = 'pending'
                """, visits.map { visit in
                    let delay = visit.observedAt.map { $0.timeIntervalSince(visit.stop.baselineDeparture) - scheduleOffset }
                    return [.text(visit.outcome.rawValue), RouteDatabase.real(visit.observedAt?.timeIntervalSince1970),
                            RouteDatabase.real(delay), run, .integer(Int64(visit.stop.index))]
                })
            if let arrivedAt {
                try finish(run, reason: "destination_reached", at: arrivedAt, in: db)
            } else if let checkpoint, let savedAt {
                try updateCheckpoint(run, checkpoint, at: savedAt, in: db)
            }
        }
    }

    func checkpoint(id: UUID, state: DriveResumeCheckpoint, at date: Date) throws {
        try updateCheckpoint(.text(id.uuidString), state, at: date, in: database.connection())
    }

    func interruptedDrive(at date: Date) throws -> InterruptedDrive? {
        try interruptedDrive(at: date, in: database.connection())
    }

    func interruptedDrive(at date: Date, in db: SQLiteDatabase) throws -> InterruptedDrive? {
        return try db.transaction {
            guard let row = try db.query("""
                SELECT r.id, d.updated_at, p.snapshot, d.context, d.checkpoint, i.number,
                       r.last_progress_m, r.schedule_offset_s,
                       (SELECT count(*) FROM run_visits WHERE run_id = r.id AND status <> 'pending')
                FROM drive_resume d JOIN runs r ON r.id = d.run_id
                JOIN navigation_plans p ON p.id = r.plan_id
                JOIN run_route_identity i ON i.run_id = r.id
                WHERE d.slot = 1 AND r.ended_at IS NULL
                """).first,
                let id = row[0].string.flatMap(UUID.init(uuidString:)), let updated = row[1].double,
                let plan = row[2].data, let context = row[3].data, let number = row[5].string,
                let offset = row[7].double, let visits = row[8].int else { return nil }
            let lastSaved = Date(timeIntervalSince1970: updated)
            let expiry = lastSaved.addingTimeInterval(InterruptedDrive.lifetime)
            guard date < expiry else {
                try finish(.text(id.uuidString), reason: "resume_expired", at: lastSaved, in: db)
                return nil
            }
            let decoder = PropertyListDecoder()
            return try InterruptedDrive(id: id, context: decoder.decode(DriveResumeContext.self, from: context),
                snapshot: decoder.decode(RouteSnapshot.self, from: plan), number: number, progress: row[6].double,
                scheduleOffset: offset, nextHistoryVisit: Int(visits),
                checkpoint: row[4].data.map { try decoder.decode(DriveResumeCheckpoint.self, from: $0) },
                expiresAt: expiry)
        }
    }

    func finish(id: UUID, reason: String, at date: Date) throws {
        let db = try database.connection()
        try db.transaction {
            try finish(.text(id.uuidString), reason: reason, at: date, in: db)
        }
    }

    private func finish(_ run: SQLiteDatabase.Value, reason: String, at date: Date, in db: SQLiteDatabase) throws {
        try db.execute("UPDATE runs SET ended_at = ?, end_reason = ? WHERE id = ? AND ended_at IS NULL",
                       [.real(date.timeIntervalSince1970), .text(reason), run])
        try db.execute("UPDATE run_visits SET status = 'not_reached' WHERE run_id = ? AND status = 'pending'", [run])
        try db.execute("DELETE FROM drive_resume WHERE run_id = ?", [run])
    }

    private func updateCheckpoint(_ run: SQLiteDatabase.Value, _ state: DriveResumeCheckpoint,
                                  at date: Date, in db: SQLiteDatabase) throws {
        try db.execute("UPDATE drive_resume SET updated_at = ?, checkpoint = ? WHERE run_id = ?",
                       [.real(date.timeIntervalSince1970), .blob(try encode(state)), run])
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }
}
