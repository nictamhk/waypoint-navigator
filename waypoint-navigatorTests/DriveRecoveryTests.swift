import Foundation
import NavigationCore
import Testing
@testable import waypoint_navigator

@MainActor
struct DriveRecoveryTests {
    @Test func startupChecksForRecoveryBeforeShowingRouteProgress() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.start(using: DriveHistoryStore(database: fixture.database), at: .now)

        let stages = StartupStageRecorder()
        let result = await StartupLoader.load(database: fixture.database, hasProfile: false) { stage in
            await stages.append(stage)
        }
        let reported = await stages.values
        #expect(reported == [.checkingForDrive, .restoringDrive])
        #expect(reported.allSatisfy { $0.routeProgress == 0 })
        #expect(result.interruptedDrive?.id == fixture.id)
        #expect(result.existingUse == true)
        #expect(result.recoveryError == nil)
    }

    @Test func resumesOriginalRunAndKeepsUnobservedStopsUntimed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let history = DriveHistoryStore(database: fixture.database)
        try fixture.start(using: history)
        let passage = fixture.start.addingTimeInterval(20)
        try history.record(id: fixture.id, visits: [.init(stop: fixture.snapshot.stops[0], outcome: .passed, observedAt: passage)],
                           scheduleOffset: 20, progress: 50, at: passage)

        let resumedAt = fixture.start.addingTimeInterval(300)
        let recovered = try #require(try DriveHistoryStore(database: fixture.database).interruptedDrive(at: resumedAt))
        #expect(recovered.snapshot == fixture.snapshot)
        #expect(recovered.number == "S1")
        #expect(recovered.nextHistoryVisit == 1)
        let source = FixSource()
        let resumed = DriveSessionModel(history: history, now: { resumedAt }, lookupQuebec: { _ in nil },
                                        sourceFactory: { _, _ in source })
        defer { resumed.stopDrive() }
        resumed.announcementContent.number = recovered.number
        try resumed.startDrive(snapshot: recovered.snapshot, resuming: recovered)
        #expect(resumed.activeHistoryTripID == fixture.id)
        #expect(resumed.lastReliableProgress == 50)
        #expect(resumed.scheduleOffset == 20)

        let fix = LocationFix(coordinate: recovered.snapshot.geometry.coordinate(atChainage: 170),
                              timestamp: resumedAt, horizontalAccuracy: 5)
        source.fixes.continuation.yield(fix)
        let deadline = ContinuousClock.now + .seconds(2)
        while resumed.rawFix != fix, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(resumed.rawFix == fix)
        #expect(resumed.scheduleOffset == 20)
        let savedAgain = try #require(try history.interruptedDrive(at: resumedAt))
        let progress = try #require(savedAgain.progress)
        #expect(abs(progress - 170) < 1)

        resumed.stopDrive()
        #expect(try history.interruptedDrive(at: resumedAt) == nil)
        let trip = try TripHistoryStore(database: fixture.database).detail(id: fixture.id)
        #expect(trip.visits.map(\.status) == ["passed", "unknown", "not_reached"])
        #expect(trip.visits.first?.observedAt == passage)
        #expect(try fixture.database.connection().query("SELECT count(*) FROM runs").first?.first?.int == 1)
    }

    @Test func upgradesVersionElevenAndExpiresAfterLastCheckpoint() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.database.connection().script("DROP TABLE drive_resume; PRAGMA user_version = 11;")
        let history = DriveHistoryStore(database: fixture.database)
        try fixture.start(using: history)
        let saved = fixture.start.addingTimeInterval(600)
        let checkpoint = DriveResumeCheckpoint(activeStopoverID: nil, lastStopoverSequence: 0,
            departureWarningRequested: false, skippedStopIDs: [], announcementsMuted: true, welcomeStarted: false,
            announcements: AnnouncementEngine().resumeState, unobservedThrough: nil)
        try history.checkpoint(id: fixture.id, state: checkpoint, at: saved)
        let expires = saved.addingTimeInterval(24 * 60 * 60)
        #expect(try history.interruptedDrive(at: expires.addingTimeInterval(-1))?.checkpoint == checkpoint)
        #expect(try history.interruptedDrive(at: expires) == nil)
        #expect(try history.interruptedDrive(at: expires.addingTimeInterval(1)) == nil)
        let trip = try TripHistoryStore(database: fixture.database).detail(id: fixture.id)
        #expect(trip.summary.reason == "resume_expired")
        #expect(trip.summary.endedAt == saved)
        #expect(try fixture.database.connection().query("PRAGMA user_version").first?.first?.int == 12)
    }

    private struct FixSource: LocationServicing {
        let fixes = AsyncStream<LocationFix>.makeStream()
        func fixStream() -> AsyncStream<LocationFix> { fixes.stream }
    }

    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = UUID()
        let start = Date(timeIntervalSince1970: 10_000)
        let database: RouteDatabase
        let snapshot: RouteSnapshot

        init() throws {
            database = RouteDatabase(databaseURL: directory.appendingPathComponent("network.sqlite3"),
                                     legacyRoutesURL: directory.appendingPathComponent("routes.json"),
                                     legacySnapshotURL: directory.appendingPathComponent("plan.json"))
            let origin = GeoCoordinate(latitude: 45, longitude: -75)
            let waypoints = [
                Waypoint(coordinate: origin, name: LocalizedText(), source: .origin),
                Waypoint(coordinate: origin.offset(eastMeters: 0, northMeters: 100), name: LocalizedText(), source: .manual),
                Waypoint(coordinate: origin.offset(eastMeters: 0, northMeters: 300), name: LocalizedText(), source: .destination)
            ]
            let geometry = RouteGeometry(vertices: waypoints.map(\.coordinate), legEndVertexIndices: [1, 2])
            let departure = start
            let stops = waypoints.enumerated().map { index, waypoint in
                let offset = TimeInterval(index * 100)
                return StopPlan(waypointID: waypoint.id, index: index, chainage: geometry.cumulativeDistance[index],
                                baselineOffset: offset, baselineArrival: departure.addingTimeInterval(offset))
            }
            let legs = zip(waypoints, waypoints.dropFirst()).map { from, to in
                RouteLeg(fromWaypointID: from.id, toWaypointID: to.id, distance: from.coordinate.distance(to: to.coordinate),
                         expectedTravelTime: 100, fetchedAt: departure)
            }
            snapshot = RouteSnapshot(plannedDeparture: departure, waypoints: waypoints, legs: legs,
                                     geometry: geometry, stops: stops, warnings: [])
        }

        func start(using history: DriveHistoryStore, at date: Date? = nil) throws {
            let identity = DriveIdentity(routeID: nil, number: "", name: "Uptown", color: .blue)
            try history.start(id: id, snapshot: snapshot, routeID: nil, patternKey: nil, number: identity.number,
                              name: identity.name, color: identity.color, at: date ?? start, assignsSpecialNumber: true,
                              resumeContext: DriveResumeContext(identity: identity, stopIdentities: [:], specialDraft: nil))
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }
}
