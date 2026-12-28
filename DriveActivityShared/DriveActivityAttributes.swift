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
        case stopover = "Planned stopover"
        case offRoute = "Off route · estimated"
        case uncertain = "Awaiting route match"
        case held = "Last confirmed"
        case gpsUnavailable = "GPS unavailable · last known"
        case arrived = "Terminus reached"

        var localizedTitle: String { String(localized: String.LocalizationValue(rawValue)) }

        func localizedTitle(in locale: Locale) -> String {
            String(localized: LocalizedStringResource(String.LocalizationValue(rawValue), locale: locale))
        }
    }

    struct ConnectionChip: Codable, Hashable, Identifiable {
        let number: String
        let red: Double
        let green: Double
        let blue: Double
        var id: String { number }
    }

    struct ContentState: Codable, Hashable {
        var status: Status
        var updated: Date
        var totalStops: Int
        var stopID: UUID?
        var occurrence: Int?
        var stopNumber: Int? { occurrence } // Origin is index zero and is excluded from the count.
        var nextName: String?
        var nextNameFrench: String?
        var showsFrenchNextName: Bool?
        var alternateNextNames: [String]?
        // First entry is the primary name, followed by the deduplicated alternatives.
        var nextNameLocaleIdentifiers: [String]?
        var nextNameIndex: Int?
        var connectingRoutes: [ConnectionChip]?
        var scheduled: Date?
        var arrival: Date?
        var stopoverDeparture: Date?
        var destinationArrival: Date?
        var lastDestinationArrival: Date?
        var destinationTimeZoneIdentifier: String?
        var originTimeZoneIdentifier: String?
        var meters: Double?
        var deviation: Double?
        var progress: Double?
        var speedKPH: Double?
        var estimated: Bool { status != .onRoute && status != .stopover && status != .arrived }

        func destinationETATime(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
            DestinationETATime.format(date, in: destinationTimeZoneIdentifier.flatMap(TimeZone.init(identifier:)),
                                      relativeTo: originTimeZoneIdentifier.flatMap(TimeZone.init(identifier:)), locale: locale)
        }

        var compactNextName: String? {
            if let names = alternateNextNames, let index = nextNameIndex, index > 0, names.indices.contains(index - 1) {
                return names[index - 1]
            }
            return showsFrenchNextName == true ? nextNameFrench ?? nextName : nextName
        }

        var compactNameLocale: Locale? {
            guard compactNextName != nil else { return nil }
            if showsFrenchNextName == true, nextNameFrench != nil { return Locale(identifier: "fr-CA") }
            let index = nextNameIndex ?? 0
            guard let identifiers = nextNameLocaleIdentifiers, identifiers.indices.contains(index) else { return nil }
            return Locale(identifier: identifiers[index])
        }

        /// Advance the language when delivering a refresh, after buffered updates have been coalesced.
        func refreshed(after displayed: Self) -> Self {
            var state = self
            state.showsFrenchNextName = nil
            state.nextNameIndex = nil
            if let alternateNextNames, !alternateNextNames.isEmpty {
                guard stopID == displayed.stopID, occurrence == displayed.occurrence,
                      nextName == displayed.nextName, alternateNextNames == displayed.alternateNextNames else { return state }
                let previous = displayed.nextNameIndex ?? 0
                switch status {
                case .onRoute, .offRoute, .stopover:
                    state.nextNameIndex = (previous + 1) % (alternateNextNames.count + 1)
                case .held, .gpsUnavailable, .uncertain:
                    state.nextNameIndex = previous
                default: break
                }
                return state
            }
            if stopID == displayed.stopID, occurrence == displayed.occurrence,
               let nextNameFrench, nextNameFrench != nextName {
                switch status {
                case .onRoute, .offRoute, .stopover:
                    state.showsFrenchNextName = displayed.showsFrenchNextName != true
                case .held, .gpsUnavailable, .uncertain:
                    state.showsFrenchNextName = displayed.showsFrenchNextName
                default:
                    break
                }
            }
            return state
        }

        var staleDate: Date {
            let deadline = updated.addingTimeInterval(120)
            if let stopoverDeparture { return max(stopoverDeparture, deadline) }
            guard !estimated, let arrival else { return deadline }
            return min(arrival, deadline)
        }

        func needsUpdate(after old: Self) -> Bool {
            if status != old.status || stopID != old.stopID || occurrence != old.occurrence
                || stopoverDeparture != old.stopoverDeparture
                || connectingRoutes != old.connectingRoutes
                || destinationTimeZoneIdentifier != old.destinationTimeZoneIdentifier
                || originTimeZoneIdentifier != old.originTimeZoneIdentifier { return true }
            func changed(_ lhs: Double?, _ rhs: Double?, by threshold: Double) -> Bool {
                if let lhs, let rhs { return abs(lhs - rhs) >= threshold }
                return (lhs == nil) != (rhs == nil)
            }
            let elapsed = updated.timeIntervalSince(old.updated)
            if let oldETA = old.arrival, let arrival, oldETA <= updated, arrival > updated { return true }
            return changed(arrival?.timeIntervalSince1970, old.arrival?.timeIntervalSince1970, by: 60)
                || changed(destinationArrival?.timeIntervalSince1970, old.destinationArrival?.timeIntervalSince1970, by: 60)
                || changed(deviation, old.deviation, by: 60)
                || changed(progress, old.progress, by: 0.05)
                || changed(speedKPH, old.speedKPH, by: 5)
                || (elapsed >= 20 && meters != old.meters)
                || (elapsed >= 60 && (status == .onRoute || status == .offRoute || status == .stopover))
        }
    }
}
