import MapKit
import Testing
@testable import waypoint_navigator

@MainActor
struct AutomaticDraftMapTests {
    @Test func endpointRemainsRequiredWhenAddedAfterAnOverlappingWaypoint() throws {
        let map = MKMapView()
        let coordinator = AutomaticDraftMap.Coordinator(onTap: { _ in }, onRegionChanged: { _ in })
        let coordinate = CLLocationCoordinate2D(latitude: 43.653, longitude: -79.383)
        let waypoint = AutomaticDraftMap.Pin(id: "waypoint", coordinate: coordinate, title: "Waypoint", kind: .stop(1))
        let destination = AutomaticDraftMap.Pin(id: "end", coordinate: coordinate, title: "Destination", kind: .end)

        coordinator.updatePins([waypoint], on: map)
        let original = try #require(map.annotations.first)
        coordinator.updatePins([waypoint, destination], on: map)

        #expect(map.annotations.count == 2)
        #expect(map.annotations.contains { $0 === original })
        let endpoint = try #require(map.annotations.first { ($0 as? MKPointAnnotation)?.title == destination.title })
        let view = try #require(coordinator.mapView(map, viewFor: endpoint))
        #expect(view.displayPriority == .required)
        #expect(view.zPriority == .max)
        #expect(view.collisionMode == .none)
        #expect(view.image != nil)
    }
}
