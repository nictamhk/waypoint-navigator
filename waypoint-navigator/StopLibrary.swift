import CoreLocation
import Foundation
import NavigationCore

nonisolated struct StopLibraryEntry: Identifiable, Sendable {
    let identity: StopIdentity
    let routes: [SavedRoute]
    let numberedRoutes: [SavedRoute]
    var id: Int64 { identity.id }
    var isTerminus: Bool {
        routes.contains { $0.waypoints.last?.stopIdentityID == id || $0.reverseDirection?.waypoints.last?.stopIdentityID == id }
    }

    func displayName(language: String, translates: Bool) -> String {
        let names = StopLink(identity: identity).displayNames(original: [:], title: nil)
        return StreetNameNormalizer.displayName(LocalizedText(names), language: language, translates: translates)
            ?? String(localized: "Unnamed stop")
    }

    func affectedRoutes(by names: StopIdentity) -> Int {
        routes.count { route in
            route.stopOccurrences.contains { stop in
                guard stop.stopIdentityID == id else { return false }
                var link = stop.stopLink
                link.identity = names
                return stop.names != link.displayNames(original: stop.originalNames, title: stop.originalTitle)
            }
        }
    }
}

nonisolated struct StopLibrary: Sendable {
    let entries: [StopLibraryEntry]
    let byID: [Int64: StopLibraryEntry]
    private let byLatitude: [StopLibraryEntry]

    init(routes: [SavedRoute] = []) {
        var identities: [Int64: StopIdentity] = [:]
        var routesByStop: [Int64: [SavedRoute]] = [:]
        for route in routes {
            var seen = Set<Int64>()
            for stop in route.stopOccurrences {
                guard let identity = stop.stopLink.identity, seen.insert(identity.id).inserted else { continue }
                identities[identity.id] = identity
                routesByStop[identity.id, default: []].append(route)
            }
        }
        entries = identities.values.sorted { $0.id < $1.id }.map { identity in
            let serving = routesByStop[identity.id, default: []]
            var numbers = Set<String>()
            let numbered = serving.filter {
                !$0.routeNumber.isEmpty && numbers.insert($0.routeNumber.lowercased()).inserted
            }
            return StopLibraryEntry(identity: identity, routes: serving, numberedRoutes: numbered)
        }
        byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        byLatitude = entries.sorted { $0.identity.coordinate.latitude < $1.identity.coordinate.latitude }
    }

    func nearbyStops(from coordinate: GeoCoordinate) -> [StopLibraryEntry] {
        let radius = 200.0
        let latitudeMargin = radius / 110_000
        let origin = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let south = coordinate.latitude - latitudeMargin
        let north = coordinate.latitude + latitudeMargin
        var lower = 0
        var upper = byLatitude.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if byLatitude[middle].identity.coordinate.latitude < south {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let candidates = byLatitude[lower...].prefix { $0.identity.coordinate.latitude <= north }
        return candidates.compactMap { stop -> (stop: StopLibraryEntry, distance: Double)? in
            let point = stop.identity.coordinate
            let distance = origin.distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
            return distance <= radius ? (stop, distance) : nil
        }.sorted {
            $0.distance == $1.distance ? $0.stop.id < $1.stop.id : $0.distance < $1.distance
        }.map(\.stop)
    }

    func connections(for stops: [UUID: Int64], excluding currentNumber: String) -> [UUID: [SavedRoute]] {
        var connections: [UUID: [SavedRoute]] = [:]
        for (waypoint, identity) in stops {
            let routes = byID[identity]?.numberedRoutes.filter {
                $0.routeNumber.caseInsensitiveCompare(currentNumber) != .orderedSame
            } ?? []
            if !routes.isEmpty { connections[waypoint] = routes }
        }
        return connections
    }
}

private extension SavedRoute {
    nonisolated var stopOccurrences: [SavedWaypoint] { waypoints + (reverseDirection?.waypoints ?? []) }
}
