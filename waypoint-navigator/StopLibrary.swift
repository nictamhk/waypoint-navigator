import Foundation
import NavigationCore

struct StopLibraryEntry: Identifiable {
    let identity: StopIdentity
    let routes: [SavedRoute]
    let numberedRoutes: [SavedRoute]
    var id: Int64 { identity.id }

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

struct StopLibrary {
    let entries: [StopLibraryEntry]
    let byID: [Int64: StopLibraryEntry]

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
    var stopOccurrences: [SavedWaypoint] { waypoints + (reverseDirection?.waypoints ?? []) }
}
