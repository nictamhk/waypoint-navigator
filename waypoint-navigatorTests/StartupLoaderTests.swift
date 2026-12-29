import Foundation
import NavigationCore
import Testing
@testable import waypoint_navigator

actor StartupStageRecorder {
    private(set) var values: [StartupStage] = []
    func append(_ stage: StartupStage) { values.append(stage) }
}

struct StartupLoaderTests {
    @Test func loadsTheLibraryAndReportsCompletedMilestones() async throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: location) }
        let database = database(at: location)
        let origin = GeoCoordinate(latitude: 45, longitude: -75)
        let coordinates = [origin.clCoordinate, origin.offset(eastMeters: 0, northMeters: 500).clCoordinate]
        let waypoints = coordinates.enumerated().map {
            SavedWaypoint(id: UUID(), coordinate: $0.element, title: "Stop \($0.offset)",
                          travelTimeFromPrevious: nil, estimatedArrival: nil)
        }
        let saved = try database.save(SavedRoute(routeNumber: "17", name: "River", color: .blue,
                                                 waypoints: waypoints, polyline: coordinates.map(SavedCoordinate.init)))
        _ = try database.recordActivity(saved.id)
        let stages = StartupStageRecorder()
        let result = await StartupLoader.load(database: database, hasProfile: false) { stage in
            await stages.append(stage)
        }
        let reported = await stages.values
        #expect(reported == [.checkingForDrive, .loadingRoutes, .buildingStopLibrary, .preparingHome])
        #expect(reported.map(\.routeProgress) == reported.map(\.routeProgress).sorted())
        #expect(result.routes.map(\.id) == [saved.id])
        #expect(result.stopLibrary.entries.count == 2)
        #expect(result.recentRouteIDs == [saved.id])
        #expect(result.existingUse == true)
        #expect(result.libraryError == nil)
    }

    @Test func exitsStartupIfTheDatabaseCannotOpen() async throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: location) }
        let database = database(at: location)
        try FileManager.default.createDirectory(at: database.databaseURL, withIntermediateDirectories: true)
        let stages = StartupStageRecorder()
        let result = await StartupLoader.load(database: database, hasProfile: false) { stage in
            await stages.append(stage)
        }
        #expect(await stages.values.isEmpty)
        #expect(result.libraryError != nil)
        #expect(result.existingUse == nil)
        #expect(result.routes.isEmpty)
    }

    private func database(at location: URL) -> RouteDatabase {
        RouteDatabase(databaseURL: location.appendingPathComponent("network.sqlite3"),
                      legacyRoutesURL: location.appendingPathComponent("routes.json"),
                      legacySnapshotURL: location.appendingPathComponent("plan.json"))
    }
}
