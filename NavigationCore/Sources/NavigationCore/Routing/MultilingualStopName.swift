import Foundation

/// A display label and the actual localized variants supplied by a naming source.
/// Missing translations stay missing; callers may fall back to the display label.
public struct MultilingualStopName: Sendable, Equatable, Codable {
    public let title: String
    public let names: [String: String]

    public init?(names: [String: String], defaultTitle: String? = nil) {
        var values: [String: String] = [:]
        for key in names.keys.sorted() {
            guard let value = names[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            let normalized = key.lowercased()
            if values[normalized] == nil { values[normalized] = value }
        }
        let explicit = defaultTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title = explicit.flatMap({ $0.isEmpty ? nil : $0 })
            ?? values["default"] ?? values["en"] ?? values["fr"]
            ?? values.sorted(by: { $0.key < $1.key }).first(where: { !StreetNameNormalizer.isMetadata($0.key) })?.value else { return nil }
        values["default"] = title
        self.title = title
        self.names = values
    }

    public func name(for language: String) -> String {
        let code = language.lowercased()
        return names[code] ?? names[String(code.split(separator: "-").first ?? "")] ?? title
    }

    /// Compose names for the same entities, preserving actual localized components.
    /// Shared proper nouns use their default name if no localized variant exists.
    public static func combining(_ parts: [MultilingualStopName], separator: String,
                                 streetIntersection: Bool = false) -> MultilingualStopName? {
        guard !parts.isEmpty else { return nil }
        let languages = Set(parts.flatMap { $0.names.keys }).filter { $0 != "default" && !StreetNameNormalizer.isMetadata($0) }
        var names: [String: String] = [:]
        for language in languages {
            if streetIntersection, parts.contains(where: { $0.names[language] == nil }) { continue }
            names[language] = parts.map { $0.name(for: language) }.joined(separator: separator)
        }
        if streetIntersection {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(parts.map(\.names)) {
                names[StreetNameNormalizer.intersectionTag] = String(decoding: data, as: UTF8.self)
            }
        }
        return MultilingualStopName(names: names, defaultTitle: parts.map(\.title).joined(separator: separator))
    }

    public func appending(_ suffix: String) -> MultilingualStopName {
        // A nonempty existing title remains nonempty after a suffix is appended.
        MultilingualStopName(names: names.mapValues { $0 + suffix }, defaultTitle: title + suffix)!
    }

    public func qualified(by municipality: MultilingualStopName) -> MultilingualStopName {
        var qualified: [String: String] = [:]
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        for language in Set(names.keys).union(municipality.names.keys) where !StreetNameNormalizer.isMetadata(language) {
            let name = self.name(for: language)
            let locality = municipality.name(for: language)
            let alreadyQualified = name.compare(locality, options: options) == .orderedSame
                || name.range(of: ", " + locality, options: options.union([.anchored, .backwards])) != nil
            qualified[language] = alreadyQualified ? name : "\(name), \(locality)"
        }
        return MultilingualStopName(names: qualified) ?? self
    }
}
