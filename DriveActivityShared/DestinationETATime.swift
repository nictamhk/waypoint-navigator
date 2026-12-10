import Foundation

nonisolated enum DestinationETATime {
    static func format(_ date: Date, in timeZone: TimeZone?, locale: Locale = .autoupdatingCurrent) -> String {
        let style = timeStyle(in: timeZone ?? .gmt, locale: locale)
        if timeZone == nil { return "\(date.formatted(style)) UTC" }
        return date.formatted(style.timeZone(.specificName(.short)))
    }

    static func format(_ date: Date, in destination: TimeZone?, relativeTo origin: TimeZone?,
                       locale: Locale = .autoupdatingCurrent) -> String {
        let style = timeStyle(in: destination ?? origin ?? .autoupdatingCurrent, locale: locale)
        // Compare both clocks at the ETA. Multiple identifiers can cover the same local time.
        if let origin, let destination, origin.secondsFromGMT(for: date) != destination.secondsFromGMT(for: date) {
            return date.formatted(style.timeZone(.specificName(.short)))
        }
        return date.formatted(style)
    }

    private static func timeStyle(in timeZone: TimeZone, locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
    }
}
