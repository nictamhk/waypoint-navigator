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
            return Self.leg(from: start, to: end, coordinates: [
                GeoCoordinate(start.coordinate),
                Self.point(100).offset(eastMeters: 15, northMeters: 0),
                GeoCoordinate(end.coordinate)
            ])
        }
        let forward = route.waypoints.map {
            MapWaypoint(id: $0.id, coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                        title: $0.title, names: $0.names)
        }
        let forwardLegs = try route.drivingLegs.map { try #require($0.restore()) }
        let reverse = try await planner.buildReverseDirection(from: forward, forwardLegs: forwardLegs)
        #expect(requests == 1)
        #expect(reverse.reviewStopIDs.isEmpty)
        #expect(reverse.waypoints.map(\.id) == Array(route.waypoints.map(\.id).reversed()))
        #expect(reverse.drivingLegs.count == 2)
        let moved = GeoCoordinate(latitude: reverse.waypoints[1].latitude, longitude: reverse.waypoints[1].longitude)
        #expect(moved.distance(to: Self.point(100)) > 5)
        #expect(moved.distance(to: Self.point(100)) < 30)
        let combined = SavedRoute(routeNumber: route.routeNumber, name: route.name, color: route.color,
                                  waypoints: route.waypoints, polyline: route.polyline,
                                  manualRoadSnapping: manual, drivingLegs: route.drivingLegs,
                                  reverseDirection: reverse)
        let decoded = try JSONDecoder().decode(SavedRoute.self, from: JSONEncoder().encode(combined))
        planner.loadSavedRoute(decoded, reversed: true)
        await planner.updateRoute()
        #expect(requests == 1)
        #expect(planner.hasCompleteRoute)
        #expect(planner.legs.map { SavedDrivingLeg($0) } == reverse.drivingLegs)
        let snapshot = try planner.navigationSnapshot(plannedDeparture: Self.epoch)
        #expect(snapshot.stops.count == 3)
        #expect(snapshot.stops.map(\.waypointID) == reverse.waypoints.map(\.id))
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
        let a = layout[0].points
        let b = layout[1].points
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
        #expect(unshared[0].points.allSatisfy { abs($0.x - originalX) < 0.001 })
    }

    @Test func reverseReviewFlagsFollowLoadedDirectionAndSurvivingStops() async throws {
        let fixture = Self.fixedGeometryFixture()
        let planner = RouteViewModel { start, end in Self.leg(from: start, to: end) }
        let forward = fixture.waypoints.map {
            MapWaypoint(id: $0.id, coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                        title: $0.title, names: $0.names)
        }
        let forwardLegs = try fixture.drivingLegs.map { try #require($0.restore()) }
        let reverse = try await planner.buildReverseDirection(from: forward, forwardLegs: forwardLegs)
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

    @Test func legacyAndReverseRoutesRequestDirections() async throws {
        let route = Self.fixedGeometryFixture()
        var requests = 0
        let planner = RouteViewModel { start, end in
            requests += 1
            return Self.leg(from: start, to: end)
        }
        planner.loadSavedRoute(route, reversed: true)
        await planner.updateRoute()
        #expect(requests > 0)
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
        let session = Self.makeReplaySession(using: source)
        defer { session.stopDrive() }
        try session.startDrive(snapshot: snapshot, liveGPS: false)
        #expect(session.nextStop(after: 0)?.waypointID == snapshot.waypoints.last?.id)

        let destination = try #require(snapshot.stops.last)
        for chainage in stride(from: 0.0, through: 100, by: 10) {
            try await deliver(Self.fix(at: min(chainage, destination.chainage), on: snapshot.geometry),
                              from: source, to: session)
            if chainage < 100 { #expect(session.nextStop == destination) }
        }
        #expect(session.nextStop == nil)
        let remaining = try #require(session.remainingDistance)
        #expect(remaining >= 0 && remaining < 0.5)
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
        try await eventually { debugModel.driveState == .finished }
        #expect(debugModel.acceptedCount == track.count)
        #expect(debugModel.rawFix == track.last)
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
        #expect(calls(9, 210, 3, 55) == [.nextStop, .terminus])
        #expect(calls(10, 220, 3, 45).isEmpty)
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
}

@MainActor private final class TestAnnouncementPlayback: AnnouncementPlayback {
    var starts = 0
    var finish: ((Bool) -> Void)?
    func play(_ parts: [SpeechPart], completion: @escaping (Bool) -> Void) throws {
        starts += 1
        finish = completion
    }
    func stop() {}
    func releaseAudio() {}
}
