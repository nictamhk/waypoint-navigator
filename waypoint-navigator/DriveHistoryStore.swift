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

    func start(id: UUID, snapshot: RouteSnapshot, routeID: UUID?, patternKey: String?,
               number: String, name: String, color: SavedRouteColor?, at date: Date) throws {
        let db = try database.connection()
        try db.transaction {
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
        }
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
