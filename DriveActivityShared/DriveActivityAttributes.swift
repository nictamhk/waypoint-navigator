import ActivityKit
import Foundation

nonisolated struct DriveActivityAttributes: ActivityAttributes {
    let sessionID: UUID
    let routeID: UUID?
    let routeNumber: String?
    let routeName: String
    let destination: String
    let red: Double
    let green: Double
    let blue: Double

    enum Status: String, Codable {
        case acquiring = "Acquiring GPS"
        case onRoute = "On route"
        case offRoute = "Off route · estimated"
        case uncertain = "Awaiting route match"
        case held = "Last confirmed"
        case gpsUnavailable = "GPS unavailable · last known"
        case arrived = "Terminus reached"
    }

    struct ContentState: Codable, Hashable {
        var status: Status
        var updated: Date
        var totalStops: Int
        var stopID: UUID?
        var occurrence: Int?
        var stopNumber: Int? { occurrence } // Origin is index zero and is excluded from the count.
        var nextName: String?
        var scheduled: Date?
        var arrival: Date?
        var destinationArrival: Date?
        var meters: Double?
        var deviation: Double?
        var progress: Double?
        var speedKPH: Double?
        var estimated: Bool { status != .onRoute && status != .arrived }

        var staleDate: Date {
            let deadline = updated.addingTimeInterval(120)
            guard !estimated, let arrival else { return deadline }
            return min(arrival, deadline)
        }

        func needsUpdate(after old: Self) -> Bool {
            if status != old.status || stopID != old.stopID || occurrence != old.occurrence { return true }
            func changed(_ lhs: Double?, _ rhs: Double?, by threshold: Double) -> Bool {
                if let lhs, let rhs { return abs(lhs - rhs) >= threshold }
                return (lhs == nil) != (rhs == nil)
            }
            let elapsed = updated.timeIntervalSince(old.updated)
            if let oldETA = old.arrival, let arrival, oldETA <= updated, arrival > updated { return true }
            return changed(arrival?.timeIntervalSince1970, old.arrival?.timeIntervalSince1970, by: 60)
                || changed(deviation, old.deviation, by: 60)
                || changed(progress, old.progress, by: 0.05)
                || changed(speedKPH, old.speedKPH, by: 5)
                || (elapsed >= 20 && meters != old.meters)
                || (elapsed >= 60 && (status == .onRoute || status == .offRoute))
        }
    }
}
