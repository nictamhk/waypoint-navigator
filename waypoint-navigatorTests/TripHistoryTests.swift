import Foundation
import MapKit
import NavigationCore
import Testing
@testable import waypoint_navigator

@MainActor
struct TripHistoryTests {
    @Test func filtersTripsByRouteAndOutcomeAndKeepsHistoricalNames() throws {
        try withDatabase { database in
            let color = SavedRouteColor(red: 0.6, green: 0.15, blue: 0.2, alpha: 1)
            var route = try database.save(SavedRoute(routeNumber: "19", name: "Rideau", color: color,
                                                       waypoints: [], polyline: []))
            let variant = try database.save(SavedRoute(routeNumber: "19A", name: "Carlingwood", color: .blue,
                                                         waypoints: [], polyline: []))
            let start = Date(timeIntervalSince1970: 1_000)
            let waypoint = Waypoint(coordinate: GeoCoordinate(latitude: 45, longitude: -75),
                                    name: LocalizedText("Original stop", language: "en"), source: .origin)
            let stop = StopPlan(waypointID: waypoint.id, index: 0, chainage: 0, baselineOffset: 0,
                                baselineArrival: start, baselineDeparture: start.addingTimeInterval(900))
            let plan = RouteSnapshot(plannedDeparture: start, waypoints: [waypoint], legs: [],
                                     geometry: RouteGeometry(vertices: [waypoint.coordinate], legEndVertexIndices: []),
                                     stops: [stop], warnings: [])
            let first = UUID(), second = UUID(), interrupted = UUID(), active = UUID()
            let writer = DriveHistoryStore(database: database)
            let reader = TripHistoryStore(database: database)
            #expect(try reader.latestCompletedTrip() == nil)
            for (id, line, offset) in [(first, route, 0), (second, variant, 10),
                                        (interrupted, route, 20), (active, route, 30)] {
                try writer.start(id: id, snapshot: plan, routeID: line.id, patternKey: nil,
                                 number: line.routeNumber, name: line.name, color: line.color,
                                 at: start.addingTimeInterval(Double(offset)))
            }
            let passage = start.addingTimeInterval(970)
            for id in [first, second, interrupted, active] {
                try writer.record(id: id, visits: [.init(stop: stop, outcome: .passed, observedAt: passage)],
                                  scheduleOffset: 10, progress: 10, at: passage)
            }
            try writer.finish(id: first, reason: "destination_reached", at: passage)
            try writer.finish(id: second, reason: "manual_end", at: passage)

            route.routeNumber = "119"
            route.name = "New name"
            _ = try database.save(route)
            try database.archive(route.id)

            #expect(try reader.routes().first(where: { $0.id == route.id })?.color == color)
            let ids = try reader.trips(routeID: route.id, since: nil, status: nil, activeTripID: active, after: nil).map(\.id)
            #expect(ids == [active, interrupted, first])
            let withNoEnd = try reader.trips(routeID: nil, since: start.addingTimeInterval(15), status: .endNotRecorded,
                                              activeTripID: active, after: nil).map(\.id)
            #expect(withNoEnd == [interrupted])
            #expect(try reader.trips(routeID: variant.id, since: nil, status: .endedEarly,
                                    activeTripID: active, after: nil).map(\.id) == [second])
            let detail = try reader.detail(id: first)
            #expect(detail.summary.number == "19")
            #expect(detail.summary.name == "Rideau")
            #expect(detail.summary.status(activeTripID: active) == .completed)
            #expect(detail.visits.first?.name == "Original stop")
            #expect(detail.visits.first?.delay == 60)
            #expect(detail.summary.lastStopDelay == 60)
            #expect(detail.summary.onTimePerformance == 1)
            #expect(try reader.plannedRoute(id: first) == [waypoint.coordinate])
            let stats = try reader.routeStatistics()
            #expect(stats[route.id]?.count == 3)
            #expect(stats[route.id]?.lastTravelledAt == start.addingTimeInterval(30))
            #expect(stats[variant.id]?.count == 1)

            let lastDrive = try reader.latestCompletedTrip()
            #expect(lastDrive?.id == first)
            #expect(lastDrive?.endedAt == passage)
            #expect(lastDrive?.destination == "Original stop")
            #expect(lastDrive?.lastStopDelay == 60)

            let laterCompletion = UUID()
            try writer.start(id: laterCompletion, snapshot: plan, routeID: variant.id, patternKey: nil,
                             number: variant.routeNumber, name: variant.name, color: variant.color,
                             at: start.addingTimeInterval(-10))
            try writer.finish(id: laterCompletion, reason: "destination_reached", at: passage.addingTimeInterval(60))
            #expect(try reader.latestCompletedTrip()?.id == laterCompletion)
        }
    }

    @Test func upgradesVersionTwoHistoryAndKeepsEarlierTripsReadable() throws {
        try withDatabase { database in
            let route = try database.save(SavedRoute(routeNumber: "4", name: "Downtown", color: .blue,
                                                       waypoints: [], polyline: []))
            let db = try database.connection()
            let id = UUID()
            let date = Date(timeIntervalSince1970: 100)
            let origin = GeoCoordinate(latitude: 45, longitude: -75)
            let geometry = RouteGeometry(vertices: [origin, origin.offset(eastMeters: 0, northMeters: 800)],
                                         legEndVertexIndices: [1])
            let plan = RouteSnapshot(plannedDeparture: date, waypoints: [], legs: [],
                                     geometry: geometry, stops: [], warnings: [])
            try database.insertPlan(plan, in: db)
            try db.execute("""
                INSERT INTO runs (id, plan_id, route_id, started_at, ended_at, end_reason, mode)
                VALUES (?, ?, ?, 100, 160, 'destination_reached', 'live')
                """, [.text(id.uuidString), .text(plan.id.uuidString), .text(route.id.uuidString)])
            try db.script("""
                DROP TABLE run_route_identity;
                DROP TABLE special_route_number_cycle;
                DROP TABLE branch_names;
                DROP INDEX runs_history_order;
                ALTER TABLE pattern_stops DROP COLUMN is_selected;
                ALTER TABLE pattern_versions DROP COLUMN automatic_stop_mode;
                ALTER TABLE pattern_versions DROP COLUMN stop_interval_m;
                ALTER TABLE pattern_versions DROP COLUMN trip_interval_h;
                ALTER TABLE navigation_plans DROP COLUMN planned_distance_m;
                PRAGMA user_version = 2;
                """)

            let reader = TripHistoryStore(database: database)
            let detail = try reader.detail(id: id)
            let trip = detail.summary
            #expect(trip.id == id && trip.number == "4" && trip.name == "Downtown")
            #expect(detail.waypoints.isEmpty)
            #expect(try reader.trips(routeID: route.id, since: nil, status: .completed,
                                     activeTripID: nil, after: nil).isEmpty)
            let metrics = try reader.journalMetrics(routeID: route.id, since: nil, status: nil, activeTripID: nil)
            #expect(metrics.plannedDistance == geometry.totalLength)
            #expect(metrics.elapsedDuration == 60)
            #expect(metrics.onTimePerformance == nil && metrics.accumulatedDelay == nil)
            #expect(try db.query("PRAGMA user_version").first?.first?.int == 12)
            #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        }
    }

    @Test func journalMetricsSumHistoricalPlansAndOnlyTimedPassages() throws {
        try withDatabase { database in
            let route = try database.save(SavedRoute(routeNumber: "19", name: "Rideau", color: .blue,
                                                     waypoints: [], polyline: []))
            let start = Date(timeIntervalSince1970: 1_000)
            let origin = GeoCoordinate(latitude: 45, longitude: -75)
            let waypoints = (0..<9).map {
                Waypoint(coordinate: origin.offset(eastMeters: 0, northMeters: Double($0) * 100),
                         name: LocalizedText(), source: .manual)
            }
            let stops = waypoints.enumerated().map { index, waypoint in
                let offset = Double(index) * 200
                return StopPlan(waypointID: waypoint.id, index: index, chainage: Double(index) * 100,
                                baselineOffset: offset, baselineArrival: start.addingTimeInterval(offset))
            }
            let legs = zip(waypoints, waypoints.dropFirst()).map { from, to in
                RouteLeg(fromWaypointID: from.id, toWaypointID: to.id, distance: 150,
                         expectedTravelTime: 200, fetchedAt: start)
            }
            let plan = RouteSnapshot(plannedDeparture: start, waypoints: waypoints, legs: legs,
                                     geometry: RouteGeometry(vertices: waypoints.map(\.coordinate), legEndVertexIndices: Array(1...8)),
                                     stops: stops, warnings: [])
            let writer = DriveHistoryStore(database: database)
            let first = UUID(), second = UUID(), other = UUID()
            let sharedStops: [UUID: Int64] = [stops[0].waypointID: 1, stops[1].waypointID: 1]
            for (id, routeID) in [(first, route.id), (second, route.id), (other, nil)] as [(UUID, UUID?)] {
                try writer.start(id: id, snapshot: plan, routeID: routeID, patternKey: nil,
                                 number: "19", name: "Rideau", color: .blue, at: start, stopIdentities: sharedStops)
            }
            let delays: [Double] = [0, 60, -60, 301, -61, 300, -90]
            let timed = zip(stops, delays).map { stop, delay in
                DriveHistoryStore.Visit(stop: stop, outcome: .passed,
                                        observedAt: stop.baselineDeparture.addingTimeInterval(delay))
            }
            let skipped = DriveHistoryStore.Visit(stop: stops[7], outcome: .skipped)
            let untimed = DriveHistoryStore.Visit(stop: stops[8], outcome: .passed)
            try writer.record(id: first, visits: timed + [skipped, untimed], scheduleOffset: 0, progress: 800, at: start.addingTimeInterval(1_400))
            try writer.record(id: second, visits: [.init(stop: stops[1], outcome: .passed,
                                                         observedAt: stops[1].baselineDeparture.addingTimeInterval(-120))],
                              scheduleOffset: 0, progress: 100, at: start.addingTimeInterval(100))
            try writer.finish(id: first, reason: "destination_reached", at: start.addingTimeInterval(1_500))
            try writer.finish(id: second, reason: "manual_end", at: start.addingTimeInterval(550))

            let reader = TripHistoryStore(database: database)
            let all = try reader.journalMetrics(routeID: nil, since: nil, status: nil, activeTripID: other)
            #expect(all.plannedDistance == 3_600)
            #expect(all.elapsedDuration == 2_050)
            #expect(all.timedStops == 8 && all.onTimeStops == 4)
            #expect(all.onTimePerformance == 0.5)
            #expect(all.accumulatedDelay == -210)

            let customWindow = JournalOnTimeWindow(earlyMinutes: 2, lateMinutes: 1)
            let custom = try reader.journalMetrics(routeID: nil, since: nil, status: nil, activeTripID: other,
                                                   onTimeWindow: customWindow)
            #expect(custom.timedStops == 8 && custom.onTimeStops == 6)
            #expect(custom.accumulatedDelay == all.accumulatedDelay)
            let customTrip = try reader.detail(id: first, onTimeWindow: customWindow).summary
            #expect(customTrip.lastStopDelay == -90 && customTrip.onTimePerformance == 5.0 / 7.0)

            let completed = try reader.journalMetrics(routeID: route.id, since: nil, status: .completed, activeTripID: other)
            #expect(completed.plannedDistance == 1_200 && completed.elapsedDuration == 1_500)
            #expect(completed.timedStops == 7 && completed.onTimeStops == 4)
            #expect(completed.accumulatedDelay == -90)

            // A page of newer, untimed runs must not hide trips that have outcomes to display.
            let db = try database.connection()
            try db.executeMany("""
                INSERT INTO runs (id, plan_id, started_at, mode) VALUES (?, ?, ?, 'live')
                """, (0...TripHistoryStore.pageSize).map { offset in
                    [.text(UUID().uuidString), .text(plan.id.uuidString), .real(start.timeIntervalSince1970 + Double(offset + 1))]
                })
            let trips = try reader.trips(routeID: nil, since: nil, status: nil, activeTripID: other, after: nil)
            #expect(Set(trips.map(\.id)) == Set([first, second]))
            let firstTrip = try #require(trips.first { $0.id == first })
            let secondTrip = try #require(trips.first { $0.id == second })
            #expect(firstTrip.lastStopDelay == -90 && firstTrip.onTimePerformance == 4.0 / 7.0)
            #expect(secondTrip.lastStopDelay == -120 && secondTrip.onTimePerformance == 0)
            let badge = try reader.driverBadgeMetrics()
            #expect(badge.duration == 2_050)
            #expect(badge.lines == 1)
            #expect(badge.stops == 6)
            #expect(badge.frequentLines.map(\.number) == ["19"])

            let otherLine = UUID()
            try writer.start(id: otherLine, snapshot: plan, routeID: nil, patternKey: nil,
                             number: "4", name: "Crosstown", color: nil, at: start)
            try writer.finish(id: otherLine, reason: "destination_reached", at: start.addingTimeInterval(300))
            #expect(try reader.driverBadgeMetrics().frequentLines.map(\.number) == ["19", "4"])
        }
    }

    @Test func journalDateRangeIncludesEndDayForBothTripsAndMetrics() throws {
        try withDatabase { database in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
            let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7)))
            let endDay = try #require(calendar.date(byAdding: .day, value: 1, to: start))
            let endExclusive = try #require(calendar.date(byAdding: .day, value: 1, to: endDay))
            let waypoint = Waypoint(coordinate: GeoCoordinate(latitude: 45, longitude: -75),
                                    name: LocalizedText(), source: .origin)
            let stop = StopPlan(waypointID: waypoint.id, index: 0, chainage: 0, baselineOffset: 0, baselineArrival: start)
            let plan = RouteSnapshot(plannedDeparture: start, waypoints: [waypoint], legs: [],
                                     geometry: RouteGeometry(vertices: [waypoint.coordinate], legEndVertexIndices: []),
                                     stops: [stop], warnings: [])
            let writer = DriveHistoryStore(database: database)
            let first = UUID(), last = UUID()
            for (id, date) in [(UUID(), start.addingTimeInterval(-1)), (first, start),
                               (last, endExclusive.addingTimeInterval(-1)), (UUID(), endExclusive)] {
                try writer.start(id: id, snapshot: plan, routeID: nil, patternKey: nil,
                                 number: "19", name: "Rideau", color: .blue, at: date)
                try writer.record(id: id, visits: [.init(stop: stop, outcome: .passed, observedAt: date)],
                                  scheduleOffset: date.timeIntervalSince(start), progress: 0, at: date)
                try writer.finish(id: id, reason: "destination_reached", at: date.addingTimeInterval(60))
            }

            let reader = TripHistoryStore(database: database)
            let trips = try reader.trips(routeID: nil, since: start, until: endExclusive,
                                         status: nil, activeTripID: nil, after: nil)
            let metrics = try reader.journalMetrics(routeID: nil, since: start, until: endExclusive,
                                                    status: nil, activeTripID: nil)
            #expect(trips.map(\.id) == [last, first])
            #expect(metrics.elapsedDuration == 120)
        }
    }

    @Test func onTimePerformanceBandBoundaries() {
        func band(_ onTime: Int, outOf timed: Int = 100) -> JournalMetrics.PerformanceBand? {
            JournalMetrics(plannedDistance: 0, elapsedDuration: 0, timedStops: timed, onTimeStops: onTime,
                           accumulatedDelay: nil).performanceBand
        }
        #expect(band(0, outOf: 0) == nil)
        #expect(band(33) == .low)
        #expect(band(34) == .moderate)
        #expect(band(66) == .moderate)
        #expect(band(67) == .good)
        #expect(band(90) == .good)
        #expect(band(91) == .excellent)
    }

    @Test func deletesTripAndItsObservationsWhilePreservingReferencedPlans() throws {
        try withDatabase { database in
            let route = try database.save(SavedRoute(routeNumber: "19", name: "Rideau", color: .blue,
                                                       waypoints: [], polyline: []))
            let start = Date(timeIntervalSince1970: 1_000)
            let waypoint = Waypoint(coordinate: GeoCoordinate(latitude: 45, longitude: -75),
                                    name: LocalizedText("First stop", language: "en"), source: .origin)
            let stop = StopPlan(waypointID: waypoint.id, index: 0, chainage: 0, baselineOffset: 0, baselineArrival: start)
            let plan = RouteSnapshot(plannedDeparture: start, waypoints: [waypoint], legs: [],
                                     geometry: RouteGeometry(vertices: [waypoint.coordinate], legEndVertexIndices: []),
                                     stops: [stop], warnings: [])
            let writer = DriveHistoryStore(database: database)
            let reader = TripHistoryStore(database: database)
            let active = UUID()
            let completed = UUID()
            for id in [active, completed] {
                try writer.start(id: id, snapshot: plan, routeID: route.id, patternKey: nil,
                                 number: route.routeNumber, name: route.name, color: route.color, at: start)
            }
            try writer.finish(id: completed, reason: "destination_reached", at: start.addingTimeInterval(10))
            let db = try database.connection()
            let completedKey = [SQLiteDatabase.Value.text(completed.uuidString)]
            try db.execute("INSERT INTO run_track_points VALUES (?, 0, 1000, 45, -75)", completedKey)
            #expect(throws: (any Error).self) { try reader.delete(id: active, activeTripID: active) }
            #expect(try reader.routeStatistics()[route.id]?.count == 1)

            try reader.delete(id: completed, activeTripID: active)
            #expect(try reader.trips(routeID: route.id, since: nil, status: nil, activeTripID: active, after: nil).isEmpty)
            #expect(try reader.routeStatistics()[route.id] == nil)
            #expect(try reader.plannedRoute(id: active) == [waypoint.coordinate])
            #expect(try db.query("SELECT 1 FROM run_visits WHERE run_id = ?", completedKey).isEmpty)
            #expect(try db.query("SELECT 1 FROM run_track_points WHERE run_id = ?", completedKey).isEmpty)
            #expect(try db.query("SELECT 1 FROM run_route_identity WHERE run_id = ?", completedKey).isEmpty)

            let latest = SQLiteSnapshotStore(database: database)
            try latest.save(plan)
            try reader.delete(id: active, activeTripID: nil)
            #expect(try latest.load() == plan)
            #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
            #expect(try database.loadAll().map(\.id) == [route.id])
        }
    }

    @Test func assignsTimingOnlyToConfirmedVisitsAndKeepsSkippedDistinct() {
        func timing(status: String, delay: TimeInterval?, observed: Bool = true) -> TripWaypointTiming {
            let now = Date(timeIntervalSince1970: 1_000)
            return TripWaypointTiming(visit: .init(id: 0, name: nil, plannedArrival: now, plannedDeparture: now,
                                                   observedAt: observed ? now : nil, delay: delay, status: status))
        }
        #expect(timing(status: "passed", delay: -30) == .early)
        #expect(timing(status: "passed", delay: -29) == .onTime)
        #expect(timing(status: "passed", delay: 30) == .late)
        #expect(timing(status: "passed", delay: 30, observed: false) == .unconfirmed)
        #expect(timing(status: "skipped", delay: nil) == .skipped)
        #expect(timing(status: "not_reached", delay: nil) == .unconfirmed)
        #expect(TripWaypointTiming(visit: nil) == .unconfirmed)
    }

    @Test func plannedDurationIncludesEachStopoverAndElapsedTimeUsesRecordedTimestamps() throws {
        try withDatabase { database in
            let start = Date(timeIntervalSince1970: 1_000)
            let waypoints = (0..<4).map { index in
                Waypoint(coordinate: GeoCoordinate(latitude: 45 + Double(index) / 100, longitude: -75),
                         name: LocalizedText("Waypoint \(index + 1)", language: "en"), source: .manual)
            }
            let dwellSeconds = [0, 900, 300, 0]
            let scheduledArrival = [0.0, 200, 1_300, 1_800]
            let saved = waypoints.enumerated().map { index, waypoint in
                SavedWaypoint(id: waypoint.id, coordinate: waypoint.coordinate.clCoordinate, title: nil,
                              travelTimeFromPrevious: index == 0 ? nil : 200, estimatedArrival: nil,
                              plannedDwellSeconds: dwellSeconds[index])
            }
            let direction = SavedRouteDirection(waypoints: saved, polyline: [], drivingLegs: [], reviewStopIDs: [])
            #expect(direction.plannedDuration == 1_800)

            let stops = waypoints.enumerated().map { index, waypoint in
                let arrival = start.addingTimeInterval(scheduledArrival[index])
                return StopPlan(waypointID: waypoint.id, index: index, chainage: Double(index) * 100,
                                baselineOffset: scheduledArrival[index], baselineArrival: arrival,
                                baselineDeparture: arrival.addingTimeInterval(TimeInterval(dwellSeconds[index])))
            }
            let plan = RouteSnapshot(plannedDeparture: start, waypoints: waypoints, legs: [],
                                     geometry: RouteGeometry(vertices: waypoints.map(\.coordinate), legEndVertexIndices: []),
                                     stops: stops, warnings: [])
            let id = UUID()
            let writer = DriveHistoryStore(database: database)
            try writer.start(id: id, snapshot: plan, routeID: nil, patternKey: nil,
                             number: "19", name: "Rideau", color: .blue, at: start)
            try writer.finish(id: id, reason: "destination_reached", at: start.addingTimeInterval(1_860))
            let detail = try TripHistoryStore(database: database).detail(id: id)
            #expect(detail.plannedDuration == 1_800)
            #expect(detail.plannedStopoverDuration == 1_200)
            #expect(detail.summary.endedAt?.timeIntervalSince(detail.summary.startedAt) == 1_860)
        }
    }

    @Test func specialNumberCycleSurvivesReopeningAndRestartsAtTheMonthAndNumberLimits() throws {
        try withDatabase { database in
            let db = try database.connection()
            try db.script("""
                DROP TABLE special_route_number_cycle;
                ALTER TABLE branch_names DROP COLUMN forward_name_override;
                ALTER TABLE branch_names DROP COLUMN reverse_name_override;
                PRAGMA user_version = 6;
                """)
            let date = Date(timeIntervalSince1970: 100_000)
            let plan = RouteSnapshot(plannedDeparture: date, waypoints: [], legs: [],
                                     geometry: RouteGeometry(vertices: [], legEndVertexIndices: []), stops: [], warnings: [])
            func start(_ id: UUID = UUID(), at time: Date) throws -> String {
                try DriveHistoryStore(database: database).start(id: id, snapshot: plan, routeID: nil, patternKey: nil,
                    number: "", name: "[Special] Test", color: .blue, at: time, assignsSpecialNumber: true)
            }

            let firstID = UUID()
            #expect(try start(firstID, at: date) == "S1")
            #expect(throws: SQLiteDatabase.Failure.self) { try start(firstID, at: date) }
            #expect(try start(at: date.addingTimeInterval(30 * 86_400 - 1)) == "S2")
            let renewal = date.addingTimeInterval(30 * 86_400)
            #expect(try start(at: renewal) == "S1")
            try db.execute("UPDATE special_route_number_cycle SET last_number = 998 WHERE slot = 1")
            #expect(try start(at: renewal) == "S999")
            #expect(try start(at: renewal) == "S1")
            #expect(try db.query("PRAGMA user_version").first?.first?.int == 12)
        }
    }

    @Test func savingSpecialRouteRelabelsOnlyItsOwnTripAndKeepsItsTiming() throws {
        try withDatabase { database in
            let date = Date(timeIntervalSince1970: 100_000)
            let waypoint = Waypoint(coordinate: GeoCoordinate(latitude: 45, longitude: -75),
                                    name: LocalizedText("Original stop", language: "en"), source: .origin)
            let stop = StopPlan(waypointID: waypoint.id, index: 0, chainage: 0, baselineOffset: 0,
                                baselineArrival: date, baselineDeparture: date)
            let plan = RouteSnapshot(plannedDeparture: date, waypoints: [waypoint], legs: [],
                                     geometry: RouteGeometry(vertices: [waypoint.coordinate], legEndVertexIndices: []),
                                     stops: [stop], warnings: [])
            let selected = UUID(), other = UUID()
            let writer = DriveHistoryStore(database: database)
            for (id, name, startedAt) in [(selected, "[Special] Original", date),
                                           (other, "[Special] Later", date.addingTimeInterval(30 * 86_400))] {
                #expect(try writer.start(id: id, snapshot: plan, routeID: nil, patternKey: nil,
                                         number: "", name: name, color: .blue, at: startedAt, assignsSpecialNumber: true) == "S1")
                let passed = startedAt.addingTimeInterval(60)
                try writer.record(id: id, visits: [.init(stop: stop, outcome: .passed, observedAt: passed)],
                                  scheduleOffset: 10, progress: 10, at: passed)
                try writer.finish(id: id, reason: "destination_reached", at: passed)
            }

            let permanent = try database.save(SavedRoute(routeNumber: "12A", name: "Permanent route", color: .blue,
                                                         waypoints: [], polyline: []), replacingSpecialTripID: selected)
            let reader = TripHistoryStore(database: database)
            let updated = try reader.detail(id: selected)
            #expect(updated.summary.number == "12A")
            #expect(updated.summary.name == "Permanent route")
            #expect(updated.summary.destination == "Original stop")
            #expect(updated.summary.endedAt == date.addingTimeInterval(60))
            #expect(updated.visits.first?.delay == 50)
            #expect(try reader.plannedRoute(id: selected) == [waypoint.coordinate])
            #expect(try reader.trips(routeID: permanent.id, since: nil, status: nil, activeTripID: nil, after: nil).map(\.id) == [selected])
            #expect(try reader.routeStatistics()[permanent.id]?.count == 1)
            let untouched = try reader.detail(id: other).summary
            #expect(untouched.number == "S1" && untouched.name == "[Special] Later")
        }
    }

    private func withDatabase(_ body: (RouteDatabase) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(RouteDatabase(databaseURL: directory.appendingPathComponent("network.sqlite3"),
                               legacyRoutesURL: directory.appendingPathComponent("saved-routes.json"),
                               legacySnapshotURL: directory.appendingPathComponent("route-snapshot.json")))
    }
}
