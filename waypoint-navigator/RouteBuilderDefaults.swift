import Foundation

struct RouteBuilderDefaults: Codable {
    enum StopPreset: Int, CaseIterable {
        case local, area, regional, express

        var title: String {
            switch self {
            case .local: String(localized: "Local")
            case .area: String(localized: "Area")
            case .regional: String(localized: "Regional")
            case .express: String(localized: "Express")
            }
        }
    }

    static let storageKey = "routeBuilderDefaults"
    static let distanceRange = 100.0...5_000.0
    static let roadTripRange = 0.5...8.0

    var stopIntervals = [200.0, 300.0, 500.0, 1_000.0]
    var defaultStopIndex = StopPreset.regional.rawValue
    var roadTripHours = [1.0, 2.0, 4.0]
    var defaultRoadTripIndex = 1
    var usesExpressways = false

    var defaultStopInterval: Double { stopIntervals[defaultStopIndex] }
    var defaultRoadTripHours: Double { roadTripHours[defaultRoadTripIndex] }

    var isValid: Bool {
        stopIntervals.count == StopPreset.allCases.count &&
            stopIntervals.indices.contains(defaultStopIndex) &&
            stopIntervals.allSatisfy(Self.distanceRange.contains) &&
            zip(stopIntervals, stopIntervals.dropFirst()).allSatisfy { $0.0 < $0.1 } &&
            roadTripHours.count == 3 &&
            roadTripHours.indices.contains(defaultRoadTripIndex) &&
            roadTripHours.allSatisfy(Self.roadTripRange.contains)
    }

    static func load(_ data: Data) -> Self {
        guard let stored = try? JSONDecoder().decode(Self.self, from: data), stored.isValid else { return Self() }
        return stored
    }
}
