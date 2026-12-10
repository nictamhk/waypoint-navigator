import Foundation

struct BranchNames: Codable {
    var base: String
    var forward: String
    var reverse: String

    func name(reversed: Bool) -> String {
        [base, reversed ? reverse : forward].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension SavedRoute {
    var familyKey: String {
        let parts = RouteNumberParts(routeNumber)
        return parts.digits.isEmpty ? (routeNumber.isEmpty ? id.uuidString : routeNumber.uppercased()) : parts.prefix + parts.digits
    }
    var branchSuffix: String { RouteNumberParts(routeNumber).suffix }
    func displayName(reversed: Bool) -> String { branchNames?.name(reversed: reversed) ?? name }

    func nextBranchNumber(in routes: [SavedRoute]) -> String {
        let used = Set(routes.map { $0.routeNumber.uppercased() })
        var index = 0
        while true {
            var n = index
            var suffix = ""
            repeat {
                suffix = String(UnicodeScalar(65 + n % 26)!) + suffix
                n = n / 26 - 1
            } while n >= 0
            let candidate = familyKey + suffix
            if !used.contains(candidate) { return candidate }
            index += 1
        }
    }

    static func segmentNumber(family: String, suffixes: Set<String>, members: Set<String>) -> String {
        if suffixes.count > 1 && suffixes == members { return family + "+" }
        let letters = suffixes.filter { !$0.isEmpty }.sorted()
        let separator = letters.contains(where: { $0.count > 1 }) ? "," : ""
        return family + (suffixes.contains("") && !letters.isEmpty ? "," : "") + letters.joined(separator: separator)
    }
}
