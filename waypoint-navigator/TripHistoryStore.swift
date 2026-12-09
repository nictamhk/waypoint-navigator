import Foundation
import NavigationCore

struct TripHistoryRoute: Identifiable {
    let id: UUID
    let number: String
    let name: String

    init(id: UUID, number: String, name: String) {
        self.id = id
        self.number = number
        self.name = name
    }

    init(_ route: SavedRoute) {
        self.init(id: route.id, number: route.routeNumber, name: route.name)
    }

    var label: String { [number, name].filter { !$0.isEmpty }.joined(separator: " · ") }
}

struct TripHistoryRequest: Identifiable {
    let id = UUID()
    let route: TripHistoryRoute?
}

enum TripHistoryStatus: String, CaseIterable, Identifiable {
    case completed = "Completed"
    case endedEarly = "Ended early"
    case interrupted = "Interrupted"
    case inProgress = "In progress"
    case endNotRecorded = "End not recorded"

    var id: Self { self }

    init(endedAt: Date?, reason: String?, isActive: Bool) {
        if endedAt == nil {
            self = isActive ? .inProgress : .endNotRecorded
        } else {
            switch reason {
            case "destination_reached": self = .completed
            case "manual_end": self = .endedEarly
            default: self = .interrupted
            }
        }
    }
}

struct TripHistorySummary: Identifiable {
    let id: UUID
    let number: String
    let name: String
    let destination: String?
    let color: SavedRouteColor
    let startedAt: Date
    let endedAt: Date?
    let lastConfirmedAt: Date?
    let reason: String?
    let scheduleOffset: TimeInterval

    func status(activeTripID: UUID?) -> TripHistoryStatus {
        TripHistoryStatus(endedAt: endedAt, reason: reason, isActive: id == activeTripID)
    }
}

struct TripHistoryDetail {
    struct Visit: Identifiable {
        let id: Int
        let name: String?
        let plannedArrival: Date
        let plannedDeparture: Date
        let observedAt: Date?
        let delay: TimeInterval?
        let status: String

        var plannedDwell: TimeInterval { plannedDeparture.timeIntervalSince(plannedArrival) }
    }

    let summary: TripHistorySummary
    let waypoints: [Waypoint]
    let visits: [Visit]

    var plannedDuration: TimeInterval? {
        guard waypoints.count >= 2, let first = visits.first, let last = visits.last,
              first.id == 0, last.id == waypoints.count - 1 else { return nil }
        let duration = last.plannedDeparture.timeIntervalSince(first.plannedArrival)
        return duration.isFinite && duration >= 0 ? duration : nil
    }

    var plannedStopoverDuration: TimeInterval {
        visits.reduce(0) { $0 + max(0, $1.plannedDwell) }
    }
}

enum TripWaypointTiming: String, CaseIterable {
    case onTime = "On time"
    case early = "Early"
    case late = "Late"
    case skipped = "Skipped"
    case unconfirmed = "No timing"

    init(visit: TripHistoryDetail.Visit?) {
        switch visit?.status {
        case "skipped":
            self = .skipped
        case "passed":
            guard let visit, visit.observedAt != nil, let delay = visit.delay, delay.isFinite else {
                self = .unconfirmed
                return
            }
            if delay <= -30 { self = .early }
            else if delay >= 30 { self = .late }
            else { self = .onTime }
        default:
            self = .unconfirmed
        }
    }
}

struct RouteTravelStatistics {
    let count: Int
    let lastTravelledAt: Date
}

extension LocalizedText {
    var historyDisplayName: String? {
        resolved(preferring: Locale.preferredLanguages + ["default", "en", "fr"])
            ?? values.sorted(by: { $0.key < $1.key }).first?.value
    }
}

struct TripHistoryStore {
    static let local = Self(database: .local)
    static let pageSize = 40

    let database: RouteDatabase

    func delete(id: UUID, activeTripID: UUID?) throws {
        guard id != activeTripID else {
            throw SQLiteDatabase.Failure("End this drive before deleting it from history.")
        }
        let db = try database.connection()
        let key = [SQLiteDatabase.Value.text(id.uuidString)]
        try db.transaction {
            guard let planID = try db.query("SELECT plan_id FROM runs WHERE id = ? AND mode = 'live'", key).first?.first
            else { return }
            try db.execute("DELETE FROM run_visits WHERE run_id = ?", key)
            try db.execute("DELETE FROM run_track_points WHERE run_id = ?", key)
            try db.execute("DELETE FROM run_route_identity WHERE run_id = ?", key)
            try db.execute("DELETE FROM runs WHERE id = ?", key)
            try db.execute("""
                DELETE FROM navigation_plans WHERE id = ?1
                  AND NOT EXISTS (SELECT 1 FROM runs WHERE plan_id = ?1)
                  AND NOT EXISTS (SELECT 1 FROM latest_navigation_plan WHERE plan_id = ?1)
                """, [planID])
        }
    }

    func routes() throws -> [TripHistoryRoute] {
        let rows = try database.connection().query("""
            SELECT r.id, r.number, r.name FROM routes r
            WHERE EXISTS (SELECT 1 FROM runs WHERE route_id = r.id AND mode = 'live')
            """)
        return try rows.map { row in
            guard let id = row[0].string.flatMap(UUID.init(uuidString:)),
                  let number = row[1].string, let name = row[2].string else { throw Self.invalidRecord }
            return TripHistoryRoute(id: id, number: number, name: name)
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func trips(routeID: UUID?, since: Date?, status: TripHistoryStatus?, activeTripID: UUID?,
               after trip: TripHistorySummary?) throws -> [TripHistorySummary] {
        var conditions = ["d.mode = 'live'"]
        var values: [SQLiteDatabase.Value] = []
        if let routeID {
            conditions.append("d.route_id = ?")
            values.append(.text(routeID.uuidString))
        }
        if let since {
            conditions.append("d.started_at >= ?")
            values.append(.real(since.timeIntervalSince1970))
        }
        switch status {
        case .completed: conditions.append("d.ended_at IS NOT NULL AND d.end_reason = 'destination_reached'")
        case .endedEarly: conditions.append("d.ended_at IS NOT NULL AND d.end_reason = 'manual_end'")
        case .interrupted:
            conditions.append("d.ended_at IS NOT NULL AND COALESCE(d.end_reason, '') NOT IN ('destination_reached', 'manual_end')")
        case .inProgress:
            guard let activeTripID else { return [] }
            conditions.append("d.ended_at IS NULL AND d.id = ?")
            values.append(.text(activeTripID.uuidString))
        case .endNotRecorded:
            conditions.append("d.ended_at IS NULL AND d.id IS NOT ?")
            values.append(RouteDatabase.text(activeTripID?.uuidString))
        case nil: break
        }
        if let trip {
            conditions.append("(d.started_at, d.id) < (?, ?)")
            values += [.real(trip.startedAt.timeIntervalSince1970), .text(trip.id.uuidString)]
        }
        let sql = """
            \(Self.summaryQuery) WHERE \(conditions.joined(separator: " AND "))
            ORDER BY d.started_at DESC, d.id DESC LIMIT \(Self.pageSize + 1)
            """
        return try database.connection().query(sql, values).map(summary)
    }

    func detail(id: UUID) throws -> TripHistoryDetail {
        let db = try database.connection()
        let key = [SQLiteDatabase.Value.text(id.uuidString)]
        return try db.transaction(writing: false) {
            guard let row = try db.query(Self.summaryQuery + " WHERE d.id = ? AND d.mode = 'live'", key).first,
                  let data = try db.query("""
                      SELECT p.snapshot FROM runs d JOIN navigation_plans p ON p.id = d.plan_id WHERE d.id = ?
                      """, key).first?.first?.data else { throw Self.invalidRecord }
            let trip = try summary(row)
            let waypoints = try PropertyListDecoder().decode(SavedWaypoints.self, from: data).waypoints
            let visits = try db.query("""
                SELECT sequence, planned_arrival, planned_departure, actual_at, delay_s, status
                FROM run_visits WHERE run_id = ? ORDER BY sequence
                """, key).map { row in
                    guard let index = row[0].int, let arrival = row[1].double, let departure = row[2].double,
                          let status = row[5].string else { throw Self.invalidRecord }
                    let name = waypoints.indices.contains(Int(index)) ? waypoints[Int(index)].name.historyDisplayName : nil
                    return TripHistoryDetail.Visit(id: Int(index), name: name,
                                                   plannedArrival: Date(timeIntervalSince1970: arrival),
                                                   plannedDeparture: Date(timeIntervalSince1970: departure),
                                                   observedAt: row[3].double.map(Date.init(timeIntervalSince1970:)),
                                                   delay: row[4].double, status: status)
                }
            return TripHistoryDetail(summary: trip, waypoints: waypoints, visits: visits)
        }
    }

    func plannedRoute(id: UUID) throws -> [GeoCoordinate] {
        let db = try database.connection()
        guard let data = try db.query("""
            SELECT p.snapshot FROM runs d JOIN navigation_plans p ON p.id = d.plan_id WHERE d.id = ?
            """, [.text(id.uuidString)]).first?.first?.data else { throw Self.invalidRecord }
        return try PropertyListDecoder().decode(SavedGeometry.self, from: data).geometry.vertices
    }

    // Decode only what the timeline or the map needs from the saved snapshot.
    private struct SavedWaypoints: Decodable { let waypoints: [Waypoint] }
    private struct SavedGeometry: Decodable { let geometry: RouteGeometry }

    func routeStatistics() throws -> [UUID: RouteTravelStatistics] {
        let rows = try database.connection().query("""
            SELECT route_id, COUNT(*), MAX(started_at) FROM runs
            WHERE route_id IS NOT NULL AND mode = 'live'
              AND (last_confirmed_at IS NOT NULL OR end_reason = 'destination_reached')
            GROUP BY route_id
            """)
        var result: [UUID: RouteTravelStatistics] = [:]
        for row in rows {
            guard let id = row[0].string.flatMap(UUID.init(uuidString:)),
                  let count = row[1].int, let last = row[2].double else { throw Self.invalidRecord }
            result[id] = RouteTravelStatistics(count: Int(count), lastTravelledAt: Date(timeIntervalSince1970: last))
        }
        return result
    }

    private func summary(_ row: [SQLiteDatabase.Value]) throws -> TripHistorySummary {
        guard let id = row[0].string.flatMap(UUID.init(uuidString:)), let start = row[8].double else {
            throw Self.invalidRecord
        }
        var color = SavedRouteColor.blue
        if let red = row[4].double, let green = row[5].double, let blue = row[6].double, let alpha = row[7].double {
            color = SavedRouteColor(red: red, green: green, blue: blue, alpha: alpha)
        }
        return TripHistorySummary(id: id, number: row[1].string ?? "", name: row[2].string ?? "",
                                  destination: row[3].string, color: color, startedAt: Date(timeIntervalSince1970: start),
                                  endedAt: row[9].double.map(Date.init(timeIntervalSince1970:)),
                                  lastConfirmedAt: row[10].double.map(Date.init(timeIntervalSince1970:)),
                                  reason: row[11].string, scheduleOffset: row[12].double ?? 0)
    }

    private static let invalidRecord = SQLiteDatabase.Failure("A trip contains invalid history records.")

    private static let summaryQuery = """
        SELECT d.id, COALESCE(i.number, r.number), COALESCE(i.name, r.name), COALESCE(i.destination, v.headsign),
               COALESCE(i.red, r.legacy_red, f.red), COALESCE(i.green, r.legacy_green, f.green),
               COALESCE(i.blue, r.legacy_blue, f.blue), COALESCE(i.alpha, r.legacy_alpha, f.alpha),
               d.started_at, d.ended_at, d.last_confirmed_at, d.end_reason, d.schedule_offset_s
        FROM runs d LEFT JOIN run_route_identity i ON i.run_id = d.id
        LEFT JOIN routes r ON r.id = d.route_id LEFT JOIN route_families f ON f.id = r.family_id
        LEFT JOIN navigation_plans p ON p.id = d.plan_id LEFT JOIN pattern_versions v ON v.id = p.version_id
        """
}
