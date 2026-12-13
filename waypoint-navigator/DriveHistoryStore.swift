import Foundation
import NavigationCore

struct DriveHistoryStore {
    enum Outcome: String { case passed, skipped, unknown }

    struct Visit {
        let stop: StopPlan
        let outcome: Outcome
        var observedAt: Date? = nil
    }

    let database: RouteDatabase

    @discardableResult
    func start(id: UUID, snapshot: RouteSnapshot, routeID: UUID?, patternKey: String?,
               number: String, name: String, color: SavedRouteColor?, at date: Date,
               assignsSpecialNumber: Bool = false) throws -> String {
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
                    SELECT editor_waypoint_id, visit_id, location_id, latitude, longitude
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
                INSERT INTO run_visits (run_id, sequence, visit_id, location_id, planned_arrival, planned_departure)
                VALUES (?, ?, ?, ?, ?, ?)
                """, snapshot.stops.map { stop in
                    let visit = matchesSavedPattern && visits.indices.contains(stop.index) ? visits[stop.index] : nil
                    return [run, .integer(Int64(stop.index)), visit?[1] ?? .text(stop.waypointID.uuidString),
                            visit?[2] ?? .null, .real(stop.baselineArrival.timeIntervalSince1970),
                            .real(stop.baselineDeparture.timeIntervalSince1970)]
                })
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
                progress: Double, at date: Date) throws {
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
        }
    }

    func finish(id: UUID, reason: String, at date: Date) throws {
        let db = try database.connection()
        let run = SQLiteDatabase.Value.text(id.uuidString)
        try db.transaction {
            try db.execute("UPDATE runs SET ended_at = ?, end_reason = ? WHERE id = ? AND ended_at IS NULL",
                           [.real(date.timeIntervalSince1970), .text(reason), run])
            try db.execute("UPDATE run_visits SET status = 'not_reached' WHERE run_id = ? AND status = 'pending'", [run])
        }
    }
}
