import Foundation
import MapKit
import NavigationCore
import Synchronization
import Testing
@testable import waypoint_navigator

struct AddressResolverTests {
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

}

// The app allows only one active drive across planner and debug sessions.
@MainActor
@Suite(.serialized)
struct DriveSessionTests {
    @Test(arguments: [false, true])
    func reverseDirectionBuildsAndRestoresWithSharedStopIDs(manual: Bool) async throws {
        let route = Self.fixedGeometryFixture()
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        let reverse = try await planner.buildReverseDirection(from: route.waypoints.map(\.mapWaypoint))
        #expect(requests == 2)
        #expect(reverse.reviewStopIDs.isEmpty)
        #expect(reverse.waypoints.map(\.id) == Array(route.waypoints.map(\.id).reversed()))
        #expect(reverse.drivingLegs.count == 2)
        #expect(reverse.waypoints[1].latitude == route.waypoints[1].latitude)
        #expect(reverse.waypoints[1].longitude == route.waypoints[1].longitude)
        let combined = SavedRoute(routeNumber: route.routeNumber, name: route.name, color: route.color,
                                  waypoints: route.waypoints, polyline: route.polyline,
                                  manualRoadSnapping: manual, drivingLegs: route.drivingLegs,
                                  reverseDirection: reverse)
        let decoded = try JSONDecoder().decode(SavedRoute.self, from: JSONEncoder().encode(combined))
        planner.loadSavedRoute(decoded, reversed: true)
        await planner.updateRoute()
        #expect(requests == 2)
        #expect(planner.hasCompleteRoute)
        #expect(planner.legs.map { SavedDrivingLeg($0) } == reverse.drivingLegs)
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.count == 3)
        #expect(snapshot.stops.map(\.waypointID) == reverse.waypoints.map(\.id))
    }

    @Test func automaticReverseBuildsFreshLegsThroughOnlySelectedWaypoints() async throws {
        let names = ["A", "B", "C", "D", "E", "F"]
        let forward = names.enumerated().map { index, name -> MapWaypoint in
            let translations: [String: String] = name == "D" ? ["fr": "Point D"] : [:]
            let dwell = name == "D" ? 900 : 0
            let isSelected = name != "C" && name != "E"
            return MapWaypoint(coordinate: Self.point(Double(index * 100)).clCoordinate, title: name,
                               names: translations, plannedDwellSeconds: dwell, isSelected: isSelected)
        }
        var requests: [String] = []
        let planner = RouteViewModel { start, end in
            requests.append("\(start.title ?? "")-\(end.title ?? "")")
            return Self.leg(from: start, to: end)
        }
        let options = AutomaticRouteOptions(mode: .regular, stopInterval: 1_000, tripHours: 2)
        let reverse = try await planner.buildReverseDirection(from: forward, automaticOptions: options)
        #expect(requests == ["F-D", "D-B", "B-A"])
        #expect(reverse.waypoints.map(\.id) == [forward[5].id, forward[3].id, forward[1].id, forward[0].id])
        #expect(reverse.waypoints[1].latitude == forward[3].coordinate.latitude)
        #expect(reverse.waypoints[1].names["fr"] == "Point D")
        #expect(reverse.waypoints[1].plannedDwellSeconds == 900)
        #expect(reverse.destinationName == "A")
        #expect(reverse.automaticOptions == options)
    }

    @Test func libraryMapSeparatesOppositeDirectionSharedRoadsAndRepeatsShields() throws {
        let fixture = Self.fixedGeometryFixture()
        let coordinates = [Self.point(0), Self.point(2_000)].map { SavedCoordinate($0.clCoordinate) }
        let first = SavedRoute(routeNumber: "1", name: "First", color: fixture.color,
                               waypoints: fixture.waypoints, polyline: coordinates)
        let second = SavedRoute(routeNumber: "2", name: "Second", color: fixture.color,
                                waypoints: fixture.waypoints, polyline: Array(coordinates.reversed()))
        let rect = try #require(LibraryMapLayout.bounds(of: [first, second]))
        let layout = LibraryMapLayout.make(routes: [first, second], visibleRect: rect,
                                            width: 1_000, selectedID: second.id)
        #expect(layout.count == 2)
        let a = try #require(layout[0].segments.first)
        let b = try #require(layout[1].segments.first)
        #expect(a.count > 2 && b.count > 2)
        let aMiddle = a[a.count / 2]
        let bMiddle = b[b.count / 2]
        #expect(abs(aMiddle.x - bMiddle.x) > 0)
        #expect(layout[0].labels.count > 1)
        #expect(layout[1].labels.count > 1)
        #expect(first.polyline.map(\.latitude) == coordinates.map(\.latitude))

        let unshared = LibraryMapLayout.make(routes: [first], visibleRect: rect,
                                              width: 1_000, selectedID: nil)
        let originalX = MKMapPoint(CLLocationCoordinate2D(latitude: coordinates[0].latitude, longitude: coordinates[0].longitude)).x
        #expect(unshared[0].segments.joined().allSatisfy { abs($0.x - originalX) < 0.001 })
    }

    @Test func libraryMapClipsVisibleSegmentsWithoutJoiningSeparatePasses() throws {
        let centre = MKMapPoint(Self.point(0).clCoordinate)
        let rect = MKMapRect(x: centre.x - 1_000, y: centre.y - 1_000, width: 2_000, height: 2_000)
        let coordinates = [(-2_000.0, -600.0), (2_000, -600), (2_000, 600), (-2_000, 600)].map { x, y in
            SavedCoordinate(MKMapPoint(x: centre.x + x, y: centre.y + y).coordinate)
        }
        let route = SavedRoute(routeNumber: "1", name: "Two passes", color: .blue, waypoints: [], polyline: coordinates)
        let outside = SavedRoute(routeNumber: "2", name: "Offscreen", color: .blue, waypoints: [],
                                 polyline: [coordinates[1], coordinates[2]])

        let layout = LibraryMapLayout.make(routes: [route, outside], visibleRect: rect, width: 400, selectedID: nil)
        let line = try #require(layout.first)
        #expect(layout.map(\.id) == [route.id])
        #expect(line.segments.count == 2)
        #expect(line.segments.joined().allSatisfy { rect.insetBy(dx: -0.01, dy: -0.01).contains($0) })
        #expect(LibraryMapLayout.route(near: centre, within: 50, in: layout) == nil)
        let onRoute = MKMapPoint(x: centre.x, y: centre.y - 600)
        #expect(LibraryMapLayout.route(near: onRoute, within: 50, in: layout)?.id == route.id)
    }

    @Test func reverseReviewFlagsFollowLoadedDirectionAndSurvivingStops() async throws {
        let fixture = Self.fixedGeometryFixture()
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        let reverse = try await planner.buildReverseDirection(from: fixture.waypoints.map(\.mapWaypoint))
        let flaggedID = fixture.waypoints[1].id
        let flaggedReverse = SavedRouteDirection(waypoints: reverse.waypoints, polyline: reverse.polyline,
            drivingLegs: reverse.drivingLegs, reviewStopIDs: [flaggedID])
        let route = SavedRoute(routeNumber: fixture.routeNumber, name: fixture.name, color: fixture.color,
            waypoints: fixture.waypoints, polyline: fixture.polyline, drivingLegs: fixture.drivingLegs,
            reverseDirection: flaggedReverse)

        planner.loadSavedRoute(route)
        #expect(planner.loadedReverseReviewStopIDs.isEmpty)
        planner.loadSavedRoute(route, reversed: true)
        #expect(planner.loadedReverseReviewStopIDs == Set([flaggedID]))
        await planner.refreshRoute()
        #expect(planner.loadedReverseReviewStopIDs == Set([flaggedID]))
        planner.renameWaypoint(id: flaggedID, title: "Renamed stop")
        #expect(planner.loadedReverseReviewStopIDs == Set([flaggedID]))
        planner.removeWaypoints(at: IndexSet(integer: 1))
        #expect(planner.loadedReverseReviewStopIDs.isEmpty)
        planner.loadSavedRoute(route, reversed: true)
        #expect(planner.loadedReverseReviewStopIDs == Set([flaggedID]))
        planner.resetDraft(defaultStart: nil)
        #expect(planner.loadedReverseReviewStopIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    func localizedStopEditingPreservesGeometryAndOtherLanguages(manual: Bool) async throws {
        let fixture = Self.fixedGeometryFixture()
        let route = SavedRoute(routeNumber: fixture.routeNumber, name: fixture.name, color: fixture.color,
                               waypoints: fixture.waypoints, polyline: fixture.polyline,
                               manualRoadSnapping: manual, drivingLegs: fixture.drivingLegs)
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        planner.loadSavedRoute(route)
        let original = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        let stop = planner.waypoints[1]
        let revision = planner.routeTaskID
        planner.updateWaypointNames(id: stop.id, title: "Gallery",
                                    overrides: ["en": "National Gallery", "fr": "Musée", "de": "Galerie"])
        planner.updateWaypointNames(id: stop.id, title: "Gallery",
                                    overrides: ["fr": "Musée des beaux-arts"])
        await planner.updateRoute()
        let edited = try #require(planner.waypoints.first { $0.id == stop.id })
        #expect(edited.names["en"] == "National Gallery")
        #expect(edited.names["fr"] == "Musée des beaux-arts")
        #expect(edited.names["de"] == "Galerie")
        #expect(planner.routeTaskID == revision)
        #expect(requests == 0)
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.geometry == original.geometry)
        #expect(snapshot.waypoints[1].name.resolved(preferring: ["fr"]) == "Musée des beaux-arts")
        #expect(snapshot.waypoints[1].name.resolved(preferring: ["en"]) == "National Gallery")
        let saved = SavedWaypoint(id: edited.id, coordinate: edited.coordinate, title: edited.title,
                                  travelTimeFromPrevious: 60, estimatedArrival: Self.epoch, names: edited.names)
        let decoded = try JSONDecoder().decode(SavedWaypoint.self, from: JSONEncoder().encode(saved))
        #expect(decoded.names == edited.names)

        planner.updateWaypointNames(id: stop.id, title: "Gallery", overrides: ["fr": "  "])
        #expect(planner.waypoints[1].names["fr"] == nil)
        #expect(planner.waypoints[1].names["en"] == "National Gallery")
        #expect(planner.waypoints[1].names["de"] == "Galerie")
    }

    @Test func savedGeometryRoundTripsAndLoadsWithoutDirections() async throws {
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        let route = Self.fixedGeometryFixture()
        let decoded = try JSONDecoder().decode(SavedRoute.self, from: JSONEncoder().encode(route))
        #expect(decoded.drivingLegs == route.drivingLegs)
        planner.loadSavedRoute(decoded)
        await planner.updateRoute()
        #expect(requests == 0)
        #expect(planner.hasCompleteRoute)
        #expect(planner.legs.map { SavedDrivingLeg($0) } == route.drivingLegs)
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.count == 3)
        #expect(snapshot.geometry.legCount == 2)
        #expect(snapshot.stops.map(\.baselineOffset) == [0, 60, 120])
    }

    @Test func manuallyInsertedGeneratedStopReusesUnaffectedLegs() async throws {
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        let original = [0.0, 100, 200, 300].map {
            planner.addWaypoint(at: Self.point($0).clCoordinate)
        }
        await planner.updateRoute()
        #expect(requests.count == 3)
        let first = planner.legs[0].key
        let last = planner.legs[2].key
        let inserted = try #require(planner.insertGeneratedRouteStop(at: Self.point(150).clCoordinate,
                                                                      title: "Extra stop"))
        #expect(planner.waypointIDs == [original[0], original[1], inserted, original[2], original[3]])
        #expect(!planner.hasCompleteRoute)
        requests.removeAll()
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        #expect(requests == [LegKey(from: original[1], to: inserted), LegKey(from: inserted, to: original[2])])
        #expect(planner.legs.first?.key == first)
        #expect(planner.legs.last?.key == last)
        #expect(planner.insertGeneratedRouteStop(at: Self.point(150).clCoordinate, title: nil) == nil)
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.map(\.waypointID) == planner.waypointIDs)
    }

    @Test func movingManualStopKeepsIdentityAndRebuildsIncidentLegs() async throws {
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        let origin = planner.addWaypoint(at: Self.point(0).clCoordinate, title: "Origin")
        let stop = planner.selectManualWaypoint(at: Self.point(100).clCoordinate, title: "Gallery")
        let end = planner.selectManualWaypoint(at: Self.point(200).clCoordinate, title: "Terminus")
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        planner.updateWaypointNames(id: stop, title: "Gallery", overrides: ["fr": "Musée"])
        let previousID = planner.routeTaskID
        let target = Self.point(100).offset(eastMeters: 100, northMeters: 0)
        #expect(planner.relocateManualWaypoint(id: stop, to: target.clCoordinate))
        #expect(planner.routeTaskID != previousID)
        #expect(!planner.hasCompleteRoute)
        #expect(planner.waypointIDs == [origin, stop, end])
        #expect(planner.waypoints[1].title == "Gallery")
        #expect(planner.waypoints[1].names["fr"] == "Musée")
        #expect(!planner.relocateManualWaypoint(id: stop, to: Self.point(0).clCoordinate))
        requests.removeAll()
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        #expect(requests.contains(LegKey(from: origin, to: stop)))
        #expect(requests.contains(LegKey(from: stop, to: end)))
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.map(\.waypointID) == [origin, stop, end])
        #expect(GeoCoordinate(planner.waypoints[1].coordinate).distance(to: target) < 1)
    }

    @Test func movingLoadedStopCanRestoreSavedAlignment() async throws {
        let fixture = Self.fixedGeometryFixture()
        let route = SavedRoute(routeNumber: fixture.routeNumber, name: fixture.name, color: fixture.color,
                               waypoints: fixture.waypoints, polyline: fixture.polyline,
                               manualRoadSnapping: false, drivingLegs: fixture.drivingLegs)
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        planner.loadSavedRoute(route)
        let original = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        let stop = planner.waypoints[1]
        let target = Self.point(100).offset(eastMeters: 100, northMeters: 0)

        #expect(planner.relocateManualWaypoint(id: stop.id, to: target.clCoordinate, snapToRoad: false))
        #expect(planner.loadedPreset?.id == route.id)
        #expect(planner.savedRoute == nil)
        #expect(planner.waypointIDs == route.waypoints.map(\.id))
        #expect(planner.waypoints[1].title == stop.title)

        await planner.updateRoute()
        #expect(requests == [LegKey(from: route.waypoints[0].id, to: stop.id),
                             LegKey(from: stop.id, to: route.waypoints[2].id)])
        #expect(GeoCoordinate(planner.waypoints[1].coordinate).distance(to: target) < 1)

        planner.undoWaypointEdit()
        let restored = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(restored.geometry == original.geometry)
        #expect(planner.savedRoute?.id == route.id)
    }

    @Test func manualMapSelectionsAppendInTapOrderUnlessExplicitlyEditing() {
        let planner = RouteViewModel()
        let origin = planner.addWaypoint(at: Self.point(0).clCoordinate, title: "Origin")
        let first = planner.selectManualWaypoint(at: Self.point(100).clCoordinate, title: "First")
        #expect(planner.waypointIDs == [origin, first])
        let second = planner.selectManualWaypoint(at: Self.point(200).clCoordinate, title: "Second")
        let third = planner.selectManualWaypoint(at: Self.point(300).clCoordinate, title: "Third")
        #expect(planner.waypointIDs == [origin, first, second, third])
        let extra = planner.selectManualWaypoint(at: Self.point(250).clCoordinate, title: "Extra",
                                                 insertBeforeDestination: true)
        #expect(planner.waypointIDs == [origin, first, second, extra, third])
        let replacement = planner.selectManualWaypoint(at: Self.point(400).clCoordinate, title: "Replacement",
                                                       replaceDestination: true)
        #expect(planner.waypointIDs == [origin, first, second, extra, replacement])
    }

    @Test(arguments: [false, true])
    func loadedPresetRemainsEditableAfterStructuralChanges(manual: Bool) async throws {
        let fixture = Self.fixedGeometryFixture()
        let route = SavedRoute(routeNumber: fixture.routeNumber, name: fixture.name, color: fixture.color,
                               waypoints: fixture.waypoints, polyline: fixture.polyline,
                               manualRoadSnapping: manual, drivingLegs: fixture.drivingLegs)
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        planner.loadSavedRoute(route)
        let original = planner.waypointIDs
        #expect(planner.hasCompleteRoute)

        planner.removeWaypoints(at: IndexSet([0, 2]))
        #expect(planner.waypointIDs == original)
        planner.removeWaypoint(planner.waypoints[1])
        #expect(planner.loadedPreset?.id == route.id)
        #expect(planner.savedRoute == nil)
        #expect(planner.waypointIDs == [original[0], original[2]])
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)

        let newStop = try #require(planner.editLoadedPreset(at: CLLocationCoordinate2D(latitude: Self.point(80).latitude, longitude: Self.point(80).longitude),
                                                            title: "Extra stop", replacingDestination: false))
        #expect(planner.waypointIDs == [original[0], newStop, original[2]])
        let end = try #require(planner.editLoadedPreset(at: CLLocationCoordinate2D(latitude: Self.point(300).latitude, longitude: Self.point(300).longitude),
                                                        title: "New terminus", replacingDestination: true))
        #expect(planner.waypointIDs == [original[0], newStop, end])
        #expect(planner.loadedPreset?.waypoints.map(\.id) == original)
        #expect(!planner.hasCompleteRoute)
        await planner.updateRoute()
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.map(\.waypointID) == [original[0], newStop, end])

        planner.loadSavedRoute(route)
        #expect(planner.waypointIDs == original)
        #expect(planner.savedRoute?.id == route.id)
        planner.resetDraft(defaultStart: nil)
        #expect(planner.loadedPreset == nil)
    }

    @Test func fixedGeometryRefreshRejectsAlternativeRoadAndAcceptsMatchingTimes() async throws {
        let route = Self.fixedGeometryFixture()
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            if start.id == route.waypoints[0].id {
                // A faster but different road: must not replace the saved leg or its ETA.
                return Self.leg(from: start, to: end, travelTime: 10)
            }
            let original = try #require(route.drivingLegs[1].restore())
            return DrivingLeg(key: original.key, polyline: original.polyline,
                              distance: original.distance, travelTime: 90)
        }
        planner.loadSavedRoute(route)
        let before = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        await planner.refreshRoute()
        let after = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(requests == 2)
        #expect(before.geometry == after.geometry)
        #expect(planner.legs.map(\.travelTime) == [60, 90])
        #expect(after.stops.map(\.baselineOffset) == [0, 60, 150])
        #expect(planner.saveMessage?.contains("previous travel times") == true)
        #expect(planner.routeRefreshError == nil)
    }

    @Test func fixedGeometryRemainsUsableWhenDirectionsFail() async throws {
        let route = Self.fixedGeometryFixture()
        let planner = RouteViewModel { _, _ in throw URLError(.notConnectedToInternet) }
        planner.loadSavedRoute(route)
        await planner.refreshRoute()
        #expect(planner.hasCompleteRoute)
        #expect(planner.legs.map { SavedDrivingLeg($0) } == route.drivingLegs)
        #expect(planner.routeRefreshError == nil)
    }

    @Test func editorRecalculatesAutomaticStopsButKeepsSelectedWaypointsAndStopovers() async throws {
        let selectedID = UUID()
        let stopoverID = UUID()
        let sharedWaypointID = UUID()
        let points = [
            MapWaypoint(coordinate: Self.point(0).clCoordinate, title: "Start"),
            MapWaypoint(id: selectedID, coordinate: Self.point(100).clCoordinate, title: "Selected",
                        names: ["fr": "Point choisi"], managedWaypointID: sharedWaypointID),
            MapWaypoint(id: stopoverID, coordinate: Self.point(200).clCoordinate, title: "Stopover",
                        plannedDwellSeconds: 300, isSelected: false),
            MapWaypoint(coordinate: Self.point(300).clCoordinate, title: "Generated", isSelected: false),
            MapWaypoint(coordinate: Self.point(400).clCoordinate, title: "Terminus")
        ]
        let originalLegs = zip(points, points.dropFirst()).map { SavedDrivingLeg(Self.leg(from: $0, to: $1)) }
        let route = SavedRoute(routeNumber: "19A", name: "Branch", color: .blue, waypoints: points.map { point in
            SavedWaypoint(id: point.id, coordinate: point.coordinate, title: point.title,
                          travelTimeFromPrevious: nil, estimatedArrival: nil, names: point.names,
                          plannedDwellSeconds: point.plannedDwellSeconds,
                          managedWaypointID: point.managedWaypointID, isSelected: point.isSelected)
        }, polyline: points.map { SavedCoordinate($0.coordinate) }, drivingLegs: originalLegs,
           automaticOptions: AutomaticRouteOptions(mode: .regular, stopInterval: 1_000, tripHours: 2))

        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            let leg = Self.leg(from: start, to: end, travelTime: 180)
            requests.append(leg.key)
            return leg
        }
        planner.loadSavedRoute(route)
        let kept = [points[0].id, selectedID, stopoverID, points[4].id]

        #expect(await planner.recalculateEditedRoute())
        #expect(planner.waypointIDs == kept)
        #expect(requests == zip(kept, kept.dropFirst()).map { LegKey(from: $0, to: $1) })
        #expect(planner.waypoints[1].names["fr"] == "Point choisi")
        #expect(planner.waypoints[1].managedWaypointID == sharedWaypointID)
        #expect(planner.waypoints[2].plannedDwellSeconds == 300)
        #expect(planner.estimatedLegTime(at: 2) == 180)
        #expect(planner.loadedPreset?.id == route.id)
        #expect(planner.savedRoute == nil)

        planner.undoWaypointEdit()
        #expect(planner.waypointIDs == points.map(\.id))
        #expect(planner.legs.map(SavedDrivingLeg.init) == originalLegs)
    }

    @Test func failedEditorRecalculationKeepsSavedAlignment() async {
        let route = Self.fixedGeometryFixture()
        let planner = RouteViewModel { _, _ in throw URLError(.notConnectedToInternet) }
        planner.loadSavedRoute(route)

        #expect(await !planner.recalculateEditedRoute())
        #expect(planner.waypointIDs == route.waypoints.map(\.id))
        #expect(planner.legs.map(SavedDrivingLeg.init) == route.drivingLegs)
        #expect(planner.savedRoute?.id == route.id)
        #expect(!planner.isRefreshingRoute)
    }

    @Test func legacyAndReverseRoutesRequestDirections() async throws {
        let route = Self.fixedGeometryFixture()
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        planner.loadSavedRoute(route)
        await planner.reverseEditedRoute()
        #expect(requests == 2)
        #expect(planner.waypointIDs == Array(route.waypoints.map(\.id).reversed()))
        #expect(planner.hasCompleteRoute)

        let legacy = SavedRoute(routeNumber: "L", name: "Legacy", color: .blue,
                                waypoints: route.waypoints, polyline: route.polyline)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        json.removeValue(forKey: "drivingLegs")
        let decoded = try JSONDecoder().decode(SavedRoute.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.drivingLegs.isEmpty)
        requests = 0
        planner.loadSavedRoute(decoded)
        await planner.updateRoute()
        #expect(requests == 2)
        #expect(planner.hasCompleteRoute)
    }

    private static func fixedGeometryFixture() -> SavedRoute {
        let a = MapWaypoint(coordinate: point(0).clCoordinate, title: "A")
        let b = MapWaypoint(coordinate: point(100).clCoordinate, title: "B")
        let c = MapWaypoint(coordinate: point(200).clCoordinate, title: "C")
        let legs = [
            leg(from: a, to: b, coordinates: [point(0), point(50).offset(eastMeters: 30, northMeters: 0), point(100)]),
            leg(from: b, to: c)
        ]
        let waypoints = [a, b, c].enumerated().map { index, waypoint in
            SavedWaypoint(id: waypoint.id, coordinate: waypoint.coordinate, title: waypoint.title,
                          travelTimeFromPrevious: index == 0 ? nil : 60,
                          estimatedArrival: epoch.addingTimeInterval(Double(index) * 60))
        }
        return SavedRoute(routeNumber: "T", name: "Fixed geometry", color: .blue,
                          waypoints: waypoints, polyline: [a, b, c].map { SavedCoordinate($0.coordinate) },
                          manualRoadSnapping: true, drivingLegs: legs.map { SavedDrivingLeg($0) })
    }

    @Test func manualAppendCorrectsPreviousStopAndPreservesEarlierLegs() async throws {
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        let a = planner.addWaypoint(at: Self.point(0).clCoordinate, title: "A", snapToRoad: true)
        let b = planner.addWaypoint(at: Self.point(100).offset(eastMeters: 20, northMeters: 0).clCoordinate,
                                    title: "B", snapToRoad: true)
        await planner.updateRoute()
        #expect(requests == [LegKey(from: a, to: b)])
        #expect(planner.hasCompleteRoute)

        let c = planner.addWaypoint(at: Self.point(200).clCoordinate, title: "C", snapToRoad: true)
        await planner.updateRoute()
        #expect(requests == [LegKey(from: a, to: b), LegKey(from: a, to: c)])
        #expect(planner.hasCompleteRoute)
        #expect(GeoCoordinate(planner.waypoints[1].coordinate).distance(to: Self.point(100)) < 1)
        #expect(planner.waypoints[1].title == "B")
        let firstLeg = try #require(planner.legs.first)
        #expect(abs(planner.totalTravelTime - 60) < 0.01)

        let d = planner.addWaypoint(at: Self.point(300).clCoordinate, title: "D", snapToRoad: true)
        await planner.updateRoute()
        #expect(requests.last == LegKey(from: b, to: d))
        #expect(requests.count == 3)
        #expect(planner.legs.first?.polyline === firstLeg.polyline)
        #expect(planner.waypointIDs == [a, b, c, d])
        #expect(planner.hasCompleteRoute)
        let snapshot = try planner.navigationSnapshot()
        #expect(snapshot.stops.count == 4)
        #expect(abs(snapshot.geometry.totalLength - 300) < 2)
    }

    @Test func manualDistantStopRetainsDetourAndReusesIncomingLeg() async throws {
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        let a = planner.addWaypoint(at: Self.point(0).clCoordinate, snapToRoad: true)
        let tap = Self.point(100).offset(eastMeters: 90, northMeters: 0)
        let b = planner.addWaypoint(at: tap.clCoordinate, snapToRoad: true)
        await planner.updateRoute()
        let incoming = try #require(planner.legs.first)
        let c = planner.addWaypoint(at: Self.point(200).clCoordinate, snapToRoad: true)
        await planner.updateRoute()
        #expect(requests == [LegKey(from: a, to: b), LegKey(from: a, to: c), LegKey(from: b, to: c)])
        #expect(planner.legs.first?.polyline === incoming.polyline)
        #expect(GeoCoordinate(planner.waypoints[1].coordinate).distance(to: tap) < 0.01)
        #expect(planner.hasCompleteRoute)
    }

    @Test func manualInsertionBeforeDestinationReusesUnaffectedPrefix() async throws {
        var requests: [LegKey] = []
        let planner = RouteViewModel { start, end in
            requests.append(LegKey(from: start.id, to: end.id))
            return Self.leg(from: start, to: end)
        }
        let a = planner.addWaypoint(at: Self.point(0).clCoordinate, snapToRoad: true)
        let b = planner.addWaypoint(at: Self.point(100).clCoordinate, snapToRoad: true)
        let c = planner.addWaypoint(at: Self.point(200).clCoordinate, snapToRoad: true)
        let d = planner.addWaypoint(at: Self.point(400).clCoordinate, snapToRoad: true)
        await planner.updateRoute()
        let first = try #require(planner.legs.first)
        let e = planner.addWaypoint(at: Self.point(300).offset(eastMeters: 15, northMeters: 0).clCoordinate,
                                    snapToRoad: true)
        planner.moveWaypoints(from: IndexSet(integer: 4), to: 3)
        await planner.updateRoute()
        #expect(planner.waypointIDs == [a, b, c, e, d])
        #expect(planner.legs.first?.polyline === first.polyline)
        #expect(GeoCoordinate(planner.waypoints[3].coordinate).distance(to: Self.point(300)) < 1)
        #expect(planner.hasCompleteRoute)
        #expect(try planner.navigationSnapshot().stops.count == 5)
    }

    @Test func startsThroughMainPlannerWithRefreshedSnapshot() async throws {
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end, travelTime: requests <= 2 ? 60 : 90)
        }
        for (index, north) in [0.0, 100, 200].enumerated() {
            planner.addWaypoint(at: Self.point(north).clCoordinate, title: "Waypoint \(index)")
        }
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        #expect(planner.navigationSnapshotValidationError == nil)

        let source = TestLocationSource()
        var matcherGeometry: RouteGeometry?
        let now = Self.epoch
        let session = DriveSessionModel(now: { now }) { liveGPS, geometry in
            #expect(!liveGPS)
            matcherGeometry = geometry
            return source
        }
        defer { session.stopDrive() }
        let snapshot = try await planner.prepareDrive(in: session, liveGPS: false, plannedDeparture: Self.epoch)

        #expect(requests == 4)
        #expect(session.isDriving)
        #expect(session.snapshot == snapshot)
        #expect(matcherGeometry == snapshot.geometry)
        #expect(snapshot.waypoints.map(\.id) == planner.waypointIDs)
        #expect(snapshot.geometry.vertices.count == 3)
        #expect(snapshot.stops.map(\.baselineOffset) == [0, 90, 180])
        #expect(snapshot.plannedDeparture == Self.epoch)
        #expect(session.progress == nil)

        try await deliver(Self.fix(at: 40, on: snapshot.geometry), from: source, to: session)
        let match = try #require(session.latest?.match)
        #expect(abs(match.chainage - 40) < 0.5)
        #expect(session.nextStop?.waypointID == planner.waypointIDs[1])
    }

    @Test func intervalRouteStartsWithoutNewDirectionsAndPreservesTheMapKitEstimate() async throws {
        let planner = RouteViewModel { start, end in
            Issue.record("Interval routes should reuse the initial directions")
            return Self.leg(from: start, to: end)
        }
        let geometry = RouteGeometry(vertices: [Self.point(0), Self.point(175), Self.point(350)], legEndVertexIndices: [])
        let start = MapWaypoint(coordinate: Self.point(0).clCoordinate, title: "Start")
        let end = MapWaypoint(coordinate: Self.point(350).clCoordinate, title: "Destination")
        let section = RouteViewModel.AutomaticSection(start: start, end: end,
            leg: Self.leg(from: start, to: end, coordinates: geometry.vertices, travelTime: 350), geometry: geometry)
        planner.installIntervalRoute(sections: [section], stopInterval: 100, stopMode: .regular, tripHours: 2,
                                     generatedLimit: StopPlacementService.maximumStops - 2, expressMode: false)
        await planner.updateRoute()
        let session = Self.makeReplaySession(using: TestLocationSource())
        defer { session.stopDrive() }
        let snapshot = try await planner.prepareDrive(in: session, liveGPS: false, plannedDeparture: Self.epoch)

        #expect(snapshot.waypoints.count == 4)
        #expect(snapshot.waypoints.first?.id == start.id)
        #expect(snapshot.waypoints.last?.id == end.id)
        #expect(snapshot.geometry.vertices.contains(Self.point(175)))
        #expect(abs(snapshot.stops[1].baselineOffset - 100) < 0.5)
        #expect(abs(snapshot.stops[2].baselineOffset - 200) < 0.5)
        #expect(abs((snapshot.stops.last?.baselineOffset ?? 0) - 350) < 0.5)
        #expect(session.snapshot == snapshot)
    }

    @Test func intervalStopsRestartFromEachSelectedWaypoint() throws {
        let anchors = [0.0, 250, 550].enumerated().map { index, north in
            MapWaypoint(coordinate: Self.point(north).clCoordinate, title: "Anchor \(index)")
        }
        let sections = zip(anchors, anchors.dropFirst()).map { start, end in
            RouteViewModel.AutomaticSection(start: start, end: end, leg: Self.leg(from: start, to: end),
                geometry: RouteGeometry(vertices: [GeoCoordinate(start.coordinate), GeoCoordinate(end.coordinate)],
                                        legEndVertexIndices: []))
        }
        let planner = RouteViewModel()
        planner.installIntervalRoute(sections: sections, stopInterval: 100, stopMode: .regular, tripHours: 2,
                                     generatedLimit: 48, expressMode: false)
        let snapshot = try planner.navigationSnapshot()
        #expect(snapshot.waypoints.first?.id == anchors[0].id)
        #expect(snapshot.waypoints[2].id == anchors[1].id)
        #expect(snapshot.waypoints.last?.id == anchors[2].id)
        #expect(abs(snapshot.stops[1].chainage - 100) < 0.5)
        #expect(abs(snapshot.stops[3].chainage - 350) < 0.5)
    }

    @Test func automaticGenerationKeepsAllFortyEightSelectedWaypointsAndReusesTheirLegs() async throws {
        let points = (0...49).map { index in
            let name = "Point \(index)"
            return MapWaypoint(coordinate: Self.point(Double(index * 100)).clCoordinate,
                               title: name, names: ["en": name])
        }
        var requested: [LegKey] = []
        let planner = RouteViewModel { start, end in
            let leg = Self.leg(from: start, to: end)
            requested.append(leg.key)
            return leg
        }
        let interval = await planner.generateAutomaticRoute(from: points[0], through: Array(points[1..<49]), to: points[49],
            stopInterval: 100, expressMode: false, stopMode: .regular, tripHours: 2, skipModePrompt: true) { preview in
            #expect(preview.waypointIDs == points.map(\.id))
        }
        #expect(interval == 100)
        await planner.updateRoute()
        #expect(requested == zip(points, points.dropFirst()).map { LegKey(from: $0.id, to: $1.id) })
        let snapshot = try planner.navigationSnapshot()
        #expect(snapshot.waypoints.map(\.id) == points.map(\.id))
    }

    @Test func startingInCalculatedMinuteKeepsLegsAndStopETAs() async throws {
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        planner.addWaypoint(at: Self.point(0).clCoordinate)
        planner.addWaypoint(at: Self.point(100).clCoordinate)
        await planner.updateRoute()
        let start = try #require(planner.estimatedArrival(at: 0))
        let end = try #require(planner.estimatedArrival(at: 1))
        let minute = try #require(Calendar.current.dateInterval(of: .minute, for: start))
        let session = DriveSessionModel { _, _ in TestLocationSource() }
        defer { session.stopDrive() }
        let snapshot = try await planner.prepareDrive(in: session, liveGPS: false,
                                                      plannedDeparture: minute.end.addingTimeInterval(-0.001))
        #expect(requests == 1)
        #expect(snapshot.plannedDeparture == start)
        #expect(snapshot.stops.last?.baselineArrival == end)
    }

    @Test func incompletePlannerRouteDoesNotOpenLocationSource() async throws {
        let planner = RouteViewModel()
        planner.addWaypoint(at: Self.point(0).clCoordinate)
        planner.addWaypoint(at: Self.point(100).clCoordinate)
        let session = Self.unexpectedSession()

        await #expect(throws: RouteSnapshotConversionError.incompleteRoute) {
            try await planner.prepareDrive(in: session, liveGPS: false)
        }
        #expect(!planner.hasCompleteRoute)
        #expect(session.state == .idle)
        #expect(session.snapshot == nil)
    }

    @Test func disconnectedLegsCannotStartDrive() async throws {
        let planner = RouteViewModel { start, end in
            let points = end.title == "Destination" ? [Self.point(600), Self.point(700)] : nil
            return Self.leg(from: start, to: end, coordinates: points)
        }
        planner.addWaypoint(at: Self.point(0).clCoordinate)
        planner.addWaypoint(at: Self.point(100).clCoordinate)
        planner.addWaypoint(at: Self.point(200).clCoordinate, title: "Destination")
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        #expect(planner.navigationSnapshotValidationError?.contains("disconnected") == true)
        let session = Self.unexpectedSession()

        await #expect(throws: RouteSnapshotConversionError.self) {
            try await planner.prepareDrive(in: session, liveGPS: false)
        }
        #expect(session.state == .idle)
        #expect(session.snapshot == nil)
    }

    @Test func failedRefreshCannotStartWithCachedLegs() async throws {
        var shouldFail = false
        let planner = RouteViewModel { start, end in
            if shouldFail { throw MKError(.directionsNotFound) }
            return Self.leg(from: start, to: end)
        }
        planner.addWaypoint(at: Self.point(0).clCoordinate)
        planner.addWaypoint(at: Self.point(100).clCoordinate)
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        shouldFail = true
        let session = Self.unexpectedSession()

        await #expect(throws: DrivePreparationError.self) {
            try await planner.prepareDrive(in: session, liveGPS: false, plannedDeparture: Self.epoch)
        }
        #expect(planner.hasCompleteRoute)
        #expect(planner.routeRefreshError != nil)
        #expect(session.state == .idle)
    }

    @Test func routeChangedDuringRefreshDoesNotStartDrive() async throws {
        var onLegRequest: (() -> Void)?
        let planner = RouteViewModel { start, end in
            onLegRequest?()
            return Self.leg(from: start, to: end)
        }
        planner.addWaypoint(at: Self.point(0).clCoordinate)
        planner.addWaypoint(at: Self.point(100).clCoordinate)
        await planner.updateRoute()
        #expect(planner.hasCompleteRoute)
        onLegRequest = { [weak planner] in planner?.removeAll() }
        let session = Self.unexpectedSession()

        await #expect(throws: DrivePreparationError.routeChanged) {
            try await planner.prepareDrive(in: session, liveGPS: false, plannedDeparture: Self.epoch)
        }
        #expect(session.state == .idle)
        #expect(session.snapshot == nil)
    }

    @Test func invalidSnapshotIsRejectedBeforeReplacingAnActiveSession() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let activeSession = DriveSessionModel { _, _ in source }
        defer { activeSession.stopDrive() }
        try activeSession.startDrive(snapshot: snapshot, liveGPS: false)
        try await eventually { source.activity.fixStarts == 1 }
        let otherSession = Self.unexpectedSession()

        let invalidGeometry = RouteGeometry(vertices: [Self.point(0), Self.point(0)], legEndVertexIndices: [1])
        let invalidBoundaries = RouteGeometry(vertices: snapshot.geometry.vertices, legEndVertexIndices: [1, 2, 99])
        let invalidStop = StopPlan(waypointID: snapshot.waypoints[1].id, index: 99,
                                   chainage: snapshot.stops[1].chainage, baselineOffset: 60,
                                   baselineArrival: Self.epoch.addingTimeInterval(60))
        var invalidStops = snapshot.stops
        invalidStops[1] = invalidStop

        for (geometry, stops, error) in [
            (invalidGeometry, snapshot.stops, RouteSnapshotConversionError.invalidMergedGeometry),
            (invalidBoundaries, snapshot.stops, .invalidLegBoundaries),
            (snapshot.geometry, invalidStops, .invalidStopPlan(index: 1))
        ] {
            let invalidSnapshot = RouteSnapshot(plannedDeparture: snapshot.plannedDeparture,
                                                waypoints: snapshot.waypoints, legs: snapshot.legs,
                                                geometry: geometry, stops: stops, warnings: [])
            #expect(throws: error) { try otherSession.startDrive(snapshot: invalidSnapshot, liveGPS: false) }
        }
        #expect(otherSession.state == .idle)
        #expect(otherSession.snapshot == nil)
        #expect(activeSession.isDriving)
        #expect(source.activity.fixCancellations == 0)
    }

    @Test func midRouteStartRecalibratesScheduleOnlyOnce() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let session = Self.makeReplaySession(using: source)
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        let start = Self.epoch.addingTimeInterval(300)
        try await deliver(Self.fix(at: 150, on: snapshot.geometry, timestamp: start),
                          from: source, to: session)
        let progress = try #require(session.progress)
        let planned = try #require(snapshot.plannedArrival(at: progress))
        let offset = start.timeIntervalSince(planned)
        #expect(abs(session.scheduleOffset - offset) < 0.01)
        #expect(session.scheduleDeviation(at: progress, timestamp: start) == 0)
        #expect(session.nextStop == snapshot.stops[2])

        let destination = try #require(snapshot.stops.last)
        #expect(session.calibratedArrival(destination.baselineArrival) ==
                destination.baselineArrival.addingTimeInterval(offset))

        let later = start.addingTimeInterval(10)
        try await deliver(Self.fix(at: 160, on: snapshot.geometry, timestamp: later),
                          from: source, to: session)
        let nextProgress = try #require(session.progress)
        let nextPlanned = try #require(snapshot.plannedArrival(at: nextProgress))
        #expect(session.scheduleOffset == offset)
        #expect(session.scheduleDeviation(at: nextProgress, timestamp: later) ==
                later.timeIntervalSince(nextPlanned.addingTimeInterval(offset)))
    }

    @Test func originStartPreservesOriginalTimetable() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let session = Self.makeReplaySession(using: source)
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)
        try await deliver(Self.fix(at: 0, on: snapshot.geometry), from: source, to: session)
        #expect(session.scheduleOffset == 0)
        #expect(session.calibratedArrival(snapshot.plannedDeparture) == snapshot.plannedDeparture)
    }

    @Test func followsStopsAndCalculatesRemainingDistances() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let session = Self.makeReplaySession(using: source)
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        for chainage in stride(from: 0.0, through: 240, by: 10) {
            try await deliver(Self.fix(at: chainage, on: snapshot.geometry), from: source, to: session)
            let progress = try #require(session.progress)
            let remaining = try #require(session.remainingDistance)
            #expect(abs(progress - chainage) < 0.5)
            #expect(abs(remaining - (snapshot.geometry.totalLength - chainage)) < 0.5)

            let expectedStop = snapshot.stops[chainage < 100 ? 1 : chainage < 200 ? 2 : 3]
            let nextStop = try #require(session.nextStop)
            #expect(nextStop == expectedStop)
            let distanceToNext = try #require(session.remainingDistance(to: nextStop))
            #expect(abs(distanceToNext - (expectedStop.chainage - chainage)) < 0.5)
        }
        #expect(session.remainingDistance(to: snapshot.stops[1]) == 0)
    }

    @Test func directRouteUsesDestinationAsNextStopAndClearsItOnArrival() async throws {
        let snapshot = try await Self.makeSnapshot(northings: [0, 100])
        let source = TestLocationSource()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = RouteDatabase(databaseURL: directory.appendingPathComponent("network.sqlite3"),
                                     legacyRoutesURL: directory.appendingPathComponent("routes.json"),
                                     legacySnapshotURL: directory.appendingPathComponent("plan.json"))
        let reference = Self.epoch
        let session = DriveSessionModel(history: DriveHistoryStore(database: database), playback: TestAnnouncementPlayback(),
                                        now: { reference }, sourceFactory: { _, _ in source })
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)
        let run = try #require(session.activeHistoryTripID)
        #expect(session.nextStop(after: 0)?.waypointID == snapshot.waypoints.last?.id)

        let destination = try #require(snapshot.stops.last)
        for chainage in stride(from: 0.0, through: 80, by: 10) {
            try await deliver(Self.fix(at: chainage, on: snapshot.geometry), from: source, to: session)
            #expect(session.nextStop == destination)
        }
        let nearbyRoad = Self.fix(at: destination.chainage, on: snapshot.geometry, east: 20,
                                  timestamp: reference.addingTimeInterval(10))
        try await deliver(nearbyRoad, from: source, to: session)
        #expect(session.state == .driving)

        let lastFix = Self.fix(at: destination.chainage, on: snapshot.geometry,
                               timestamp: reference.addingTimeInterval(13))
        try await deliver(lastFix, from: source, to: session)
        #expect(session.state == .arrived)
        #expect(!session.isDriving)
        #expect(session.arrivedAt == lastFix.timestamp)
        #expect(session.lastReliableProgress == snapshot.geometry.totalLength)
        #expect(session.nextStop == nil)
        #expect(session.displayNextStop == nil)
        try await eventually { source.activity.fixCancellations == 1 }
        source.send(Self.fix(at: 50, on: snapshot.geometry, east: 100,
                             timestamp: reference.addingTimeInterval(100)))
        #expect(session.rawFix == lastFix)
        let trip = try TripHistoryStore(database: database).detail(id: run)
        #expect(trip.summary.reason == "destination_reached")
        #expect(trip.visits.last?.observedAt == lastFix.timestamp)
    }

    @Test(arguments: [true, false])
    func terminusPlaybackCompletesArrivalOnlyOnSuccess(_ completed: Bool) async throws {
        let snapshot = try await Self.makeSnapshot(northings: [0, 100])
        let source = TestLocationSource()
        let playback = TestAnnouncementPlayback()
        let clock = TestClock(now: Self.epoch)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = RouteDatabase(databaseURL: directory.appendingPathComponent("network.sqlite3"),
                                     legacyRoutesURL: directory.appendingPathComponent("routes.json"),
                                     legacySnapshotURL: directory.appendingPathComponent("plan.json"))
        let session = DriveSessionModel(history: DriveHistoryStore(database: database), playback: playback,
                                        now: { clock.now }, lookupQuebec: { _ in false }) { _, _ in source }
        session.announcementContent.order = .englishFirst
        session.announcementContent.templates = [
            AnnouncementMessage.welcome.textKey("en"): "Welcome aboard.",
            AnnouncementMessage.next.textKey("en"): "Next stop."
        ]
        defer { session.stopDrive() }

        try session.startDrive(snapshot: snapshot)
        let run = try #require(session.activeHistoryTripID)
        clock.advance(by: 7)
        let approach = Self.fix(at: 70, on: snapshot.geometry, timestamp: clock.now)
        try await deliver(approach, from: source, to: session)
        try await eventually { playback.starts == 1 }
        #expect(playback.spoken.first?.prefix(2).map(\.text) == ["Welcome aboard.", "Next stop."])
        #expect(session.state == .driving)
        #expect(try #require(session.remainingDistance) > 10)

        clock.advance(by: 4)
        let finish = try #require(playback.finish)
        finish(completed)
        let trip = try TripHistoryStore(database: database).detail(id: run)
        if completed {
            #expect(session.state == .arrived)
            #expect(session.arrivedAt == clock.now)
            #expect(session.rawFix == approach)
            #expect(session.lastReliableProgress == snapshot.geometry.totalLength)
            #expect(session.nextStop == nil)
            #expect(playback.starts == 1)
            #expect(trip.summary.reason == "destination_reached")
            #expect(trip.visits.last?.observedAt == clock.now)
            try await eventually { source.activity.fixCancellations == 1 }
        } else {
            #expect(session.state == .driving)
            #expect(session.arrivedAt == nil)
            #expect(trip.visits.last?.observedAt == nil)
        }
    }

    @Test(arguments: [120.0, -180.0, 720.0])
    func layoverUsesAdjustedDwellAndRequiresMovementToDepart(_ delay: TimeInterval) async throws {
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end, travelTime: 600) }
        for north in [0.0, 100, 300] { planner.addWaypoint(at: Self.point(north).clCoordinate) }
        planner.updateWaypointNames(id: planner.waypoints[1].id, title: "Rest area", overrides: [:],
                                    plannedDwellSeconds: 900)
        await planner.updateRoute()
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        let stop = snapshot.stops[1]
        let source = TestLocationSource()
        let playback = TestAnnouncementPlayback()
        let clock = TestClock(now: Self.epoch)
        let session = DriveSessionModel(playback: playback, now: { clock.now }, lookupQuebec: { _ in false }) { _, _ in source }
        session.announcementContent.order = .englishFirst
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)

        func move(to chainage: Double, east: Double = 0, speed: Double, at date: Date) async throws {
            clock.advance(by: date.timeIntervalSince(clock.now))
            var fix = Self.fix(at: chainage, on: snapshot.geometry, east: east, timestamp: date)
            fix.speed = speed
            fix.speedAccuracy = 1
            try await deliver(fix, from: source, to: session)
        }
        let arrival = stop.baselineArrival.addingTimeInterval(delay)
        try await move(to: 0, speed: 0, at: Self.epoch)
        try await move(to: stop.chainage - 20, speed: 8, at: arrival.addingTimeInterval(-4))
        #expect(session.activeStopover == nil)
        try await move(to: stop.chainage, east: 32, speed: 0, at: arrival)
        #expect(session.activeStopover?.id == stop.id)
        #expect(session.stopoverDeparture == stop.baselineDeparture)

        let remaining = stop.baselineDeparture.timeIntervalSince(arrival)
        let hasLayoverAnnouncement = remaining >= 300
        if hasLayoverAnnouncement {
            try await eventually { playback.starts == 1 }
            let minutes = Int(remaining / 60)
            #expect(playback.spoken.first?.map(\.text) == [
                "This vehicle will layover for \(minutes) minutes.",
                "Ce véhicule fera une escale de \(minutes) minutes."
            ])
            playback.finish?(true)
        }

        for second in 1...6 {
            try await move(to: stop.chainage + 8, east: 35, speed: 0, at: arrival.addingTimeInterval(Double(second)))
        }
        #expect(!session.isOffRoute)
        #expect(session.stopoverDeparture == stop.baselineDeparture)
        #expect(playback.starts == (hasLayoverAnnouncement ? 1 : 0))
        clock.advance(by: stop.baselineDeparture.addingTimeInterval(-30).timeIntervalSince(clock.now))
        try await eventually { playback.starts == (hasLayoverAnnouncement ? 2 : 1) }
        #expect(playback.spoken.last?.map(\.text) == [
            "This vehicle will depart shortly.", "Ce véhicule partira sous peu."
        ])
        playback.finish?(true)

        for second in 1...9 {
            try await move(to: stop.chainage + Double(second) * 8, speed: 8,
                           at: stop.baselineDeparture.addingTimeInterval(Double(second)))
        }
        #expect(session.activeStopover?.id == stop.id)
        try await move(to: stop.chainage + 80, speed: 8, at: stop.baselineDeparture.addingTimeInterval(10))
        #expect(session.activeStopover == nil)
        #expect(session.stopoverDeparture == nil)
        #expect(session.nextStop?.id == snapshot.stops.last?.id)
    }

    @Test func shortStopoverRequiresFiftyMetresOfProgressToDepart() async throws {
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        for north in [0.0, 100, 300] { planner.addWaypoint(at: Self.point(north).clCoordinate) }
        planner.updateWaypointNames(id: planner.waypoints[1].id, title: "Rest area", overrides: [:],
                                    plannedDwellSeconds: 120)
        await planner.updateRoute()
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        let stop = snapshot.stops[1]
        let source = TestLocationSource()
        let session = DriveSessionModel(playback: TestAnnouncementPlayback(), lookupQuebec: { _ in false }) { _, _ in source }
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        for distance in [0.0, 20, 40, 49] {
            try await deliver(Self.fix(at: stop.chainage + distance, on: snapshot.geometry), from: source, to: session)
            #expect(session.activeStopover?.id == stop.id)
        }
        try await deliver(Self.fix(at: stop.chainage + 51, on: snapshot.geometry), from: source, to: session)
        #expect(session.activeStopover == nil)
        #expect(session.nextStop?.id == snapshot.stops.last?.id)
    }

    @Test func lowConfidenceDoesNotPublishUnconfirmedProgress() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let session = Self.makeReplaySession(using: source)
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)
        try await deliver(Self.fix(at: 40, on: snapshot.geometry), from: source, to: session)
        let lastConfirmed = try #require(session.progress)

        let offRoute = Self.fix(at: 60, on: snapshot.geometry, east: 40)
        try await deliver(offRoute, from: source, to: session)
        #expect(session.latest?.match?.confidence == .low)
        #expect(session.signal == .good)
        #expect(session.progress == nil)
        #expect(session.remainingDistance == nil)
        #expect(session.nextStop == nil)
        #expect(session.lastReliableProgress == lastConfirmed)
        #expect(session.nextStop(after: lastConfirmed) == snapshot.stops[1])
    }

    @Test func watchdogDegradesThenLosesSignalAndRecoversOnNextFix() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let clock = TestClock(now: Self.epoch)
        let session = DriveSessionModel(now: { clock.now }) { _, _ in source }
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)
        #expect(session.state == .acquiringGPS)
        try await deliver(Self.fix(at: 0, on: snapshot.geometry), from: source, to: session)
        #expect(session.state == .driving)
        #expect(session.signal == .good)
        let lastConfirmed = try #require(session.progress)

        clock.advance(by: 5)
        try await eventually { session.signal == .degraded }
        #expect(session.progress == nil)

        clock.advance(by: 10)
        try await eventually { session.state == .signalLost }
        #expect(session.signal == .lost)
        #expect(session.progress == nil)
        #expect(session.lastReliableProgress == lastConfirmed)
        #expect(session.nextStop(after: lastConfirmed) == snapshot.stops[1])
        #expect(session.status.contains("GPS signal lost"))
        #expect(!session.status.contains("confirmed progress 0"))

        clock.advance(by: 1)
        try await deliver(Self.fix(at: 70, on: snapshot.geometry, timestamp: clock.now), from: source, to: session)
        #expect(session.state == .driving)
        #expect(session.signal == .good)
        let progress = try #require(session.progress)
        #expect(abs(progress - 70) < 1)
    }

    @Test(arguments: [LocationAuthorization.denied, .restricted])
    func permissionDenialEndsSessionAndCancelsStreams(authorization: LocationAuthorization) async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let session = DriveSessionModel { _, _ in source }
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)
        #expect(session.state == .acquiringGPS)
        try await eventually { source.activity.fixStarts == 1 && source.activity.authorizationStarts == 1 }

        source.authorize(authorization)
        try await eventually { session.state == .locationPermissionDenied(authorization) }
        try await eventually { source.activity.fixCancellations == 1 && source.activity.authorizationCancellations == 1 }
        #expect(!session.isDriving)
        #expect(session.rawFix == nil)
        #expect(session.progress == nil)
        #expect(session.status.contains(authorization == .denied ? "Settings" : "restricted"))
    }

    @Test func noFixTransitionsToAcquisitionTimeout() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let clock = TestClock(now: Self.epoch)
        let session = DriveSessionModel(acquisitionTimeout: 20, now: { clock.now }) { _, _ in source }
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)
        try await eventually { source.activity.fixStarts == 1 }

        clock.advance(by: 20)
        try await eventually { session.state == .locationUnavailable }
        try await eventually { source.activity.fixCancellations == 1 }
        #expect(!session.isDriving)
        #expect(session.status.contains("Could not acquire a GPS location"))
    }

    @Test func endDriveCancelsLocationAuthorizationAndWatchdogTasks() async throws {
        let snapshot = try await Self.makeSnapshot()
        let source = TestLocationSource()
        let watchdog = WatchdogProbe()
        let session = DriveSessionModel(waitForWatchdog: { try await watchdog.wait() }) { _, _ in source }
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot)
        try await eventually {
            source.activity.fixStarts == 1 && source.activity.authorizationStarts == 1 && watchdog.started
        }

        session.stopDrive()
        #expect(session.state == .finished)
        #expect(!session.isDriving)
        try await eventually {
            source.activity.fixCancellations == 1 && source.activity.authorizationCancellations == 1 && watchdog.cancelled
        }
        source.send(Self.fix(at: 40, on: snapshot.geometry))
        source.authorize(.denied)
        #expect(session.state == .finished)
        #expect(session.rawFix == nil)
        #expect(session.progress == nil)
    }

    @Test func repeatedStartAndEndDoNotDuplicateOrLeakSessions() async throws {
        let snapshot = try await Self.makeSnapshot()
        var sources: [TestLocationSource] = []
        let now = Self.epoch
        let session = DriveSessionModel(now: { now }) { _, _ in
            let source = TestLocationSource()
            sources.append(source)
            return source
        }
        defer { session.stopDrive() }

        // This session is ended before any of its tasks get to open a stream.
        try session.startDrive(snapshot: snapshot, liveGPS: false)
        session.stopDrive()
        for cycle in 1...3 {
            try session.startDrive(snapshot: snapshot, liveGPS: false)
            try session.startDrive(snapshot: snapshot, liveGPS: false)
            #expect(sources.count == cycle + 1)
            let source = try #require(sources.last)
            try await eventually { source.activity.fixStarts == 1 && source.activity.authorizationStarts == 1 }
            #expect(sources[0].activity.fixStarts == 0)
            #expect(sources[0].activity.authorizationStarts == 0)
            #expect(session.acceptedCount == 0)
            #expect(session.lastReliableProgress == nil)
            let chainage = 100 - Double(cycle) * 20
            try await deliver(Self.fix(at: chainage, on: snapshot.geometry), from: source, to: session)
            let progress = try #require(session.progress)
            #expect(abs(progress - chainage) < 0.5)

            session.stopDrive()
            session.stopDrive()
            try await eventually {
                source.activity.fixCancellations == 1 && source.activity.authorizationCancellations == 1
            }
            #expect(session.state == .finished)
        }
    }

    @Test func aNewSessionFinishesThePreviousOne() async throws {
        let snapshot = try await Self.makeSnapshot()
        let oldSource = TestLocationSource()
        let oldSession = Self.makeReplaySession(using: oldSource)
        let newSource = TestLocationSource()
        let newSession = Self.makeReplaySession(using: newSource)
        defer {
            oldSession.stopDrive()
            newSession.stopDrive()
        }
        try oldSession.startDrive(snapshot: snapshot, liveGPS: false)
        try await eventually { oldSource.activity.fixStarts == 1 && oldSource.activity.authorizationStarts == 1 }

        try newSession.startDrive(snapshot: snapshot, liveGPS: false)
        try await eventually {
            oldSource.activity.fixCancellations == 1 && oldSource.activity.authorizationCancellations == 1
        }
        #expect(oldSession.state == .finished)
        #expect(newSession.isDriving)
        try await deliver(Self.fix(at: 30, on: snapshot.geometry), from: newSource, to: newSession)
        #expect(newSession.acceptedCount == 1)
        #expect(oldSession.acceptedCount == 0)
    }

    @Test func replayCompletionFinishesSharedDebugSession() async throws {
        let snapshot = try await Self.makeSnapshot()
        let track = TrackBuilder.along(snapshot.geometry, speed: 10, start: Self.epoch)
        let debugModel = DebugRouteModel { _, _ in
            ReplayLocationService(track: track, speedMultiplier: .infinity)
        }
        debugModel.snapshot = snapshot
        defer { debugModel.stopDrive() }

        debugModel.startDrive()
        try await eventually { debugModel.driveState == .arrived }
        #expect(debugModel.acceptedCount > 0)
        let finalCoordinate = try #require(debugModel.rawFix?.coordinate)
        let destination = try #require(snapshot.geometry.vertices.last)
        #expect(finalCoordinate.distance(to: destination) <= 10)
        #expect(!debugModel.isDriving)
    }

    private static let epoch = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private static func point(_ north: Double) -> GeoCoordinate {
        GeoCoordinate(latitude: 37, longitude: -122).offset(eastMeters: 0, northMeters: north)
    }

    private static func leg(from start: MapWaypoint, to end: MapWaypoint,
                            coordinates: [GeoCoordinate]? = nil, travelTime: TimeInterval = 60) -> DrivingLeg {
        let points = coordinates ?? [GeoCoordinate(start.coordinate), GeoCoordinate(end.coordinate)]
        let distance = zip(points, points.dropFirst()).reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
        return DrivingLeg(key: LegKey(from: start.id, to: end.id),
                          polyline: MKPolyline(coordinates: points.map(\.clCoordinate), count: points.count),
                          distance: distance, travelTime: travelTime)
    }

    private static func makeSnapshot(northings: [Double] = [0, 100, 200, 300]) async throws -> RouteSnapshot {
        let planner = RouteViewModel { start, end in leg(from: start, to: end) }
        for north in northings { planner.addWaypoint(at: point(north).clCoordinate) }
        await planner.updateRoute()
        return try planner.navigationSnapshot(plannedDeparture: epoch)
    }

    private static func makeReplaySession(using source: TestLocationSource) -> DriveSessionModel {
        let now = epoch
        return DriveSessionModel(now: { now }) { _, _ in source }
    }

    private static func unexpectedSession() -> DriveSessionModel {
        DriveSessionModel { _, _ in
            Issue.record("Invalid route opened a location source")
            return TestLocationSource()
        }
    }

    private static func fix(at chainage: Double, on geometry: RouteGeometry, east: Double = 0,
                            timestamp: Date? = nil) -> LocationFix {
        LocationFix(coordinate: geometry.coordinate(atChainage: chainage).offset(eastMeters: east, northMeters: 0),
                    timestamp: timestamp ?? epoch.addingTimeInterval(chainage / 10), horizontalAccuracy: 5,
                    speed: 10, course: geometry.bearing(atChainage: chainage), isSimulated: true)
    }

    private func deliver(_ fix: LocationFix, from source: TestLocationSource, to session: DriveSessionModel) async throws {
        source.send(fix)
        try await eventually { session.rawFix == fix }
    }

    private func eventually(sourceLocation: SourceLocation = #_sourceLocation,
                            _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Timed out waiting for drive state or task cleanup", sourceLocation: sourceLocation)
    }
}

private final class TestLocationSource: LocationAuthorizationProviding {
    struct Activity {
        var fixStarts = 0
        var authorizationStarts = 0
        var fixCancellations = 0
        var authorizationCancellations = 0
    }

    private let calls = Mutex(Activity())
    private let fixes = AsyncStream<LocationFix>.makeStream()
    private let authorizations = AsyncStream<LocationAuthorization>.makeStream()

    var activity: Activity { calls.withLock { $0 } }

    func fixStream() -> AsyncStream<LocationFix> {
        fixes.continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            self?.calls.withLock { $0.fixCancellations += 1 }
        }
        calls.withLock { $0.fixStarts += 1 }
        return fixes.stream
    }

    func authorizationStream() -> AsyncStream<LocationAuthorization> {
        authorizations.continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            self?.calls.withLock { $0.authorizationCancellations += 1 }
        }
        calls.withLock { $0.authorizationStarts += 1 }
        return authorizations.stream
    }

    func send(_ fix: LocationFix) { fixes.continuation.yield(fix) }
    func authorize(_ authorization: LocationAuthorization) { authorizations.continuation.yield(authorization) }
}

private final class TestClock: Sendable {
    private let date: Mutex<Date>

    init(now: Date) { date = Mutex(now) }

    var now: Date { date.withLock { $0 } }

    func advance(by interval: TimeInterval) {
        date.withLock { $0 = $0.addingTimeInterval(interval) }
    }
}

private final class WatchdogProbe: Sendable {
    private let activity = Mutex((started: false, cancelled: false))

    var started: Bool { activity.withLock { $0.started } }
    var cancelled: Bool { activity.withLock { $0.cancelled } }

    func wait() async throws {
        activity.withLock { $0.started = true }
        do {
            try await Task.sleep(for: .seconds(30))
        } catch is CancellationError {
            activity.withLock { $0.cancelled = true }
            throw CancellationError()
        }
    }
}

extension DriveSessionTests {
    @Test func cantoneseAvailabilityFollowsTheSelectedLanguages() {
        #expect(DrivePreferences.selectedLanguages(nil, order: .automatic) == [.en, .fr])
        #expect(DrivePreferences.selectedLanguages(nil, order: .cantoneseOnly).contains(.yue))
        let selected = DrivePreferences.selectedLanguages("yue,en", order: .custom)
        #expect(AnnouncementOrder.custom.voices(inQuebec: false, custom: selected) == ["zh-HK", "en-CA"])
        #expect(DrivePreferences.effectiveOrder(.cantoneseOnly, languages: [.en, .fr]) == .automatic)
        #expect(AnnouncementMessage.localized("and", language: "yue") == "夾")
    }

    @Test func announcementTemplatesCanSpeakAStopInAnotherLanguage() async throws {
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        planner.addWaypoint(at: Self.point(0).clCoordinate, title: "Start")
        planner.addWaypoint(at: Self.point(100).clCoordinate, title: "Stone House")
        await planner.updateRoute()
        let route = try planner.navigationSnapshot()
        let content = AnnouncementContent(voices: ["fr-CA", "zh-HK"], templates: [
            AnnouncementMessage.next.textKey("fr"): "Prochain arrêt : {stop}.",
            AnnouncementMessage.next.textKey("yue"): "下一站：{stop}。"
        ])
        let parts = content.parts(for: [.nextStop], snapshot: route, stop: route.stops.last)
        #expect(parts.map(\.voice) == ["fr-CA", "en-CA", "zh-HK", "en-CA"])
        #expect(parts.filter { $0.voice == "en-CA" }.map(\.text) == ["Stone House", "Stone House"])
    }

    @Test func automaticAnnouncementsUseTheDeviceOnBothSidesOfTheBorder() async throws {
        let snapshot = try await Self.makeSnapshot(northings: [0, 100, 300])
        let origin = snapshot.waypoints[0].coordinate
        let source = TestLocationSource()
        let playback = TestAnnouncementPlayback()
        let session = DriveSessionModel(playback: playback, lookupQuebec: { $0.distance(to: origin) < 80 },
                                        sourceFactory: { _, _ in source })
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        try await deliver(Self.fix(at: 60, on: snapshot.geometry), from: source, to: session)
        try await eventually { playback.starts == 1 }
        #expect(snapshot.waypoints[1].coordinate.distance(to: origin) > 80)
        #expect(playback.spoken[0].first?.voice == "fr-CA")
        #expect(session.presentationLanguages().first == "fr")
        playback.finish?(true)

        for chainage in stride(from: 70.0, through: 160, by: 10) {
            try await deliver(Self.fix(at: chainage, on: snapshot.geometry), from: source, to: session)
        }
        try await eventually { playback.starts == 2 }
        #expect(playback.spoken[1].first?.voice == "en-CA")
        #expect(session.presentationLanguages().first == "en")
    }

    @Test func immediateArrivalWaitsForTheDeviceLanguageBeforePlayingTheTerminus() async throws {
        let snapshot = try await Self.makeSnapshot(northings: [0, 100])
        let destination = try #require(snapshot.waypoints.last?.coordinate)
        let fix = Self.fix(at: snapshot.geometry.totalLength, on: snapshot.geometry, east: 2)
        let releaseLookup = Mutex(false)
        let source = TestLocationSource()
        let playback = TestAnnouncementPlayback()
        let session = DriveSessionModel(playback: playback, lookupQuebec: { coordinate in
            while !releaseLookup.withLock({ $0 }) {
                do { try await Task.sleep(for: .milliseconds(5)) }
                catch { return nil }
            }
            return coordinate == fix.coordinate
        }, sourceFactory: { _, _ in source })
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        #expect(fix.coordinate != destination)
        try await deliver(fix, from: source, to: session)
        #expect(session.state == .arrived)
        #expect(playback.starts == 0)
        releaseLookup.withLock { $0 = true }
        try await eventually { playback.starts == 1 }
        #expect(playback.spoken[0].first?.voice == "fr-CA")
    }

    @Test(arguments: ["Bank / Queen", "Bank at Queen", "Bank @ Queen"])
    func stopAnnouncementUsesFrenchConjunctionForIntersectionNames(_ stopName: String) async throws {
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        planner.addWaypoint(at: Self.point(0).clCoordinate, title: "Start")
        planner.addWaypoint(at: Self.point(100).clCoordinate, title: stopName)
        await planner.updateRoute()
        let snapshot = try planner.navigationSnapshot()
        let content = AnnouncementContent(voices: ["fr-CA"], templates: [AnnouncementMessage.next.textKey("fr"): "{stop}"])

        let parts = content.parts(for: [.nextStop], snapshot: snapshot, stop: snapshot.stops.last)
        #expect(parts.map(\.text) == ["Bank", "et", "Queen"])
    }

    @Test func announcementDeparturePassageAndTerminus() async throws {
        let route = try await Self.makeSnapshot()
        var engine = AnnouncementEngine()
        func calls(_ second: Double, _ progress: Double, _ index: Int, _ eta: Double,
                   reliable: Bool = true) -> [AnnouncementKind] {
            engine.evaluate(time: Self.epoch.addingTimeInterval(second), offRoute: false, goodFix: reliable,
                            progress: progress, speed: 12, stop: route.stops[index], snapshot: route, remaining: eta)
        }
        #expect(calls(0, 10, 1, 55).isEmpty)
        #expect(calls(2, 30, 1, 54, reliable: false).isEmpty)
        #expect(calls(3, 32, 1, 51).isEmpty)
        #expect(calls(6, 60, 1, 48) == [.welcome, .nextStop])
        #expect(calls(7, 140, 2, 40).isEmpty)
        #expect(calls(8, 151, 2, 30) == [.nextStop])
        #expect(calls(9, 210, 3, 55).isEmpty)
        #expect(calls(10, 220, 3, 30).isEmpty)
        #expect(calls(11, 230, 3, 29) == [.nextStop, .terminus])
        #expect(calls(12, 240, 3, 25).isEmpty)
    }

    @Test(arguments: [60.0, 160.0])
    func midRouteStartWelcomesOnlyBeforeTheFirstStop(_ chainage: Double) async throws {
        let snapshot = try await Self.makeSnapshot(northings: [0, 100, 300])
        let source = TestLocationSource()
        let playback = TestAnnouncementPlayback()
        let session = DriveSessionModel(playback: playback, lookupQuebec: { _ in false }) { _, _ in source }
        session.announcementContent.order = .englishOnly
        session.announcementContent.templates = [
            AnnouncementMessage.welcome.textKey("en"): "Welcome aboard.",
            AnnouncementMessage.next.textKey("en"): "Next stop."
        ]
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)

        try await deliver(Self.fix(at: chainage, on: snapshot.geometry), from: source, to: session)
        try await eventually { playback.starts == 1 }
        let expected = chainage < snapshot.stops[1].chainage ? ["Welcome aboard.", "Next stop."] : ["Next stop."]
        #expect(playback.spoken.first?.map(\.text) == expected)
    }

    @Test func pendingAnnouncementIsRevalidatedWhenSpeechFinishes() {
        let playback = TestAnnouncementPlayback()
        let scheduler = AnnouncementScheduler(playback: playback)
        let session = UUID()
        func event() -> Announcement {
            Announcement(sessionID: session, kinds: [.manual], stop: nil, created: .now, parts: [])
        }
        var valid = true
        scheduler.valid = { _ in valid }
        let first = event(), second = event(), third = event()
        scheduler.submit(first)
        scheduler.submit(second)
        scheduler.submit(third)
        #expect(scheduler.active?.id == first.id)
        #expect(scheduler.pending?.id == third.id)
        #expect(scheduler.lastOutcome?.id == second.id)
        valid = false
        playback.finish?(true)
        #expect(scheduler.active == nil && scheduler.pending == nil)
        #expect(playback.starts == 1)
        #expect(scheduler.lastOutcome?.status == .discarded)
    }

    @Test func arrivalDiscardsDetourAndPlaysTerminusOnlyOnce() {
        let playback = TestAnnouncementPlayback()
        let scheduler = AnnouncementScheduler(playback: playback)
        let session = UUID()
        scheduler.valid = { _ in true }
        func event(_ kind: AnnouncementKind) -> Announcement {
            Announcement(sessionID: session, kinds: [kind], stop: nil, created: .now, parts: [])
        }
        let terminus = event(.terminus)
        scheduler.submit(event(.nextStop))
        scheduler.submit(event(.detour))
        scheduler.finishAtDestination(with: terminus)
        #expect(scheduler.pending == nil)
        #expect(scheduler.active?.id == terminus.id)
        #expect(playback.starts == 2)
        scheduler.finishAtDestination(with: terminus)
        #expect(scheduler.active?.id == terminus.id)
        playback.finish?(true)
        scheduler.finishAtDestination(with: event(.terminus))
        #expect(scheduler.active == nil)
        #expect(playback.starts == 2)
    }
}

@MainActor private final class TestAnnouncementPlayback: AnnouncementPlayback {
    var starts = 0
    var spoken: [[SpeechPart]] = []
    var finish: ((Bool) -> Void)?
    func play(_ parts: [SpeechPart], completion: @escaping (Bool) -> Void) throws {
        starts += 1
        spoken.append(parts)
        finish = completion
    }
    func stop() {}
    func releaseAudio() {}
}
