import Foundation
import NavigationCore

struct TripHistoryRoute: Identifiable {
    let id: UUID
    let number: String
    let name: String
    let color: SavedRouteColor

    init(id: UUID, number: String, name: String, color: SavedRouteColor) {
        self.id = id
        self.number = number
        self.name = name
        self.color = color
    }

    init(_ route: SavedRoute) {
        self.init(id: route.id, number: route.routeNumber, name: route.name, color: route.color)
    }

    var label: String { [number, name].filter { !$0.isEmpty }.joined(separator: " · ") }
}

struct TripHistoryRequest: Identifiable {
    enum Destination {
        case route(TripHistoryRoute)
        case trip(UUID)
    }

    let id = UUID()
    let destination: Destination
}

enum TripHistoryStatus: String, CaseIterable, Identifiable {
    case completed = "Completed"
    case endedEarly = "Ended early"
    case interrupted = "Interrupted"
    case inProgress = "In progress"
    case endNotRecorded = "End not recorded"

    var id: Self { self }
    var localizedTitle: String { String(localized: String.LocalizationValue(rawValue)) }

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
    let lastStopDelay: TimeInterval?
    let onTimePerformance: Double?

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

    var recordedStopCount: Int {
        visits.count { $0.status == "passed" && $0.observedAt != nil }
    }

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

    var localizedTitle: String { String(localized: String.LocalizationValue(rawValue)) }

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

struct JournalOnTimeWindow: Equatable {
    static let standard = Self(earlyMinutes: 1, lateMinutes: 5)

    let earlyMinutes: Int
    let lateMinutes: Int
}

struct JournalMetrics {
    enum PerformanceBand: Equatable {
        case low, moderate, good, excellent
    }

    let plannedDistance: Double
    let elapsedDuration: TimeInterval
    let timedStops: Int
    let onTimeStops: Int
    let accumulatedDelay: TimeInterval?

    var onTimePerformance: Double? {
        timedStops > 0 ? Double(onTimeStops) / Double(timedStops) : nil
    }

    var performanceBand: PerformanceBand? {
        guard let performance = onTimePerformance else { return nil }
        if performance < 0.34 { return .low }
        if performance < 0.67 { return .moderate }
        return performance <= 0.90 ? .good : .excellent
    }
}

extension LocalizedText {
    nonisolated var historyDisplayName: String? {
        resolved(preferring: Locale.preferredLanguages + ["default", "en", "fr"])
            ?? values.sorted(by: { $0.key < $1.key }).first?.value
    }
}

struct TripHistoryStore {
    static let local = Self(database: .local)
    static let pageSize = 40

    let database: RouteDatabase

    struct DriverBadgeMetrics {
        struct Line: Identifiable {
            let number: String
            let color: SavedRouteColor
            var id: String { number.lowercased() }
        }

        let duration: TimeInterval
        let lines: Int64
        let stops: Int64
        let frequentLines: [Line]
    }

    func driverBadgeMetrics() throws -> DriverBadgeMetrics {
        let rows = try database.connection().query("""
            WITH drives AS (
                SELECT d.id, d.started_at, COALESCE(d.ended_at, d.last_confirmed_at) AS recorded_until,
                       COALESCE(NULLIF(TRIM(i.number), ''), NULLIF(TRIM(r.number), '')) AS line,
                       COALESCE(i.red, r.legacy_red, f.red) AS red,
                       COALESCE(i.green, r.legacy_green, f.green) AS green,
                       COALESCE(i.blue, r.legacy_blue, f.blue) AS blue,
                       COALESCE(i.alpha, r.legacy_alpha, f.alpha) AS alpha
                FROM runs d
                LEFT JOIN run_route_identity i ON i.run_id = d.id
                LEFT JOIN routes r ON r.id = d.route_id
                LEFT JOIN route_families f ON f.id = r.family_id
                WHERE d.mode = 'live'
                  AND (d.last_confirmed_at IS NOT NULL OR d.end_reason = 'destination_reached')
            ), totals AS (
                SELECT TOTAL(CASE WHEN recorded_until >= started_at THEN recorded_until - started_at END) AS duration,
                       COUNT(DISTINCT line COLLATE NOCASE) AS lines,
                       (SELECT COUNT(DISTINCT COALESCE('stop:' || v.stop_identity_id,
                                                      'location:' || v.location_id, 'visit:' || v.visit_id))
                        FROM run_visits v JOIN runs run ON run.id = v.run_id
                        WHERE run.mode = 'live' AND v.status = 'passed' AND v.actual_at IS NOT NULL) AS stops
                FROM drives
            ), ranked AS (
                SELECT line, red, green, blue, alpha,
                       COUNT(*) OVER (PARTITION BY line COLLATE NOCASE) AS trips,
                       ROW_NUMBER() OVER (PARTITION BY line COLLATE NOCASE ORDER BY started_at DESC, id) AS recency
                FROM drives WHERE line IS NOT NULL
            ), sample AS (
                SELECT line, red, green, blue, alpha, trips FROM ranked WHERE recency = 1
                ORDER BY trips DESC, line COLLATE NOCASE LIMIT 5
            )
            SELECT t.duration, t.lines, t.stops, s.line, s.red, s.green, s.blue, s.alpha
            FROM totals t LEFT JOIN sample s ON 1
            ORDER BY s.trips DESC, s.line COLLATE NOCASE
            """)
        guard let row = rows.first, let duration = row[0].double, let lines = row[1].int, let stops = row[2].int
        else { throw Self.invalidRecord }
        let frequentLines = rows.compactMap { row in
            row[3].string.map { DriverBadgeMetrics.Line(number: $0, color: RouteDatabase.color(row, at: 4) ?? .blue) }
        }
        return DriverBadgeMetrics(duration: duration, lines: lines, stops: stops, frequentLines: frequentLines)
    }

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
            SELECT r.id, r.number, r.name, COALESCE(r.legacy_red, f.red), COALESCE(r.legacy_green, f.green),
                   COALESCE(r.legacy_blue, f.blue), COALESCE(r.legacy_alpha, f.alpha)
            FROM routes r JOIN route_families f ON f.id = r.family_id
            WHERE EXISTS (SELECT 1 FROM runs WHERE route_id = r.id AND mode = 'live')
            """)
        return try rows.map { row in
            guard let id = row[0].string.flatMap(UUID.init(uuidString:)),
                  let number = row[1].string, let name = row[2].string else { throw Self.invalidRecord }
            return TripHistoryRoute(id: id, number: number, name: name,
                                    color: RouteDatabase.color(row, at: 3) ?? .blue)
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func trips(routeID: UUID?, since: Date?, until: Date? = nil, status: TripHistoryStatus?, activeTripID: UUID?,
               after trip: TripHistorySummary?, onTimeWindow: JournalOnTimeWindow = .standard) throws -> [TripHistorySummary] {
        var (conditions, values) = runFilter(routeID: routeID, since: since, until: until, status: status, activeTripID: activeTripID)
        if let trip {
            conditions.append("(d.started_at, d.id) < (?, ?)")
            values += [.real(trip.startedAt.timeIntervalSince1970), .text(trip.id.uuidString)]
        }
        // Apply timing eligibility before pagination so hidden trips do not consume slots.
        conditions.append("""
            EXISTS (SELECT 1 FROM run_visits v WHERE v.run_id = d.id AND \(Self.timedVisitCondition))
            """)
        values.append(.real(.greatestFiniteMagnitude))
        let sql = """
            WITH selected_runs AS (
                SELECT d.* FROM runs d WHERE \(conditions.joined(separator: " AND "))
                ORDER BY d.started_at DESC, d.id DESC LIMIT \(Self.pageSize + 1)
            ), \(Self.runTimingQuery)
            \(Self.summaryQuery) ORDER BY d.started_at DESC, d.id DESC
            """
        return try database.connection().query(sql, values + Self.runTimingParameters(onTimeWindow)).map(summary)
    }

    func latestRecordedDrive(activeTripID: UUID?) throws -> TripHistorySummary? {
        let row = try database.connection().query("""
            WITH selected_runs AS (
                SELECT d.* FROM runs d
                WHERE d.mode = 'live'
                  AND (d.ended_at IS NOT NULL OR (d.last_confirmed_at IS NOT NULL AND d.id IS NOT ?))
                  AND \(Self.twoRecordedStopsCondition)
                ORDER BY COALESCE(d.ended_at, d.last_confirmed_at) DESC, d.started_at DESC, d.id DESC LIMIT 1
            ), \(Self.runTimingQuery)
            \(Self.summaryQuery)
            """, [RouteDatabase.text(activeTripID?.uuidString)] + Self.runTimingParameters(.standard)).first
        return try row.map(summary)
    }

    func hasFinishedTripWithRecordedStops(id: UUID) throws -> Bool {
        try database.connection().query("""
            SELECT 1 FROM runs d
            WHERE d.id = ? AND d.mode = 'live' AND d.ended_at IS NOT NULL
              AND \(Self.twoRecordedStopsCondition)
            """, [.text(id.uuidString)]).first != nil
    }

    private static let twoRecordedStopsCondition = """
        EXISTS (
            SELECT 1 FROM run_visits v
            WHERE v.run_id = d.id AND v.status = 'passed' AND v.actual_at IS NOT NULL
            LIMIT 1 OFFSET 1
        )
        """

    func journalMetrics(routeID: UUID?, since: Date?, until: Date? = nil,
                        status: TripHistoryStatus?, activeTripID: UUID?,
                        onTimeWindow: JournalOnTimeWindow = .standard) throws -> JournalMetrics {
        let (conditions, values) = runFilter(routeID: routeID, since: since, until: until, status: status, activeTripID: activeTripID)
        let row = try database.connection().query("""
            WITH selected_runs AS (
                SELECT d.id, d.plan_id, d.started_at, d.ended_at FROM runs d
                WHERE \(conditions.joined(separator: " AND "))
            ), \(Self.runTimingQuery), trip_totals AS (
                SELECT TOTAL(p.planned_distance_m) AS distance,
                       TOTAL(CASE WHEN d.ended_at >= d.started_at THEN d.ended_at - d.started_at END) AS elapsed
                FROM selected_runs d JOIN navigation_plans p ON p.id = d.plan_id
            ), stop_totals AS (
                SELECT COALESCE(SUM(timed_stops), 0) AS timed, COALESCE(SUM(on_time_stops), 0) AS on_time,
                       SUM(last_stop_delay) AS delay
                FROM run_timing
            )
            SELECT distance, elapsed, timed, on_time, delay FROM trip_totals CROSS JOIN stop_totals
            """, values + Self.runTimingParameters(onTimeWindow)).first
        guard let row, let distance = row[0].double, let elapsed = row[1].double,
              let timed = row[2].int, let onTime = row[3].int else { throw Self.invalidRecord }
        return JournalMetrics(plannedDistance: distance, elapsedDuration: elapsed,
                              timedStops: Int(timed), onTimeStops: Int(onTime), accumulatedDelay: row[4].double)
    }

    private func runFilter(routeID: UUID?, since: Date?, until: Date?, status: TripHistoryStatus?, activeTripID: UUID?)
        -> ([String], [SQLiteDatabase.Value]) {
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
        if let until {
            conditions.append("d.started_at < ?")
            values.append(.real(until.timeIntervalSince1970))
        }
        switch status {
        case .completed: conditions.append("d.ended_at IS NOT NULL AND d.end_reason = 'destination_reached'")
        case .endedEarly: conditions.append("d.ended_at IS NOT NULL AND d.end_reason = 'manual_end'")
        case .interrupted:
            conditions.append("d.ended_at IS NOT NULL AND COALESCE(d.end_reason, '') NOT IN ('destination_reached', 'manual_end')")
        case .inProgress:
            guard let activeTripID else { return (["0"], []) }
            conditions.append("d.ended_at IS NULL AND d.id = ?")
            values.append(.text(activeTripID.uuidString))
        case .endNotRecorded:
            conditions.append("d.ended_at IS NULL AND d.id IS NOT ?")
            values.append(RouteDatabase.text(activeTripID?.uuidString))
        case nil: break
        }
        return (conditions, values)
    }

    func detail(id: UUID, onTimeWindow: JournalOnTimeWindow = .standard) throws -> TripHistoryDetail {
        let db = try database.connection()
        let key = [SQLiteDatabase.Value.text(id.uuidString)]
        return try db.transaction(writing: false) {
            guard let row = try db.query("""
                      WITH selected_runs AS (SELECT * FROM runs WHERE id = ? AND mode = 'live'),
                           \(Self.runTimingQuery)
                      \(Self.summaryQuery)
                      """, key + Self.runTimingParameters(onTimeWindow)).first,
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
        let color = RouteDatabase.color(row, at: 4) ?? .blue
        return TripHistorySummary(id: id, number: row[1].string ?? "", name: row[2].string ?? "",
                                  destination: row[3].string, color: color, startedAt: Date(timeIntervalSince1970: start),
                                  endedAt: row[9].double.map(Date.init(timeIntervalSince1970:)),
                                  lastConfirmedAt: row[10].double.map(Date.init(timeIntervalSince1970:)),
                                  reason: row[11].string, scheduleOffset: row[12].double ?? 0,
                                  lastStopDelay: row[13].double, onTimePerformance: row[14].double)
    }

    private static let invalidRecord = SQLiteDatabase.Failure("A trip contains invalid history records.")

    private static let timedVisitCondition = "v.status = 'passed' AND v.actual_at IS NOT NULL AND ABS(v.delay_s) <= ?"

    private static func runTimingParameters(_ window: JournalOnTimeWindow) -> [SQLiteDatabase.Value] {
        [.real(.greatestFiniteMagnitude), .real(-60 * Double(max(0, window.earlyMinutes))),
         .real(60 * Double(max(0, window.lateMinutes)))]
    }

    private static let runTimingQuery = """
        timed_visits AS (
            SELECT v.run_id, v.delay_s, ROW_NUMBER() OVER (PARTITION BY v.run_id ORDER BY v.sequence DESC) AS stop_rank
            FROM selected_runs d JOIN run_visits v ON v.run_id = d.id
            WHERE \(timedVisitCondition)
        ), run_timing AS (
            SELECT run_id, COUNT(*) AS timed_stops, COUNT(CASE WHEN delay_s BETWEEN ? AND ? THEN 1 END) AS on_time_stops,
                   MAX(CASE WHEN stop_rank = 1 THEN delay_s END) AS last_stop_delay
            FROM timed_visits GROUP BY run_id
        )
        """

    private static let summaryQuery = """
        SELECT d.id, COALESCE(i.number, r.number), COALESCE(i.name, r.name), COALESCE(i.destination, v.headsign),
               COALESCE(i.red, r.legacy_red, f.red), COALESCE(i.green, r.legacy_green, f.green),
               COALESCE(i.blue, r.legacy_blue, f.blue), COALESCE(i.alpha, r.legacy_alpha, f.alpha),
               d.started_at, d.ended_at, d.last_confirmed_at, d.end_reason, d.schedule_offset_s,
               t.last_stop_delay, 1.0 * t.on_time_stops / t.timed_stops
        FROM selected_runs d LEFT JOIN run_route_identity i ON i.run_id = d.id
        LEFT JOIN routes r ON r.id = d.route_id LEFT JOIN route_families f ON f.id = r.family_id
        LEFT JOIN navigation_plans p ON p.id = d.plan_id LEFT JOIN pattern_versions v ON v.id = p.version_id
        LEFT JOIN run_timing t ON t.run_id = d.id
        """
}
