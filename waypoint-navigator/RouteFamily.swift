import Foundation

nonisolated struct BranchNames: Codable, Sendable {
    var base: String
    var forward: String
    var reverse: String
    var forwardNameOverride: String? = nil
    var reverseNameOverride: String? = nil

    func name(reversed: Bool) -> String {
        let customName = reversed ? reverseNameOverride : forwardNameOverride
        return customName ?? [base, reversed ? reverse : forward].filter { !$0.isEmpty }.joined(separator: " ")
    }

    mutating func setName(_ name: String, reversed: Bool) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let qualifier: String?
        if title == base {
            qualifier = ""
        } else if title.hasPrefix(base + " ") {
            qualifier = String(title.dropFirst(base.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            qualifier = nil
        }
        if reversed {
            reverse = qualifier ?? ""
            reverseNameOverride = qualifier == nil ? title : nil
        } else {
            forward = qualifier ?? ""
            forwardNameOverride = qualifier == nil ? title : nil
        }
    }
}

extension SavedRoute {
    var familyKey: String {
        let parts = RouteNumberParts(routeNumber)
        return parts.digits.isEmpty ? (routeNumber.isEmpty ? id.uuidString : routeNumber.uppercased()) : parts.prefix + parts.digits
    }
    var branchSuffix: String { RouteNumberParts(routeNumber).suffix }
    nonisolated func displayName(reversed: Bool) -> String { branchNames?.name(reversed: reversed) ?? name }

    func nextBranchNumber(in routes: [SavedRoute]) -> String? {
        let used = Set(routes.map { $0.routeNumber.uppercased() })
        for index in 0..<(26 + 26 * 26) {
            var n = index
            var suffix = ""
            repeat {
                suffix = String(UnicodeScalar(65 + n % 26)!) + suffix
                n = n / 26 - 1
            } while n >= 0
            let candidate = familyKey + suffix
            if !used.contains(candidate) { return candidate }
        }
        return nil
    }

    static func segmentNumber(family: String, suffixes: Set<String>, members: Set<String>) -> String {
        if suffixes.count > 1 && suffixes == members { return family + "+" }
        let letters = suffixes.filter { !$0.isEmpty }.sorted()
        let separator = letters.contains(where: { $0.count > 1 }) ? "," : ""
        return family + (suffixes.contains("") && !letters.isEmpty ? "," : "") + letters.joined(separator: separator)
    }
}
