import Testing
import Foundation
import NavigationCore
@testable import waypoint_navigator

struct waypoint_navigatorTests {
    @Test func streetFirstReverseGeocodingOrder() {
        #expect(AddressResolver.name(
            streetAddress: "123 Main Street",
            genericName: "Main Street Pharmacy",
            sublocality: "Centretown",
            locality: "Ottawa",
            subAdministrativeArea: "Ottawa Division",
            order: .streetFirst
        ) == "123 Main Street")
        #expect(AddressResolver.name(
            streetAddress: nil,
            genericName: "Main Street Pharmacy",
            sublocality: "Centretown",
            locality: "Ottawa",
            subAdministrativeArea: "Ottawa Division",
            order: .streetFirst
        ) == "Main Street Pharmacy")
        #expect(AddressResolver.name(
            streetAddress: nil,
            genericName: nil,
            sublocality: "Centretown",
            locality: "Ottawa",
            subAdministrativeArea: "Ottawa Division",
            order: .streetFirst
        ) == "Centretown")
        #expect(AddressResolver.name(
            streetAddress: nil,
            genericName: nil,
            sublocality: nil,
            locality: "Ottawa",
            subAdministrativeArea: "Ottawa Division",
            order: .streetFirst
        ) == "Ottawa")
        #expect(AddressResolver.name(
            streetAddress: nil,
            genericName: nil,
            sublocality: nil,
            locality: nil,
            subAdministrativeArea: "Ottawa Division",
            order: .streetFirst
        ) == "Ottawa Division")
    }

    @Test func roadTripKeepsMunicipalityFirstReverseGeocoding() {
        #expect(AddressResolver.name(
            streetAddress: "123 Main Street",
            genericName: "Main Street Pharmacy",
            sublocality: "Centretown",
            locality: "Ottawa",
            subAdministrativeArea: "Ottawa Division",
            order: .municipalityFirst
        ) == "Ottawa")
    }

    @Test @MainActor func startAndStopDrive() async throws {
        let model = makeModel(timeout: 1) { _, _ in TestLocationSource() }
        model.snapshot = makeSnapshot()

        model.startDrive()
        #expect(model.isDriving)
        #expect(model.driveState == .driving)

        model.stopDrive()
        #expect(!model.isDriving)
        #expect(model.driveState == .finished)
    }

    @Test @MainActor func replayCompletionFinishesSession() async throws {
        let source = TestLocationSource(fixes: [makeFix()])
        let model = makeModel(timeout: 1) { _, _ in source }
        model.snapshot = makeSnapshot()

        model.startDrive()
        try await Task.sleep(for: .milliseconds(50))

        #expect(model.driveState == .finished)
        #expect(!model.isDriving)
    }

    @Test @MainActor func stoppedWatchdogCannotTimeoutLater() async throws {
        let model = makeModel(timeout: 0.05) { _, _ in TestLocationSource() }
        model.snapshot = makeSnapshot()
        model.useLiveGPS = true

        model.startDrive()
        #expect(model.driveState == .acquiringGPS)
        model.stopDrive()
        try await Task.sleep(for: .milliseconds(300))

        #expect(model.driveState == .finished)
    }

    @Test @MainActor func gpsAcquisitionTimesOut() async throws {
        let model = makeModel(timeout: 0.05) { _, _ in TestLocationSource() }
        model.snapshot = makeSnapshot()
        model.useLiveGPS = true

        model.startDrive()
        try await Task.sleep(for: .milliseconds(300))

        #expect(model.driveState == .locationUnavailable)
        #expect(model.driveStatus.contains("Could not acquire a GPS location"))
    }

    @Test @MainActor func deniedAuthorizationEndsSessionWithPermissionState() async throws {
        let source = TestLocationSource(authorization: .denied)
        let model = makeModel(timeout: 1) { _, _ in source }
        model.snapshot = makeSnapshot()
        model.useLiveGPS = true

        model.startDrive()
        try await Task.sleep(for: .milliseconds(50))

        #expect(model.driveState == .locationPermissionDenied(.denied))
        #expect(!model.isDriving)
        #expect(model.driveStatus.contains("Settings"))
    }

    @Test @MainActor func repeatedStartStopCreatesOneSourcePerStart() async throws {
        let counter = SourceCounter()
        let model = makeModel(timeout: 1) { _, _ in
            counter.count += 1
            return TestLocationSource()
        }
        model.snapshot = makeSnapshot()

        model.startDrive()
        model.startDrive()
        model.stopDrive()
        model.stopDrive()
        model.startDrive()
        model.stopDrive()

        #expect(counter.count == 3)
        #expect(model.driveState == .finished)
    }

    @MainActor private func makeModel(
        timeout: TimeInterval,
        sourceFactory: @escaping (Bool, RouteGeometry) -> any LocationServicing
    ) -> DebugRouteModel {
        DebugRouteModel(acquisitionTimeout: timeout, sourceFactory: sourceFactory)
    }

    private func makeSnapshot() -> RouteSnapshot {
        let a = GeoCoordinate(latitude: 37, longitude: -122)
        let b = GeoCoordinate(latitude: 37.001, longitude: -122)
        let geometry = RouteGeometry(vertices: [a, b], legEndVertexIndices: [1])
        let origin = Waypoint(coordinate: a, name: LocalizedText("Origin", language: "en"), source: .origin)
        let destination = Waypoint(coordinate: b, name: LocalizedText("Destination", language: "en"), source: .destination)
        let departure = Date()
        let stops = [
            StopPlan(waypointID: origin.id, index: 0, chainage: 0, baselineOffset: 0, baselineArrival: departure),
            StopPlan(waypointID: destination.id, index: 1, chainage: geometry.totalLength,
                     baselineOffset: 60, baselineArrival: departure.addingTimeInterval(60))
        ]
        let leg = RouteLeg(fromWaypointID: origin.id, toWaypointID: destination.id,
                           distance: geometry.totalLength, expectedTravelTime: 60, fetchedAt: departure)
        return RouteSnapshot(plannedDeparture: departure, waypoints: [origin, destination], legs: [leg],
                             geometry: geometry, stops: stops, warnings: [])
    }

    private func makeFix() -> LocationFix {
        LocationFix(coordinate: GeoCoordinate(latitude: 37, longitude: -122), timestamp: Date(), horizontalAccuracy: 5)
    }
}

private final class SourceCounter {
    var count = 0
}

private struct TestLocationSource: LocationAuthorizationProviding {
    var fixes: [LocationFix] = []
    var authorization: LocationAuthorization?

    func fixStream() -> AsyncStream<LocationFix> {
        AsyncStream { continuation in
            for fix in fixes { continuation.yield(fix) }
            if !fixes.isEmpty { continuation.finish() }
        }
    }

    func authorizationStream() -> AsyncStream<LocationAuthorization> {
        AsyncStream { continuation in
            if let authorization { continuation.yield(authorization) }
            continuation.finish()
        }
    }
}
