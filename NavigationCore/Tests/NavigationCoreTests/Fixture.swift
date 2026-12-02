import NavigationCore

enum Fixture {
    static let origin = GeoCoordinate(latitude: 45, longitude: -75)

    static func path(_ offsets: [(east: Double, north: Double)]) -> [GeoCoordinate] {
        offsets.map { origin.offset(eastMeters: $0.east, northMeters: $0.north) }
    }
}
