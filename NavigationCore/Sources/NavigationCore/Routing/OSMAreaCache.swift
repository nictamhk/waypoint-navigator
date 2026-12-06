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
    public struct Coverage: Identifiable, Sendable {
        public let cell: OSMAreaCell
        public let bytes: Int64
        public let expiresAt: Date
        public var id: String { cell.identifier }
    }

    public struct Usage: Sendable {
        public let bytes: Int64
        public let responses: Int
        public let areaCells: Int
        public let expiredResponses: Int
        public let nextExpiry: Date?
    }

    public static let retentionDays = 30
    public static let maximumAreaResponseBytes: Int64 = 16 * 1024 * 1024
    private static let areaBudget: Int64 = 150 * 1024 * 1024
    private static let lifetime = TimeInterval(retentionDays * 24 * 3600)
    private static let lock = NSLock()

    static var queryDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("overpass", isDirectory: true)
    }

    private static var areaDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OSMAreaCache-v1", isDirectory: true)
    }

    private struct Entry {
        let url: URL
        let size: Int64
        let expiry: Date
    }

    private static func entries(in directory: URL) -> [Entry] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                  options: [.skipsHiddenFiles])) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "json", let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            return Entry(url: file, size: Int64(values.fileSize ?? 0), expiry: date.addingTimeInterval(lifetime))
        }
    }

    public static func usage(now: Date = .now) -> Usage {
        lock.withLock {
            let area = entries(in: areaDirectory)
            let all = area + entries(in: queryDirectory)
            return Usage(bytes: all.reduce(0) { $0 + $1.size }, responses: all.count,
                         areaCells: area.filter { $0.expiry > now }.count,
                         expiredResponses: all.filter { $0.expiry <= now }.count,
                         nextExpiry: all.lazy.map(\.expiry).filter { $0 > now }.min())
        }
    }

    public static func missingCells(near location: GeoCoordinate, now: Date = .now) -> [OSMAreaCell] {
        guard let bounds = OSMBounds.around(location, location, padding: 5_000),
              let needed = OSMAreaCell.covering(bounds, limit: 36) else { return [] }
        return needed.subtracting(availableCells(now: now)).sorted {
            ($0.row, $0.column) < ($1.row, $1.column)
        }
    }

    public static func coverage(now: Date = .now) -> [Coverage] {
        lock.withLock {
            entries(in: areaDirectory).compactMap { entry in
                guard entry.expiry > now,
                      let cell = OSMAreaCell(identifier: entry.url.deletingPathExtension().lastPathComponent)
                else { return nil }
                return Coverage(cell: cell, bytes: entry.size, expiresAt: entry.expiry)
            }
            .sorted { $0.expiresAt > $1.expiresAt }
        }
    }

    static func availableCells(now: Date = .now) -> Set<OSMAreaCell> {
        lock.withLock {
            Set(entries(in: areaDirectory).compactMap { entry in
                guard entry.expiry > now else { return nil }
                return OSMAreaCell(identifier: entry.url.deletingPathExtension().lastPathComponent)
            })
        }
    }

    static func response(in cell: OSMAreaCell) -> Data? {
        lock.withLock { freshData(at: areaURL(cell)) }
    }

    static func removeInvalidResponse(in cell: OSMAreaCell) {
        lock.withLock {
            let url = areaURL(cell)
            if let current = freshData(at: url), (try? OSMFeatureProvider.responseElements(current)) == nil {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func freshData(at url: URL, now: Date = .now) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
              let date = values.contentModificationDate, date.addingTimeInterval(lifetime) > now else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func areaURL(_ cell: OSMAreaCell) -> URL {
        areaDirectory.appendingPathComponent(cell.identifier + ".json")
    }

    static func storeAreaData(_ data: Data, for cell: OSMAreaCell) throws {
        guard Int64(data.count) <= maximumAreaResponseBytes else { throw OSMFeatureProviderError.invalidResponse }
        _ = try OSMFeatureProvider.responseElements(data)
        try lock.withLock {
            var directory = areaDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            try directory.setResourceValues(resource)
            try data.write(to: areaURL(cell), options: .atomic)
            trimArea(now: .now)
        }
    }

    public static func prune(now: Date = .now) {
        lock.withLock {
            trimArea(now: now)
            for entry in entries(in: queryDirectory) where entry.expiry <= now {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    private static func trimArea(now: Date) {
        let area = entries(in: areaDirectory).sorted { $0.expiry < $1.expiry }
        var remaining = area.reduce(0) { $0 + $1.size }
        for entry in area where entry.expiry <= now || remaining > areaBudget {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { remaining -= entry.size }
        }
    }
}
