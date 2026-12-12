import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Downloaded OSM responses use stable cells about five kilometres across.
/// A latitude band sets the number of columns so cells stay useful at high latitudes.
public struct OSMAreaCell: Hashable, Sendable {
    private static let bandCount = 4_000
    private static let bandHeight = 180.0 / Double(bandCount)
    let row: Int
    let column: Int

    private static func columns(in row: Int) -> Int {
        let latitude = -90 + (Double(row) + 0.5) * bandHeight
        return max(1, Int((8_000 * cos(latitude * .pi / 180)).rounded()))
    }

    var bounds: OSMBounds {
        let height = Self.bandHeight
        let width = 360 / Double(Self.columns(in: row))
        let south = -90 + Double(row) * height
        let west = -180 + Double(column) * width
        return OSMBounds(south: south, west: west, north: south + height, east: west + width)
    }

    public var identifier: String { "\(row)-\(column)" }

    public var southwest: GeoCoordinate { GeoCoordinate(latitude: bounds.south, longitude: bounds.west) }
    public var northeast: GeoCoordinate { GeoCoordinate(latitude: bounds.north, longitude: bounds.east) }

    public init?(identifier: String) {
        let parts = identifier.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let row = Int(parts[0]), let column = Int(parts[1]),
              (0..<Self.bandCount).contains(row), (0..<Self.columns(in: row)).contains(column) else { return nil }
        self.init(row: row, column: column)
    }

    private init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    static func covering(_ bounds: OSMBounds, limit: Int) -> Set<Self>? {
        func row(_ latitude: Double) -> Int {
            min(bandCount - 1, max(0, Int(floor((latitude + 90) / bandHeight))))
        }
        var cells = Set<Self>()
        for row in row(bounds.south)...row(bounds.north) {
            let count = columns(in: row)
            let width = 360 / Double(count)
            let first = Int(floor((bounds.west + 180) / width))
            let last = Int(floor((bounds.east + 180) / width))
            guard last - first < limit else { return nil }
            for column in first...last {
                cells.insert(Self(row: row, column: (column % count + count) % count))
                if cells.count > limit { return nil }
            }
        }
        return cells
    }
}

struct OSMBounds {
    let south: Double
    let west: Double
    let north: Double
    let east: Double

    /// Keep longitudes continuous across the date line; tile IDs wrap when enumerated.
    static func around(_ a: GeoCoordinate, _ b: GeoCoordinate, padding: Double) -> Self? {
        guard a.latitude.isFinite, b.latitude.isFinite, abs(a.latitude) <= 89, abs(b.latitude) <= 89,
              a.longitude.isFinite, b.longitude.isFinite, abs(a.longitude) <= 180, abs(b.longitude) <= 180,
              padding.isFinite, (0...20_000).contains(padding) else { return nil }
        let latPadding = padding / 110_500
        let south = min(a.latitude, b.latitude) - latPadding
        let north = max(a.latitude, b.latitude) + latPadding
        let lonPadding = padding / LocalFrame(origin: GeoCoordinate(
            latitude: max(abs(south), abs(north)), longitude: a.longitude)).metersPerDegreeLon
        let delta = b.longitude - a.longitude
        let longitude = abs(delta) > 180 ? b.longitude - (delta > 0 ? 360 : -360) : b.longitude
        return Self(south: south, west: min(a.longitude, longitude) - lonPadding,
                    north: north, east: max(a.longitude, longitude) + lonPadding)
    }
}

public enum OSMCache {
    enum AreaProfile: Sendable {
        case regular, roadTrip

        private static let roadTripPrefix = "road-trip-v1/"

        func key(for cell: OSMAreaCell) -> String {
            self == .roadTrip ? Self.roadTripPrefix + cell.identifier : cell.identifier
        }

        static func cell(for key: String) -> (OSMAreaCell, AreaProfile)? {
            if key.hasPrefix(roadTripPrefix) {
                return OSMAreaCell(identifier: String(key.dropFirst(roadTripPrefix.count))).map { ($0, .roadTrip) }
            }
            return OSMAreaCell(identifier: key).map { ($0, .regular) }
        }
    }

    public struct Coverage: Identifiable, Sendable {
        public let cell: OSMAreaCell
        public let bytes: Int64
        public let expiresAt: Date
        let profile: AreaProfile
        public var isRoadTrip: Bool { profile == .roadTrip }
        public var id: String { profile.key(for: cell) }
    }

    public struct Usage: Sendable {
        public let bytes: Int64
        public let storageBytes: Int64
        public let mobileBytes: Int64
        public let responses: Int
        public let areaCells: Int
        public let expiredResponses: Int
        public let nextExpiry: Date?
    }

    public static let retentionDays = 30
    public static let maximumStorageBytes: Int64 = 500_000_000
    public static let mobileDownloadLimit: Int64 = 64_000_000
    public static let nearbyRadius = 20_000.0
    public static let maximumAreaResponseBytes: Int64 = 16 * 1024 * 1024
    private static let store = OSMCacheStore.local

    public static func usage(now: Date = .now) -> Usage {
        (try? store.usage(now: now)) ?? Usage(bytes: 0, storageBytes: 0, mobileBytes: 0,
                                             responses: 0, areaCells: 0, expiredResponses: 0, nextExpiry: nil)
    }

    public static func missingCells(near location: GeoCoordinate, now: Date = .now) -> [OSMAreaCell] {
        let available = availableCells(now: now)
        return nearbyCells(around: location).filter { !available.contains($0) }
    }

    static func nearbyCells(around location: GeoCoordinate) -> [OSMAreaCell] {
        guard let bounds = OSMBounds.around(location, location, padding: nearbyRadius),
              let cells = OSMAreaCell.covering(bounds, limit: 256) else { return [] }
        return cells.compactMap { cell -> (cell: OSMAreaCell, distance: Double)? in
            let bounds = cell.bounds
            guard bounds.south >= -85.05, bounds.north <= 85.05 else { return nil }
            let centre = (bounds.west + bounds.east) / 2
            let longitude = centre + (location.longitude - centre).remainder(dividingBy: 360)
            let closest = GeoCoordinate(latitude: min(max(location.latitude, bounds.south), bounds.north),
                                        longitude: min(max(longitude, bounds.west), bounds.east))
            let wrappedLocation = GeoCoordinate(latitude: location.latitude, longitude: longitude)
            let distance = wrappedLocation.distance(to: closest)
            return distance <= nearbyRadius ? (cell, distance) : nil
        }.sorted {
            if $0.distance != $1.distance { return $0.distance < $1.distance }
            return ($0.cell.row, $0.cell.column) < ($1.cell.row, $1.cell.column)
        }.map(\.cell)
    }

    public static func clear() throws { try store.clear() }

    static func generation() throws -> Int64 { try store.generation() }

    static func reserveMobileDownload(bytes: Int, generation: Int64) throws -> Bool {
        try store.reserveMobileDownload(bytes: Int64(bytes), generation: generation, now: .now)
    }

    public static func coverage(now: Date = .now) -> [Coverage] {
        (try? store.coverage(now: now)) ?? []
    }

    static func availableCells(profile: AreaProfile = .regular, now: Date = .now) -> Set<OSMAreaCell> {
        Set(coverage(now: now).lazy.filter { $0.profile == profile }.map(\.cell))
    }

    static func response(in cell: OSMAreaCell, profile: AreaProfile) -> Data? {
        try? store.response(key: profile.key(for: cell), kind: .area, now: .now)
    }

    static func removeInvalidResponse(in cell: OSMAreaCell, profile: AreaProfile) {
        try? store.removeInvalidArea(key: profile.key(for: cell), now: .now)
    }

    static func queryResponse(key: String) -> Data? {
        try? store.response(key: key, kind: .query, now: .now)
    }

    static func storeQueryResponse(_ data: Data, key: String, generation: Int64, mobileBytes: Int64) {
        try? store.put(data, key: key, kind: .query, fetchedAt: .now, generation: generation, mobileBytes: mobileBytes)
    }

    static func storeAreaData(_ data: Data, for cell: OSMAreaCell, profile: AreaProfile = .regular,
                              generation: Int64, preserving: Set<String> = []) throws {
        guard data.count <= maximumAreaResponseBytes else { throw OSMFeatureProviderError.invalidResponse }
        _ = try OSMFeatureProvider.responseElements(data)
        try store.put(data, key: profile.key(for: cell), kind: .area, fetchedAt: .now,
                      generation: generation, preserving: preserving)
    }

    public static func prune(now: Date = .now) {
        try? store.prune(now: now)
    }
}
