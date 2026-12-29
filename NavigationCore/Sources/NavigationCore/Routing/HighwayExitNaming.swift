import Foundation

enum HighwayExitNaming {
    struct Label {
        let title: String
        let names: [String: String]
        var isExitNumberOnly = false
    }

    private static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private static func joined(_ values: [String?]) -> String? {
        var seen = Set<String>()
        let parts = values.compactMap { $0 }.flatMap {
            $0.components(separatedBy: CharacterSet(charactersIn: ";|"))
        }.compactMap { clean($0) }.filter { seen.insert($0.lowercased()).inserted }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static let streetTag = "x-stopsalong-exit-streets"

    // Keep the sign text available so changing the bilingual setting also affects saved stops.
    private struct Sign: Codable {
        let prefix: String
        let streets: [String]
        let suffix: String

        func render(_ language: String, translates: Bool = true, spoken: Bool = false) -> String {
            prefix + StreetNameNormalizer.exitStreets(streets, language: language, translates: translates,
                                                       spoken: spoken) + suffix
        }
    }

    static func localizedLabel(_ names: LocalizedText, language: String, translates: Bool, spoken: Bool) -> String? {
        if language == "zh" || language.hasPrefix("zh-"), names.values[StreetNameNormalizer.featureTag] == "highway-exit" {
            return names.resolved(preferring: [language, "yue"])
        }
        guard !translates || spoken, let data = names.values[streetTag]?.data(using: .utf8),
              let sign = (try? JSONDecoder().decode([String: Sign].self, from: data))?[language],
              names.values[language] == sign.render(language) else { return nil }
        return sign.render(language, translates: translates, spoken: spoken)
    }

    private static func prefix(_ number: String?, language: String, hasDetail: Bool) -> String {
        guard let number else { return "" }
        switch language {
        case "fr": return "Sortie " + number + (hasDetail ? " : " : "")
        case "yue": return number + "號出口" + (hasDetail ? "：" : "")
        default: return "Exit " + number + (hasDetail ? ": " : "")
        }
    }

    static func junctionNumber(_ tags: [String: String]) -> String? {
        clean(tags["junction:ref"]) ?? clean(tags["ref"])
    }

    /// Prefer tags for the actual ramp direction. Never mix forward/backward lane values.
    /// With no directional information (junction nodes), only use undirected values.
    static func label(tags: [String: String], direction: String? = nil, junctionNumber: String? = nil) -> Label? {
        func localizedKeys(_ base: String, language: String) -> [String] {
            if let direction { return ["\(base):\(direction):\(language)", "\(base):\(language):\(direction)", "\(base):\(language)"] }
            return ["\(base):\(language)"]
        }
        func value(_ base: String, language: String?) -> String? {
            var keys: [String] = []
            if direction != nil, let language { keys += localizedKeys(base, language: language).dropLast() }
            if let direction { keys.append("\(base):\(direction)") }
            if let language { keys.append("\(base):\(language)") }
            keys.append(base)
            return keys.lazy.compactMap { clean(tags[$0]) }.first
        }
        let languages = ["en", "fr", "yue"]
        func field(_ base: String, _ language: String) -> String? {
            let codes = language == "yue" ? ["yue", "zh-HK", "zh-Hant", "zh"] : [language]
            for code in codes where localizedKeys(base, language: code).contains(where: { clean(tags[$0]) != nil }) {
                if let text = value(base, language: code) { return text }
            }
            return value(base, language: nil)
        }
        func fallback(_ base: String) -> String? {
            value(base, language: nil) ?? field(base, "en") ?? field(base, "fr") ?? field(base, "yue")
        }
        let connecting = fallback("destination:ref")
        let explicitNumber = value("junction:ref", language: nil) ?? value("ref", language: nil)
        let number = explicitNumber ?? junctionNumber ?? connecting
        let commonStreet = fallback("destination:street")
        let commonDestination = fallback("destination")
        let road = connecting == number ? nil : connecting
        let fallbackKey = ["destination:lanes", "exit_to", "name"].first { fallback($0) != nil }
        let hasDetail = commonStreet != nil || commonDestination != nil || road != nil || fallbackKey != nil
        guard hasDetail || explicitNumber != nil || connecting != nil else { return nil }
        if number == nil, commonStreet == nil {
            // Keep unnumbered signposts in their original language, favouring the most complete sign.
            let bases = ["destination", "destination:lanes", "exit_to"]
            func description(_ language: String?) -> String? {
                for base in bases {
                    if let text = joined([value(base, language: language)]) { return text }
                }
                return nil
            }
            var names: [String: String] = [:]
            var title = description(nil)
            for language in languages {
                let hasTranslation = bases.contains { base in
                    localizedKeys(base, language: language).contains { clean(tags[$0]) != nil }
                }
                guard hasTranslation, let text = description(language) else { continue }
                names[language] = text
                if text.components(separatedBy: " · ").count > (title?.components(separatedBy: " · ").count ?? 0) {
                    title = text
                }
            }
            if let title {
                names["default"] = title
                return Label(title: title, names: names)
            }
            guard let name = fallback("name") else { return nil }
            names["default"] = name
            for language in languages {
                names[language] = localizedKeys("name", language: language).lazy.compactMap { clean(tags[$0]) }.first
            }
            return Label(title: name, names: names)
        }

        var names = [StreetNameNormalizer.featureTag: "highway-exit"]
        var signs: [String: Sign] = [:]
        for language in languages {
            let street = field("destination:street", language) ?? commonStreet
            let parts = street?.components(separatedBy: CharacterSet(charactersIn: ";|")).compactMap(clean) ?? []
            let routeRef = road == nil ? nil : field("destination:ref", language) ?? road
            var detail = joined([routeRef, field("destination", language) ?? commonDestination])
            if parts.isEmpty, detail == nil, let fallbackKey {
                let text = field(fallbackKey, language) ?? fallback(fallbackKey)
                detail = fallbackKey == "name" ? text : joined([text])
            }
            let start = prefix(number, language: language, hasDetail: hasDetail)
            if !parts.isEmpty, language != "yue" {
                let sign = Sign(prefix: start, streets: parts, suffix: detail.map { " - " + $0 } ?? "")
                signs[language] = sign
                names[language] = sign.render(language)
            } else {
                let streets = StreetNameNormalizer.exitStreets(parts, language: language, translates: false, spoken: false)
                names[language] = start + [clean(streets), detail].compactMap { $0 }.joined(separator: " - ")
            }
        }
        if !signs.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(signs) { names[streetTag] = String(decoding: data, as: UTF8.self) }
        }
        guard let title = names["en"] else { return nil }
        names["default"] = title
        return Label(title: title, names: names, isExitNumberOnly: !hasDetail)
    }

    /// Used for synthetic/legacy StopFeatures as well as parsed OSM features.
    static func label(name: String?, detail: String?, ref: String?, names: [String: String]) -> Label? {
        if let number = clean(ref) {
            var tags = ["ref": number]
            tags["destination"] = clean(detail)
            tags["name"] = clean(name)
            for language in ["en", "fr", "yue", "zh"] { tags["name:" + language] = names[language] }
            return label(tags: tags)
        }
        if let title = clean(detail) ?? clean(name) ?? clean(names["en"]) ?? clean(names["fr"]) {
            // Raw localized feature names must not override destination details.
            let localized = clean(detail) == nil
            var variants = localized ? names : [:]
            variants["default"] = title
            return Label(title: title, names: variants)
        }
        return nil
    }
}
