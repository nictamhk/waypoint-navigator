import Foundation

/// Offline parsing of street generics. The distinctive name is copied from the source.
public enum StreetNameNormalizer {
    public struct SpeechName: Equatable, Sendable {
        public let text: String
        public let language: String

        public init(text: String, language: String) {
            self.text = text
            self.language = language
        }
    }

    // This private-use tag travels with source names in the existing waypoint store.
    public static let featureTag = "x-stopsalong-feature"
    public static let streetFallbackTag = "x-stopsalong-street-fallback"
    public static let intersectionTag = "x-stopsalong-intersection"

    private struct StreetType: Sendable {
        let full: String
        let aliases: [String]
        let target: String
        let abbreviation: String

        init(_ full: String, _ aliases: [String], _ target: String, _ abbreviation: String) {
            self.full = full; self.aliases = aliases; self.target = target; self.abbreviation = abbreviation
        }
    }

    private static let english: [StreetType] = [
        .init("Street", ["St"], "Rue", "rue"), .init("Avenue", ["Ave", "Av"], "Avenue", "av"),
        .init("Boulevard", ["Blvd", "Boul"], "Boulevard", "boul"), .init("Road", ["Rd"], "Chemin", "ch"),
        .init("Drive", ["Dr"], "Promenade", "prom"), .init("Crescent", ["Cres", "Cr"], "Croissant", "crois"),
        .init("Court", ["Ct", "Crt"], "Cour", "cour"), .init("Circle", ["Cir"], "Cercle", "cer"),
        .init("Lane", ["Ln"], "Ruelle", "ruelle"), .init("Alley", ["Aly"], "Allée", "allée"),
        .init("Place", ["Pl"], "Place", "place"), .init("Square", ["Sq"], "Carré", "carré"),
        .init("Terrace", ["Ter", "Terr"], "Terrasse", "tsse"), .init("Parkway", ["Pkwy", "Pky"], "Promenade", "prom"),
        .init("Highway", ["Hwy"], "Route", "rte"), .init("Expressway", ["Expy"], "Autoroute", "aut"),
        .init("Freeway", ["Fwy"], "Autoroute", "aut"), .init("Concession", ["Conc"], "Concession", "conc"),
        .init("Range", ["Rg"], "Rang", "rang"), .init("Path", [], "Sentier", "sentier"),
        .init("Trail", ["Trl", "Tr"], "Sentier", "sentier"), .init("Passage", ["Pass"], "Passage", "passage"),
        .init("Point", ["Pt"], "Pointe", "pte"), .init("Wharf", ["Whart"], "Quai", "quai"),
        .init("Quay", [], "Quai", "quai"), .init("Route", ["Rte"], "Route", "rte"),
        .init("Interchange", ["IC"], "Échangeur", "éch")
    ]

    private static let french: [StreetType] = [
        .init("Rue", [], "Street", "St"), .init("Avenue", ["Av"], "Avenue", "Av"),
        .init("Boulevard", ["Boul"], "Boulevard", "Blvd"), .init("Chemin", ["Ch"], "Road", "Rd"),
        .init("Promenade", ["Prom"], "Drive", "Dr"), .init("Croissant", ["Crois"], "Crescent", "Cres"),
        .init("Terrasse", ["Tsse"], "Terrace", "Terr"), .init("Carré", ["Car"], "Square", "Sq"),
        .init("Cour", [], "Court", "Ct"), .init("Ruelle", ["Rle"], "Lane", "Ln"),
        .init("Allée", ["All"], "Alley", "Alley"), .init("Cercle", ["Cer"], "Circle", "Cir"),
        .init("Place", ["Pl"], "Place", "Pl"), .init("Autoroute", ["Aut"], "Highway", "Hwy"),
        .init("Route", ["Rte"], "Route", "Rte"), .init("Rang", [], "Range", "Range"),
        .init("Concession", ["Conc"], "Concession", "Conc"), .init("Sentier", ["Sent"], "Trail", "Tr"),
        .init("Quai", [], "Wharf", "Whart"), .init("Échangeur", ["Éch"], "Interchange", "IC"),
        .init("Passage", [], "Passage", "Pass"), .init("Pointe", ["Pte"], "Point", "Pt")
    ]

    private struct Direction: Sendable {
        let en: String
        let enShort: String
        let fr: String
        let frShort: String
        init(_ en: String, _ enShort: String, _ fr: String, _ frShort: String) {
            self.en = en; self.enShort = enShort; self.fr = fr; self.frShort = frShort
        }

        func matches(_ key: String, french: Bool) -> Bool {
            key == StreetNameNormalizer.key(french ? fr : en) || key == (french ? frShort : enShort).lowercased()
        }
    }

    private static let directions: [Direction] = [
        .init("North", "N", "Nord", "N"), .init("South", "S", "Sud", "S"),
        .init("East", "E", "Est", "E"), .init("West", "W", "Ouest", "O"),
        .init("Northeast", "NE", "Nord-Est", "NE"), .init("Northwest", "NW", "Nord-Ouest", "NO"),
        .init("Southeast", "SE", "Sud-Est", "SE"), .init("Southwest", "SW", "Sud-Ouest", "SO")
    ]

    private struct Street {
        let type: StreetType
        let generic: String
        let distinctive: String
        let source: String
        let direction: Direction?
        let directionToken: String?
        var numberedRoad = false

        private var civicAddress: (number: Substring, street: Substring)? {
            guard let separator = distinctive.firstIndex(where: \.isWhitespace) else { return nil }
            let first = distinctive[..<separator]
            let number = first.last == "," ? first.dropLast() : first
            guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return (number, distinctive[separator...].drop(while: \.isWhitespace))
        }

        func render(_ language: String, spoken: Bool, frenchStopFallback: Bool = false,
                    abbreviateTranslation: Bool = false) -> String {
            let translates = source != language
            let head: String
            if translates {
                let target = numberedRoad && language == "fr" ? "Autoroute" : type.target
                let abbreviation = numberedRoad && language == "fr" ? "aut" : type.abbreviation
                head = spoken || (!abbreviateTranslation && key(generic) == key(type.full)) ? target : abbreviation
            } else {
                head = spoken ? type.full : generic
            }
            let address = language == "fr" && translates ? civicAddress : nil
            let formatFrenchStop = frenchStopFallback && language == "fr" && translates
            let genericName = formatFrenchStop || address != nil ? head.lowercased() : head
            let streetName = address.map { String($0.street) } ?? distinctive
            let specificName = formatFrenchStop
                ? streetName.split(whereSeparator: \.isWhitespace).joined(separator: "-") : streetName
            let street = language == "fr" || numberedRoad
                ? "\(genericName) \(specificName)" : "\(specificName) \(genericName)"
            let name = address.map { "\($0.number), \(street)" } ?? street
            guard let direction else { return name }
            let full = language == "fr" ? direction.fr : direction.en
            let short = language == "fr" ? direction.frShort : direction.enShort
            let wasShort = key(directionToken ?? "") != key(source == "fr" ? direction.fr : direction.en)
            return name + " " + (spoken ? full : translates ? (wasShort ? short : full) : directionToken ?? full)
        }
    }

    private static func key(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_CA"))
            .lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: "-", with: "")
    }

    private static func parse(_ name: String, hint: String?) -> Street? {
        var tokens = name.split(whereSeparator: \.isWhitespace)
        if let last = tokens.last, ["nb", "sb", "eb", "wb", "northbound", "southbound", "eastbound", "westbound"]
            .contains(key(String(last).trimmingCharacters(in: CharacterSet(charactersIn: "()[]")))) {
            tokens.removeLast()
        }
        guard tokens.count >= 2 else { return nil }
        if name.range(of: #"\s+at\s+"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        let first = String(tokens[0])
        let firstKey = key(first)
        if ["montee", "cote", "impasse", "carrefour"].contains(firstKey) ||
            name.range(of: #"^\d+(?:e|er|re|ème)\s+"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }
        func find(_ word: String, in types: [StreetType]) -> StreetType? {
            let token = key(word)
            return types.first { key($0.full) == token || $0.aliases.contains { key($0) == token } }
        }
        let remainder = String(name[tokens[1].startIndex..<tokens.last!.endIndex])
        if remainder.range(of: #"^[0-9]+[A-Za-z]?(?:-[0-9]+)?$"#, options: .regularExpression) != nil,
           ["highway", "hwy", "expressway", "expy", "freeway", "fwy"].contains(firstKey),
           let type = find(first, in: english) {
            return Street(type: type, generic: first, distinctive: remainder, source: "en",
                          direction: nil, directionToken: nil, numberedRoad: true)
        }

        func candidate(french isFrench: Bool) -> Street? {
            var end = tokens.count - 1
            var direction: Direction?
            var directionToken: String?
            if end > 1, !isFrench || !["de", "du", "des", "la", "le", "les"].contains(key(String(tokens[end - 1]))) {
                let tail = String(tokens[end])
                if let match = directions.first(where: { $0.matches(key(tail), french: isFrench) }) {
                    direction = match
                    directionToken = tail
                    end -= 1
                }
            }
            guard end >= 1 else { return nil }
            let generic = String(tokens[isFrench ? 0 : end])
            guard let type = find(generic, in: isFrench ? french : english) else { return nil }
            let start = tokens[isFrench ? 1 : 0].startIndex
            let finish = tokens[isFrench ? end : end - 1].endIndex
            let distinctive = String(name[start..<finish])
            let numbered = isFrench && ["Autoroute", "Route"].contains(type.full)
                && distinctive.range(of: #"^[0-9]+[A-Za-z]?(?:-[0-9]+)?$"#, options: .regularExpression) != nil
            return Street(type: type, generic: generic, distinctive: distinctive, source: isFrench ? "fr" : "en",
                          direction: direction, directionToken: directionToken, numberedRoad: numbered)
        }
        let en = candidate(french: false)
        let fr = candidate(french: true)
        if let en, let fr {
            if hint == "fr" { return fr }
            if hint == "en" || ["avenue", "boulevard", "place"].contains(firstKey) { return en }
            if ["Avenue", "Boulevard", "Place"].contains(en.type.full) { return fr }
            return nil
        }
        return en ?? fr
    }

    private static func components(_ name: String, street: Bool) -> [String] {
        guard street else { return [name] }
        if name.contains("/") || name.contains("@") {
            // Explicit separators are structural, while “at” inside a component may be a proper name.
            return name.split(whereSeparator: { $0 == "/" || $0 == "@" }).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        }
        let joined = name.components(separatedBy: " & ")
        if joined.count > 1, joined.allSatisfy({ parse($0, hint: nil) != nil || isHyphenatedSaintName($0) }) { return joined }
        let parts = StopNaming.announcementComponents(for: name)
        guard parts.count == 2, parts.allSatisfy({
            parse($0, hint: nil) != nil || isHyphenatedSaintName($0)
                || $0.range(of: #"^[\p{L}’'-]+$"#, options: .regularExpression) != nil
        }) else { return [name] }
        return parts
    }

    private static func selection(_ names: LocalizedText, original: String?, language: String) -> (String, String?)? {
        let preferred = language == "yue"
            ? names.resolved(preferring: ["yue"]) ?? names.values["zh-hk"] ?? names.values["zh-HK"]
                ?? names.values["zh-hant-hk"] ?? names.values["zh-Hant-HK"]
            : names.resolved(preferring: [language])
        if let preferred { return (preferred, language) }
        if language == "fr", names.values[streetFallbackTag] == "en",
           let english = names.resolved(preferring: ["en"]) { return (english, "en") }
        if let original = original ?? names.values["default"] { return (original, nil) }
        for code in ["en", "fr", "yue"] {
            if let value = names.resolved(preferring: [code]) { return (value, code) }
        }
        return names.values.sorted { $0.key < $1.key }.first(where: { !isMetadata($0.key) }).map { ($0.value, $0.key) }
    }

    public static func isMetadata(_ key: String) -> Bool {
        key == featureTag || key == intersectionTag || key == streetFallbackTag || key == HighwayExitNaming.streetTag
    }

    // Match both versions of the same signed street before generating any missing translations.
    static func exitStreets(_ parts: [String], language: String, translates: Bool, spoken: Bool) -> String {
        var streets: [String] = []
        var indices: [String: Int] = [:]
        for part in parts {
            let parsed = parse(part, hint: nil)
            let identity = key(parsed?.render("en", spoken: true) ?? part)
            if let index = indices[identity] {
                if parsed?.source == language { streets[index] = part }
            } else {
                indices[identity] = streets.count
                streets.append(part)
            }
        }
        return streets.map { part in
            guard let street = parse(part, hint: nil) else { return part }
            if !translates { return part }
            if spoken { return street.render(language, spoken: true) }
            if street.source == language {
                guard language == "fr" else { return part }
                return street.generic.lowercased() + part.dropFirst(street.generic.count)
            }
            return street.render(language, spoken: false, abbreviateTranslation: language == "fr")
        }.joined(separator: "; ")
    }

    public static func streetLanguage(of name: String) -> String? {
        isHyphenatedSaintName(name) ? "fr" : parse(name, hint: nil)?.source
    }

    private static func intersection(_ names: LocalizedText) -> [LocalizedText]? {
        guard let data = names.values[intersectionTag]?.data(using: .utf8),
              let parts = try? JSONDecoder().decode([[String: String]].self, from: data), parts.count > 1 else { return nil }
        return parts.map(LocalizedText.init)
    }

    private static let frenchSaintAbbreviation = #"(?i)\bSt(?:\.(?=\h+\p{L})|(?=[\-‐‑]\p{L}))"#

    private static func isHyphenatedSaintName(_ name: String) -> Bool {
        name.range(of: #"(?i)\b(?:St|Saint)[\-‐‑]\p{L}"#, options: .regularExpression) != nil
    }

    public static func pronunciation(_ name: String, language: String) -> SpeechName {
        speechName(name, language: isHyphenatedSaintName(name) ? "fr" : language)
    }

    private static let directionAbbreviation = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}'’\-])(?:[NS]\.?[EWO]|[NSEWO])\.?(?![\p{L}\p{N}'’\-])"#
    )

    public static func expandingDirections(in name: String, language: String) -> String {
        guard language == "en" || language == "fr" else { return name }
        let french = language == "fr"
        var expanded = name
        for match in directionAbbreviation.matches(in: name, range: NSRange(name.startIndex..., in: name)).reversed() {
            guard let range = Range(match.range, in: name) else { continue }
            let token = name[range]
            let abbreviation = token.filter { $0 != "." }
            if abbreviation.count == 1 {
                let before = name[..<range.lowerBound].last { !$0.isWhitespace }
                let after = name[range.upperBound...].first { !$0.isWhitespace }
                let endsName = after.map { "/@,;)".contains($0) } ?? true
                let startsName = !token.hasSuffix(".") && (before.map { "/@(".contains($0) } ?? true)
                guard startsName || endsName else { continue }
            }
            guard let direction = directions.first(where: { (french ? $0.frShort : $0.enShort) == abbreviation }) else { continue }
            expanded.replaceSubrange(range, with: french ? direction.fr : direction.en)
        }
        return expanded
    }

    private static func speechName(_ name: String, language: String) -> SpeechName {
        let text = language == "fr"
            ? name.replacingOccurrences(of: frenchSaintAbbreviation, with: "Saint", options: .regularExpression)
            : name
        return SpeechName(text: expandingDirections(in: text, language: language), language: language)
    }

    private static func inferredLanguage(_ name: String, requestedLanguage: String, inQuebec: Bool,
                                         dictionaryMatches: (String, String) -> Bool) -> String {
        if name.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value) }) {
            return "yue"
        }
        if name.range(of: #"[àâçéèêëîïôùûüÿœæ]|\b(?:rue|chemin|montée|côte|impasse|carrefour|gare|église|du|des)\b|\bd['’]|^\d+(?:e|er|re)\s"#,
                      options: [.regularExpression, .caseInsensitive]) != nil { return "fr" }
        if requestedLanguage == "fr", name.range(of: frenchSaintAbbreviation, options: .regularExpression) != nil {
            return "fr"
        }
        let regionalLanguage = inQuebec ? "fr" : "en"
        let otherLanguage = inQuebec ? "en" : "fr"
        if dictionaryMatches(name, otherLanguage) {
            if !dictionaryMatches(name, regionalLanguage) { return otherLanguage }
            if requestedLanguage == "en" || requestedLanguage == "fr" { return requestedLanguage }
        }
        return regionalLanguage
    }

    public static func displayName(_ names: LocalizedText, original: String? = nil, language: String,
                                   translates: Bool = true) -> String? {
        if let exit = HighwayExitNaming.localizedLabel(names, language: language, translates: translates, spoken: false) {
            return exit
        }
        guard let (text, suppliedLanguage) = selection(names, original: original, language: language) else { return nil }
        guard translates, suppliedLanguage != language, names.values[featureTag] == nil,
              language == "en" || language == "fr" else { return text }
        if names.values[streetFallbackTag] == nil, let intersection = intersection(names) {
            return intersection.compactMap { displayName($0, language: language) }.joined(separator: " / ")
        }
        let parts = components(text, street: true)
        let localized = parts.map { part in
            guard language != "en" || !isHyphenatedSaintName(part) else { return part }
            return parse(part, hint: suppliedLanguage)?.render(language, spoken: false,
                frenchStopFallback: names.values[streetFallbackTag] == "en") ?? part
        }
        return localized == parts ? text : localized.joined(separator: " / ")
    }

    public static func spokenName(_ names: LocalizedText, original: String? = nil, language: String,
                                  translates: Bool = true, inQuebec: Bool = false,
                                  dictionaryMatches: (String, String) -> Bool = { _, _ in false }) -> [SpeechName] {
        if let exit = HighwayExitNaming.localizedLabel(names, language: language, translates: translates, spoken: true) {
            return [speechName(exit, language: language)]
        }
        guard let (text, suppliedLanguage) = selection(names, original: original, language: language) else { return [] }
        let street = names.values[featureTag] == nil
        if street, suppliedLanguage != language, names.values[streetFallbackTag] == nil,
           let intersection = intersection(names) {
            return intersection.flatMap {
                spokenName($0, language: language, translates: translates, inQuebec: inQuebec,
                           dictionaryMatches: dictionaryMatches)
            }
        }
        return components(text, street: street).map { part in
            let parsed = street ? parse(part, hint: suppliedLanguage) : nil
            if isHyphenatedSaintName(part) {
                let rendered = parsed.map { $0.render(translates ? "fr" : $0.source, spoken: true) } ?? part
                return speechName(rendered, language: "fr")
            }
            guard let parsed else {
                let source = suppliedLanguage ?? inferredLanguage(part, requestedLanguage: language,
                                                                  inQuebec: inQuebec, dictionaryMatches: dictionaryMatches)
                if suppliedLanguage == nil, source != language,
                   !part.contains(where: \.isWhitespace) || expandingDirections(in: part, language: source) == part,
                   expandingDirections(in: part, language: language) != part {
                    return speechName(part, language: language)
                }
                return speechName(part, language: source)
            }
            let target = translates && suppliedLanguage != language && (language == "en" || language == "fr")
                ? language : parsed.source
            return speechName(parsed.render(target, spoken: true,
                                           frenchStopFallback: names.values[streetFallbackTag] == "en"), language: target)
        }
    }

    public static func markingNonStreet(_ names: [String: String]) -> [String: String] {
        var names = names
        names[featureTag] = "non-street"
        return names
    }
}
