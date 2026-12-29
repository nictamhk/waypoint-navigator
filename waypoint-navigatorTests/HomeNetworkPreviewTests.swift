import MapKit
import NavigationCore
import Testing
@testable import waypoint_navigator

@MainActor
struct HomeNetworkPreviewTests {
    @Test func offsetOccurrencesRenderOneCanonicalMarkerWithTerminusPrecedence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = RouteDatabase(databaseURL: directory.appendingPathComponent("routes.sqlite"),
                                     legacyRoutesURL: directory.appendingPathComponent("routes.json"),
                                     legacySnapshotURL: directory.appendingPathComponent("snapshot.json"))
        let origin = GeoCoordinate(latitude: 45, longitude: -75)

        func route(_ number: String, _ offsets: [Double]) -> SavedRoute {
            let coordinates = offsets.map { origin.offset(eastMeters: 0, northMeters: $0).clCoordinate }
            let waypoints = coordinates.map {
                SavedWaypoint(id: UUID(), coordinate: $0, title: "Stop", travelTimeFromPrevious: nil, estimatedArrival: nil)
            }
            return SavedRoute(routeNumber: number, name: "Line \(number)", color: .blue,
                              waypoints: waypoints, polyline: coordinates.map(SavedCoordinate.init))
        }

        let first = try database.save(route("1", [0, 500]))
        let second = try database.save(route("2", [-500, 25]))
        let identity = try #require(first.waypoints.first?.stopLink.identity)
        let other = try #require(second.waypoints.last)
        #expect(other.stopIdentityID == identity.id)
        #expect(other.latitude != identity.coordinate.latitude)

        let center = MKMapPoint(identity.coordinate.clCoordinate)
        let rect = MKMapRect(x: center.x - 10_000, y: center.y - 10_000, width: 20_000, height: 20_000)
        let markers = HomeNetwork(routes: [first, second]).preview(in: rect).stops.filter {
            $0.stopIdentityID == identity.id
        }
        #expect(markers.count == 1)
        let marker = try #require(markers.first)
        #expect(GeoCoordinate(marker.coordinate) == identity.coordinate)
        #expect(marker.isTerminus)
    }
}
