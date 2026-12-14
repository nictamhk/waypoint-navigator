import Foundation

/// Formatting for highway stops. OSM destination:ref identifies a connecting road;
/// junction:ref/ref identifies the exit itself and is only used as a last resort.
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

    /// Prefer tags for the actual ramp direction. Never mix forward/backward lane values.
    /// With no directional information (junction nodes), only use undirected values.
    static func label(tags: [String: String], direction: String? = nil) -> Label? {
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
        func destination(_ language: String?) -> String? {
            let primary = joined(["destination:street", "destination:ref", "destination"].map {
                value($0, language: language)
            })
            if let primary { return primary }
            if let lanes = joined([value("destination:lanes", language: language)]) { return lanes }
            return joined([value("exit_to", language: language)])
        }
        let common = destination(nil)
        func localizedDestination(_ language: String) -> String? {
            let kinds = ["destination:street", "destination:ref", "destination", "destination:lanes", "exit_to"]
            guard kinds.contains(where: { base in localizedKeys(base, language: language).contains { clean(tags[$0]) != nil } })
            else { return nil }
            return destination(language)
        }
        let english = localizedDestination("en")
        let french = localizedDestination("fr")
        // Localized tags may provide more complete signposts than the untagged data.
        let titleCandidate = [common, english, french].compactMap { $0 }.enumerated().max {
            let lhs = $0.element.components(separatedBy: " · ").count
            let rhs = $1.element.components(separatedBy: " · ").count
            return lhs == rhs ? $0.offset > $1.offset : lhs < rhs
        }?.element
        if let title = titleCandidate {
            return Label(title: title, names: ["default": title, "en": english, "fr": french].compactMapValues { $0 })
        }
        if let title = value("name", language: nil) ?? value("name", language: "en") ?? value("name", language: "fr") {
            var names = ["default": title]
            for language in ["en", "fr"] {
                names[language] = localizedKeys("name", language: language).lazy.compactMap { clean(tags[$0]) }.first
            }
            return Label(title: title, names: names)
        }
        guard let ref = clean(tags["junction:ref"]) ?? clean(tags["ref"]) else { return nil }
        return Label(title: "Exit \(ref)", names: ["default": "Exit \(ref)", "en": "Exit \(ref)", "fr": "Sortie \(ref)"], isExitNumberOnly: true)
    }

    /// Used for synthetic/legacy StopFeatures as well as parsed OSM features.
    static func label(name: String?, detail: String?, ref: String?, names: [String: String]) -> Label? {
        if let title = clean(detail) ?? clean(name) ?? clean(names["en"]) ?? clean(names["fr"]) {
            // Raw localized feature names must not override destination details.
            let localized = clean(detail) == nil
            var variants = localized ? names : [:]
            variants["default"] = title
            return Label(title: title, names: variants)
        }
        guard let ref = clean(ref) else { return nil }
        return Label(title: "Exit \(ref)", names: ["default": "Exit \(ref)", "en": "Exit \(ref)", "fr": "Sortie \(ref)"], isExitNumberOnly: true)
    }
}
