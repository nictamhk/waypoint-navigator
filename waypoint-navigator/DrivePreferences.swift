import Foundation

enum AnnouncementOrder: String, CaseIterable, Identifiable {
    case automatic, englishFirst, frenchFirst
    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .englishFirst: "English first"
        case .frenchFirst: "French first"
        }
    }

    func voices(inQuebec: Bool) -> [String] {
        let frenchFirst = self == .frenchFirst || (self == .automatic && inQuebec)
        return frenchFirst ? ["fr-CA", "en-CA"] : ["en-CA", "fr-CA"]
    }
}

enum AnnouncementMessage: String, CaseIterable, Identifiable {
    case welcome, next, terminus, detour, layover, departShortly, standClear, holdOn, belongings
    var id: Self { self }
    static let automatic: [Self] = [.welcome, .next, .terminus, .detour, .layover, .departShortly]
    static let presets: [Self] = [.standClear, .holdOn, .belongings]

    var title: String {
        switch self {
        case .welcome: "Welcome aboard"
        case .next: "Next stop"
        case .terminus: "Terminus"
        case .detour: "Detour notice"
        case .layover: "Layover"
        case .departShortly: "Departure warning"
        case .standClear: "Stand clear"
        case .holdOn: "Hold on"
        case .belongings: "Personal belongings"
        }
    }

    var placeholders: [String] {
        switch self {
        case .welcome: ["company", "route", "origin", "destination"]
        case .next: ["stop"]
        case .terminus: ["destination", "company", "route"]
        case .layover: ["minutes"]
        default: []
        }
    }

    var requiredPlaceholder: String? {
        switch self {
        case .next: "{stop}"
        case .terminus: "{destination}"
        case .layover: "{minutes}"
        default: nil
        }
    }

    var labelKey: String { "announcements.\(rawValue).label" }
    func textKey(_ language: String) -> String { "announcements.\(rawValue).\(language)" }

    private var localizationKey: String {
        if let index = Self.presets.firstIndex(of: self) { return "preset.\(index)" }
        return rawValue
    }

    static func localized(_ key: String, language: String) -> String {
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: nil, table: "Announcements")
    }

    func defaultTemplate(language: String) -> String {
        String(format: Self.localized(localizationKey, language: language),
               arguments: placeholders.map { "{\($0)}" })
    }

    func template(language: String, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: textKey(language)) ?? defaultTemplate(language: language)
    }

    /// Substitute only original tokens, so text in a name cannot be interpreted as another token or a format string.
    func render(_ template: String, values: [String: String]) -> String {
        var remaining = template[...]
        var rendered = ""
        while let open = remaining.firstIndex(of: "{"), let close = remaining[open...].firstIndex(of: "}") {
            rendered += remaining[..<open]
            let token = String(remaining[remaining.index(after: open)..<close])
            rendered += values[token] ?? String(remaining[open...close])
            remaining = remaining[remaining.index(after: close)...]
        }
        rendered += remaining
        return rendered
    }
}

enum DrivePreferences {
    static let driverKey = "driverName"
    static let defaultDriver = "Roadgaau"
    static let companyKey = "transportCompany"
    static let defaultCompany = "NicTrans"
    static let orderKey = "announcementOrder"

    static func apply(to content: inout AnnouncementContent, defaults: UserDefaults = .standard) {
        content.company = defaults.string(forKey: companyKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? defaultCompany
        content.order = defaults.string(forKey: orderKey).flatMap(AnnouncementOrder.init(rawValue:)) ?? .automatic
        for message in AnnouncementMessage.allCases {
            for language in ["en", "fr"] {
                if let template = defaults.string(forKey: message.textKey(language)) {
                    content.templates[message.textKey(language)] = template
                }
            }
            if let label = defaults.string(forKey: message.labelKey), !label.isEmpty {
                content.presetLabels[message] = label
            }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
