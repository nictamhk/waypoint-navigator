import Foundation
import NavigationCore

enum AnnouncementLanguage: String, CaseIterable, Identifiable {
    case en, fr, yue
    var id: Self { self }

    init(interfaceLocale: Locale) {
        switch interfaceLocale.language.languageCode?.identifier {
        case "fr": self = .fr
        case "zh", "yue": self = .yue
        default: self = .en
        }
    }

    var title: String {
        switch self {
        case .en: "English"
        case .fr: "Français"
        case .yue: "中文（廣東話）"
        }
    }
    var voice: String { self == .yue ? "zh-HK" : rawValue + "-CA" }

    static func code(forVoice voice: String) -> String {
        voice == "zh-HK" ? "yue" : String(voice.prefix(2))
    }
}

enum AnnouncementOrder: String, CaseIterable, Identifiable {
    case automatic, englishFirst, frenchFirst, englishOnly, frenchOnly, cantoneseOnly, custom
    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .englishFirst: "English first"
        case .frenchFirst: "French first"
        case .englishOnly: "English Only"
        case .frenchOnly: "French Only"
        case .cantoneseOnly: "Cantonese Only"
        case .custom: "Custom languages and order"
        }
    }

    func voices(inQuebec: Bool, custom: [AnnouncementLanguage] = [.en, .fr]) -> [String] {
        switch self {
        case .englishOnly: return [AnnouncementLanguage.en.voice]
        case .frenchOnly: return [AnnouncementLanguage.fr.voice]
        case .cantoneseOnly: return [AnnouncementLanguage.yue.voice]
        case .custom: return custom.map(\.voice)
        default: break
        }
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

    var localizedTitle: String { String(localized: String.LocalizationValue(title)) }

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
        if language == "yue" { return cantonese[key] ?? key }
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: nil, table: "Announcements")
    }

    private static let cantonese = [
        "welcome": "歡迎乘搭%1$@第%2$@號路線，由%3$@開往%4$@。祝你旅途愉快。",
        "next": "下一站：%@。",
        "terminus": "本車已抵達%1$@。請所有乘客落車。多謝乘搭%2$@第%3$@號路線。",
        "detour": "本車現正改道。",
        "layover": "本車將停留%@分鐘。",
        "departShortly": "本車即將開出。",
        "stop": "車站", "and": "夾",
        "preset.0": "請勿靠近車門。", "preset.1": "行車期間請握穩扶手。", "preset.2": "請帶齊隨身物品。"
    ]

    func defaultTemplate(language: String) -> String {
        String(format: Self.localized(localizationKey, language: language),
               arguments: placeholders.map { "{\($0)}" })
    }

    func template(language: String, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: textKey(language)) ?? defaultTemplate(language: language)
    }

    /// Substitute only original tokens, so text in a name cannot be interpreted as another token or a format string.
    func render(_ template: String, values: [String: String]) -> String {
        segments(template).map { segment in
            segment.token.flatMap { values[$0] } ?? segment.text
        }.joined()
    }

    func segments(_ template: String) -> [(text: String, token: String?)] {
        var remaining = template[...]
        var segments: [(text: String, token: String?)] = []
        while let open = remaining.firstIndex(of: "{"), let close = remaining[open...].firstIndex(of: "}") {
            segments.append((String(remaining[..<open]), nil))
            let token = String(remaining[remaining.index(after: open)..<close])
            segments.append((String(remaining[open...close]), token))
            remaining = remaining[remaining.index(after: close)...]
        }
        segments.append((String(remaining), nil))
        return segments
    }
}

enum DrivePreferences {
    static let driverKey = "driverName"
    static let defaultDriver = "Driver"
    static let companyKey = "transportCompany"
    static let defaultCompany = "Stops Along"
    static let orderKey = "announcementOrder"
    static let customLanguagesKey = "announcementLanguages"
    static let bilingualNamesKey = "canadianBilingualNames"

    static func customLanguages(_ raw: String) -> [AnnouncementLanguage] {
        var seen = Set<AnnouncementLanguage>()
        let languages = raw.split(separator: ",").compactMap { AnnouncementLanguage(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }
        return languages.isEmpty ? [.en, .fr] : languages
    }

    static func selectedLanguages(_ stored: String?, order: AnnouncementOrder) -> [AnnouncementLanguage] {
        if let stored { return customLanguages(stored) }
        // Preserve configurations that used Cantonese with the old implicit language list.
        return order == .custom || order == .cantoneseOnly ? [.en, .fr, .yue] : [.en, .fr]
    }

    static func effectiveOrder(_ order: AnnouncementOrder, languages: [AnnouncementLanguage]) -> AnnouncementOrder {
        order == .cantoneseOnly && !languages.contains(.yue) ? .automatic : order
    }

    static var includesCantonese: Bool {
        let defaults = UserDefaults.standard
        let order = defaults.string(forKey: orderKey).flatMap(AnnouncementOrder.init(rawValue:)) ?? .automatic
        return selectedLanguages(defaults.string(forKey: customLanguagesKey), order: order).contains(.yue)
    }

    static func apply(to content: inout AnnouncementContent, defaults: UserDefaults = .standard) {
        content.company = defaults.string(forKey: companyKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? defaultCompany
        let order = defaults.string(forKey: orderKey).flatMap(AnnouncementOrder.init(rawValue:)) ?? .automatic
        content.customLanguages = selectedLanguages(defaults.string(forKey: customLanguagesKey), order: order)
        content.order = effectiveOrder(order, languages: content.customLanguages)
        content.translatesStreetNames = defaults.object(forKey: bilingualNamesKey) as? Bool ?? true
        for message in AnnouncementMessage.allCases {
            for language in AnnouncementLanguage.allCases.map(\.rawValue) {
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
