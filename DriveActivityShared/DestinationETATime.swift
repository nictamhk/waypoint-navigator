import Foundation

nonisolated enum DestinationETATime {
    static func format(_ date: Date, in timeZone: TimeZone?, locale: Locale = .autoupdatingCurrent) -> String {
        let style = Date.FormatStyle(date: .omitted, time: .shortened,
                                     locale: locale, timeZone: timeZone ?? .gmt)
        if timeZone == nil { return "\(date.formatted(style)) UTC" }
        return date.formatted(style.timeZone(.specificName(.short)))
    }
}
