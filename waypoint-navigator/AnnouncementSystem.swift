import Foundation
import NavigationCore
#if canImport(UIKit)
import UIKit
#endif

enum AnnouncementKind: Equatable {
    case welcome, nextStop, reminder, terminus, detour, recovery, manual, preset(Int)
    case layover(minutes: Int), departShortly

    var isStopover: Bool {
        switch self {
        case .layover, .departShortly: true
        default: false
        }
    }

    var announcesNextStop: Bool {
        switch self {
        case .nextStop, .reminder, .recovery, .manual: true
        default: false
        }
    }
}

/// A departure needs confirmed forward progress as well as sustained movement.
struct DepartureEvidence {
    static let minimumSpeed = 5.0 / 3.6
    static let minimumDistance = 30.0
    private var movingSince: Date?
    private var previousFix: Date?

    mutating func observe(time: Date, progress: Double, speed: Double?, minimumDistance: Double = Self.minimumDistance) -> Bool {
        if let previousFix, !(0...5).contains(time.timeIntervalSince(previousFix)) { movingSince = nil }
        previousFix = time
        guard let speed, speed > Self.minimumSpeed else {
            movingSince = nil
            return false
        }
        let start = movingSince ?? time
        movingSince = start
        return progress >= minimumDistance && time.timeIntervalSince(start) >= 3
    }
}

/// Decisions consume the session's confirmed next stop and timetable. Times are fix timestamps.
struct AnnouncementEngine {
    static let terminusLeadTime: TimeInterval = 30

    nonisolated struct ResumeState: Codable, Equatable, Sendable {
        let welcomed: Bool
        let observedOrigin: Bool
        let calledStop: Int?
        let reminderStop: Int?
    }

    private var departure = DepartureEvidence()
    private var previousFix: Date?
    private var welcomed = false
    private var detouring = false
    private var detourSince: Date?
    private var detourCalled = false
    private var lastRecovery: (index: Int, time: Date)?
    private var observedOrigin = false
    private var calledStop: Int?
    private var reminderStop: Int?
    private var terminalCalled = false
    private var lastETA: Double?
    private var target: Int?
    private var eligible = false

    init(resuming state: ResumeState? = nil) {
        guard let state else { return }
        welcomed = state.welcomed
        observedOrigin = state.observedOrigin
        calledStop = state.calledStop
        reminderStop = state.reminderStop
    }

    var resumeState: ResumeState {
        ResumeState(welcomed: welcomed, observedOrigin: observedOrigin, calledStop: calledStop, reminderStop: reminderStop)
    }

    mutating func suspend() {
        departure = DepartureEvidence()
        previousFix = nil
        detourSince = nil
    }

    mutating func evaluate(time: Date, offRoute: Bool, goodFix: Bool, progress: Double?,
                           speed: Double?, stop: StopPlan?, snapshot: RouteSnapshot,
                           remaining: Double?) -> [AnnouncementKind] {
        if offRoute { detouring = true }
        guard goodFix else { suspend(); return [] }
        if let previousFix, !(0...5).contains(time.timeIntervalSince(previousFix)) { suspend() }
        previousFix = time
        if offRoute {
            departure = DepartureEvidence()
            detourSince = detourSince ?? time
            if (welcomed || calledStop != nil), !detourCalled, let detourSince, time.timeIntervalSince(detourSince) > 60 {
                detourCalled = true
                return [.detour]
            }
            return []
        }
        guard let progress, let stop, stop.index > 0 else { suspend(); return [] }
        var calls: [AnnouncementKind] = []
        if detouring {
            detouring = false
            detourSince = nil
            detourCalled = false
            calledStop = stop.index
            if lastRecovery?.index != stop.index || time.timeIntervalSince(lastRecovery?.time ?? .distantPast) > 60 {
                calls.append(.recovery)
                lastRecovery = (stop.index, time)
            }
        }
        if progress <= DepartureEvidence.minimumDistance { observedOrigin = true }
        if stop.index == 1, !welcomed, observedOrigin, departure.observe(time: time, progress: progress, speed: speed) {
            welcomed = true
            calls = [.welcome, .nextStop]
            calledStop = stop.index
        }
        if target != stop.index {
            target = stop.index
            lastETA = nil
            eligible = false
        }
        if lastETA == nil, let remaining {
            eligible = remaining > 600 && snapshot.legs[stop.index - 1].expectedTravelTime > 600
        }
        if calledStop != stop.index, (welcomed || !observedOrigin || stop.index > 1),
           progress - snapshot.stops[stop.index - 1].chainage >= 50 {
            calls.append(.nextStop)
            calledStop = stop.index
        }
        if let remaining, remaining < Self.terminusLeadTime, stop.index == snapshot.waypoints.count - 1,
           !terminalCalled {
            if calledStop != stop.index { calls.append(.nextStop); calledStop = stop.index }
            calls.append(.terminus)
            terminalCalled = true
        } else if stop.index < snapshot.waypoints.count - 1, eligible, let remaining,
                  remaining <= 60, (lastETA ?? snapshot.legs[stop.index - 1].expectedTravelTime) > 60,
                  reminderStop != stop.index {
            reminderStop = stop.index
            if calls.isEmpty { calls.append(.reminder) }
        }
        if let remaining { lastETA = remaining }
        return calls
    }
}

struct SpeechPart {
    let text: String
    let voice: String
    var pauseBefore = 0.0
    var pauseAfter = 0.0
}

struct Announcement {
    enum Status { case pending, playing, completed, discarded }
    let id = UUID()
    let sessionID: UUID
    let kinds: [AnnouncementKind]
    let stop: StopPlan?
    let created: Date
    let parts: [SpeechPart]
    var status: Status = .pending
}

struct AnnouncementContent {
    var company = "NicTrans"
    var voices = ["en-CA", "fr-CA"]
    var order: AnnouncementOrder = .automatic
    var customLanguages: [AnnouncementLanguage] = [.en, .fr]
    var translatesStreetNames = true

    func displayName(_ waypoint: Waypoint, language: String) -> String? {
        StreetNameNormalizer.displayName(waypoint.name, language: language, translates: translatesStreetNames)
    }
    var number = ""
    var routeName = ""
    var routeNames = LocalizedText()
    var spokenRouteNames = LocalizedText()
    var templates: [String: String] = [:]
    var presetLabels: [AnnouncementMessage: String] = [:]
    var presets: [String] { AnnouncementMessage.presets.map { presetLabels[$0] ?? $0.localizedTitle } }

    func parts(for kinds: [AnnouncementKind], snapshot: RouteSnapshot, stop: StopPlan?,
               inQuebec: Bool = false) -> [SpeechPart] {
        voices.flatMap { voice -> [SpeechPart] in
            let language = AnnouncementLanguage.code(forVoice: voice)
            let preferred = [voice, language]
            let localized = spokenRouteNames.resolved(preferring: preferred)
                ?? routeNames.resolved(preferring: preferred) ?? routeName
            let spokenRouteName = localized.contains("→") ? ""
                : StreetNameNormalizer.expandingDirections(in: localized, language: language)
            let route = [number, spokenRouteName].filter { !$0.isEmpty }.joined(separator: " ")
            func phrase(_ key: String) -> String { AnnouncementMessage.localized(key, language: language) }
            func name(_ index: Int) -> [StreetNameNormalizer.SpeechName] {
                let waypoint = snapshot.waypoints[index]
                if let spoken = waypoint.spokenName.resolved(preferring: [language]) {
                    return [StreetNameNormalizer.pronunciation(spoken, language: language)]
                }
                var names = waypoint.name
                names.values.merge(waypoint.spokenName.values) { _, spoken in spoken }
                return StreetNameNormalizer.spokenName(names, language: language, translates: translatesStreetNames,
                                                       inQuebec: inQuebec) { text, language in
                    Self.matchesDictionary(text, language: language)
                }
            }
            return kinds.flatMap { kind -> [SpeechPart] in
                let message: AnnouncementMessage
                var values = ["company": company, "route": route]
                var stopNames: [String: [StreetNameNormalizer.SpeechName]] = [:]
                switch kind {
                case .welcome:
                    guard !snapshot.waypoints.isEmpty else { return [] }
                    message = .welcome
                    stopNames["origin"] = name(0)
                    stopNames["destination"] = name(snapshot.waypoints.count - 1)
                case .terminus:
                    guard !snapshot.waypoints.isEmpty else { return [] }
                    message = .terminus
                    stopNames["destination"] = name(snapshot.waypoints.count - 1)
                case .detour:
                    message = .detour
                case .layover(let minutes):
                    message = .layover
                    values["minutes"] = minutes.formatted(.number.locale(Locale(identifier: voice)))
                case .departShortly:
                    message = .departShortly
                case .preset(let i):
                    guard AnnouncementMessage.presets.indices.contains(i) else { return [] }
                    message = AnnouncementMessage.presets[i]
                default:
                    guard let stop else { return [] }
                    message = .next
                    stopNames["stop"] = name(stop.index)
                }
                let template = templates[message.textKey(language)] ?? message.defaultTemplate(language: language)
                var parts: [SpeechPart] = []
                var pending = ""
                var pauseBefore = 0.0
                func flush() {
                    if pending.contains(where: { $0.isLetter || $0.isNumber }) {
                        parts.append(SpeechPart(text: pending, voice: voice, pauseBefore: pauseBefore))
                    }
                    pending = ""
                    pauseBefore = 0
                }
                for segment in message.segments(template) {
                    if segment.token == "route", message == .welcome || message == .terminus,
                       number.contains(where: { $0.isLetter || $0.isNumber }),
                       spokenRouteName.contains(where: { $0.isLetter || $0.isNumber }) {
                        pending += number
                        flush()
                        pending = spokenRouteName
                        pauseBefore = 0.2
                    } else if let token = segment.token, let names = stopNames[token], !names.isEmpty {
                        for (index, name) in names.enumerated() {
                            if index > 0 {
                                flush()
                                parts.append(SpeechPart(text: phrase("and"), voice: voice, pauseBefore: 0.3, pauseAfter: 0.3))
                            }
                            let nameVoice = AnnouncementLanguage(rawValue: name.language)?.voice ?? voice
                            if nameVoice == voice {
                                pending += name.text
                            } else {
                                flush()
                                parts.append(SpeechPart(text: name.text, voice: nameVoice))
                            }
                        }
                    } else {
                        pending += segment.token.flatMap { values[$0] ?? (stopNames[$0] == nil ? nil : phrase("stop")) } ?? segment.text
                    }
                }
                flush()
                return parts
            }
        }
    }

    #if canImport(UIKit)
    private static let spellChecker = UITextChecker()
    #endif

    private static func matchesDictionary(_ text: String, language: String) -> Bool {
        #if canImport(UIKit)
        guard text.contains(where: \.isLetter) else { return false }
        let locales = UITextChecker.availableLanguages
        let canadian = language + "_CA"
        guard let locale = [canadian, language].first(where: locales.contains)
            ?? locales.sorted().first(where: { $0.hasPrefix(language + "_") || $0.hasPrefix(language + "-") })
        else { return false }
        return spellChecker.rangeOfMisspelledWord(in: text, range: NSRange(text.startIndex..., in: text),
                                                 startingAt: 0, wrap: false, language: locale).location == NSNotFound
        #else
        return false
        #endif
    }
}
