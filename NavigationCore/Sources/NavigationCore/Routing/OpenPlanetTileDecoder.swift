import Foundation

// GeoDesk GOB 2.0 uses little-endian archive records and varint tile records.
// Read a base snapshot only. The planner needs tags, positions and road shapes;
// relation memberships and edit deltas are outside the cache's data model.
extension OpenPlanetData {
    struct BinaryReader {
        private let data: Data
        private var position = 0
        var remaining: Int { data.count - position }

        init(_ data: Data) { self.data = data }

        mutating func byte() throws -> Int {
            guard remaining > 0 else { throw ImportError.invalidArchive }
            let value = data[position]
            position += 1
            return Int(value)
        }

        mutating func unsigned() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                let value = try byte()
                guard shift < 63 || value < 2 else { throw ImportError.invalidArchive }
                result |= UInt64(value & 127) << shift
                if value < 128 { return result }
            }
            throw ImportError.invalidArchive
        }

        mutating func count(maximum: Int = 64 * 1024 * 1024) throws -> Int {
            let value = try unsigned()
            guard value <= UInt64(maximum) else { throw ImportError.invalidArchive }
            return Int(value)
        }

        mutating func bytes(_ count: Int) throws -> Data {
            guard count <= remaining else { throw ImportError.invalidArchive }
            let start = position
            position += count
            return data.subdata(in: start..<position)
        }

        mutating func string() throws -> String {
            let length = try count(maximum: 16_383)
            guard length <= remaining else { throw ImportError.invalidArchive }
            let start = position
            position += length
            return String(decoding: data[start..<position], as: UTF8.self)
        }

        mutating func skipVarints(_ count: Int) throws {
            for _ in 0..<count { _ = try unsigned() }
        }

        static func signed(_ value: UInt64) -> Int64 {
            Int64(value >> 1) ^ -Int64(value & 1)
        }
    }

    struct ProjectedPoint {
        static let worldWidth = 4_294_967_294.9999
        let x: Int64
        let y: Int64

        var coordinate: CacheCoordinate {
            CacheCoordinate(lat: atan(sinh(Double(y) * 2 * .pi / Self.worldWidth)) * 180 / .pi,
                            lon: Double(x) * 360 / Self.worldWidth)
        }
    }

    struct ProjectedBox {
        var left: Int64
        var bottom: Int64
        var right: Int64
        var top: Int64

        init(left: Int64, bottom: Int64, right: Int64, top: Int64) {
            self.left = left
            self.bottom = bottom
            self.right = right
            self.top = top
        }

        init(_ bounds: OSMBounds) {
            func x(_ longitude: Double) -> Double { longitude / 360 * ProjectedPoint.worldWidth }
            func y(_ latitude: Double) -> Double { asinh(tan(latitude * .pi / 180)) / (2 * .pi) * ProjectedPoint.worldWidth }
            self.init(left: Int64(floor(x(bounds.west))), bottom: Int64(floor(y(bounds.south))),
                      right: Int64(ceil(x(bounds.east))), top: Int64(ceil(y(bounds.north))))
        }

        init(_ point: ProjectedPoint) {
            self.init(left: point.x, bottom: point.y, right: point.x, top: point.y)
        }

        var center: ProjectedPoint { ProjectedPoint(x: (left + right) / 2, y: (bottom + top) / 2) }

        mutating func include(_ point: ProjectedPoint) {
            left = min(left, point.x)
            bottom = min(bottom, point.y)
            right = max(right, point.x)
            top = max(top, point.y)
        }

        func intersects(_ other: Self) -> Bool {
            left <= other.right && right >= other.left && bottom <= other.top && top >= other.bottom
        }
    }

    struct CacheCoordinate: Encodable {
        let lat: Double
        let lon: Double
    }

    struct CacheFeature: Encodable {
        let type: String
        let id: UInt64
        let tags: [String: String]
        var lat: Double?
        var lon: Double?
        var center: CacheCoordinate?
        var geometry: [CacheCoordinate]?
    }

    struct CacheResponse: Encodable {
        let elements: [CacheFeature]
    }

    struct FeatureKey: Hashable {
        let type: String
        let id: UInt64
    }

    struct TileDecoder {
        private enum Kind: Int {
            case node, way, relation
            var label: String {
                switch self {
                case .node: "node"
                case .way: "way"
                case .relation: "relation"
                }
            }
        }

        private enum References {
            case parents, nodes, members
        }

        private var input: BinaryReader
        private var previous: ProjectedPoint
        private let globalStrings: [String]
        private let targetBoxes: [ProjectedBox]
        private let profile: OSMCache.AreaProfile
        private var localStrings: [String] = []
        private var sharedTags: [[String: String]] = []

        init(data: Data, tile: Tile, globalStrings: [String], targetBoxes: [ProjectedBox],
             profile: OSMCache.AreaProfile = .regular) {
            input = BinaryReader(data)
            previous = ProjectedPoint(x: tile.bounds.left, y: tile.bounds.bottom)
            self.globalStrings = globalStrings
            self.targetBoxes = targetBoxes
            self.profile = profile
        }

        mutating func read(accept: (CacheFeature, ProjectedBox) throws -> Void) throws {
            let total = try input.count(maximum: input.remaining)
            var identifiers: [(Kind, UInt64)] = []
            identifiers.reserveCapacity(total)
            var type = 0
            var lastID: UInt64 = 0
            while identifiers.count < total {
                let code = try input.unsigned()
                if code == 0 {
                    type += 1
                    guard type <= Kind.relation.rawValue else { throw ImportError.invalidArchive }
                    lastID = 0
                } else {
                    let (id, overflow) = lastID.addingReportingOverflow(code >> 1)
                    guard !overflow, id > 0, id <= UInt64(Int.max), code & 1 == 1,
                          let kind = Kind(rawValue: type) else { throw ImportError.invalidArchive }
                    identifiers.append((kind, id))
                    lastID = id
                }
            }
            let stringCount = try input.count(maximum: input.remaining)
            localStrings = try (0..<stringCount).map { _ in try input.string() }
            let tagCount = try input.count(maximum: input.remaining)
            for _ in 0..<tagCount { sharedTags.append(try tags()) }
            let relationCount = try input.count(maximum: input.remaining)
            for _ in 0..<relationCount { try skipReferences(size: input.count(), kind: .parents) }

            for (index, entry) in identifiers.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                if let result = try feature(kind: entry.0, id: entry.1) { try accept(result.0, result.1) }
            }

            guard try input.count() == 0 else { throw ImportError.invalidArchive } // No deletions in a base snapshot.
            let exportFlags = try input.count()
            let versioned = exportFlags & 1 != 0
            guard !versioned || exportFlags & 2 != 0 || exportFlags >> 2 == 0 else { throw ImportError.invalidArchive }
            try input.skipVarints(exportFlags >> (versioned ? 2 : 1))
            guard input.remaining == 0 else { throw ImportError.invalidArchive }
        }

        private mutating func feature(kind: Kind, id: UInt64) throws -> (CacheFeature, ProjectedBox)? {
            let flags = try input.byte()
            guard flags & 1 != 0, flags & 8 != 0 else { throw ImportError.invalidArchive }
            let tags: [String: String]
            if flags & 2 != 0 {
                let reference = try input.count()
                guard sharedTags.indices.contains(reference) else { throw ImportError.invalidArchive }
                tags = sharedTags[reference]
            } else {
                tags = try self.tags()
            }
            if flags & 4 != 0 {
                let table = try input.count()
                if table != 0, table & 1 == 0 { try skipReferences(size: table, kind: .parents) }
            }

            let selection = OSMFeatureProvider.acceptsCachedFeature(type: kind.label, tags: tags, profile: profile)
            var item = CacheFeature(type: kind.label, id: id, tags: tags)
            let box: ProjectedBox
            switch kind {
            case .node:
                let point = try firstPoint()
                box = ProjectedBox(point)
                guard selection.matches, targetBoxes.contains(where: { $0.intersects(box) }) else { return nil }
                let coordinate = point.coordinate
                item.lat = coordinate.lat
                item.lon = coordinate.lon
            case .way:
                let pointCount = try input.count(maximum: input.remaining / 2)
                guard pointCount > 0 else { throw ImportError.invalidArchive }
                var point = try firstPoint()
                var bounds = ProjectedBox(point)
                var coordinates = selection.road ? [point] : []
                for _ in 1..<pointCount {
                    point = try readPoint(relativeTo: point)
                    bounds.include(point)
                    if selection.road { coordinates.append(point) }
                }
                if flags & 32 != 0 { try input.skipVarints(pointCount) }
                if flags & 16 != 0 { try skipReferences(size: input.count(), kind: .nodes) }
                guard selection.matches else { return nil }
                box = selection.road ? bounds : ProjectedBox(bounds.center)
                guard targetBoxes.contains(where: { $0.intersects(box) }) else { return nil }
                if selection.road { item.geometry = coordinates.map(\.coordinate) }
                item.center = bounds.center.coordinate
            case .relation:
                guard flags & 32 != 0 else { throw ImportError.invalidArchive }
                let point = try firstPoint()
                let width = Int64(try input.count(maximum: Int(UInt32.max)))
                let height = Int64(try input.count(maximum: Int(UInt32.max)))
                if flags & 16 != 0 { try skipReferences(size: input.count(), kind: .members) }
                let center = ProjectedPoint(x: point.x + width / 2, y: point.y + height / 2)
                box = ProjectedBox(center)
                guard selection.matches, targetBoxes.contains(where: { $0.intersects(box) }) else { return nil }
                item.center = center.coordinate
            }
            return (item, box)
        }

        private mutating func tags() throws -> [String: String] {
            let layout = try input.count()
            var localSize = layout & 1 == 0 ? 0 : (try input.count()) * 2
            var globalSize = (layout & ~1) - localSize
            guard globalSize >= 4 else { throw ImportError.invalidArchive }
            var result: [String: String] = [:]
            while localSize > 0 {
                let key = try input.count()
                let value = try input.count(maximum: Int(UInt32.max))
                let flags = key & 3
                localSize -= flags & 2 == 0 ? 6 : 8
                guard localSize >= 0, localStrings.indices.contains(key >> 2) else { throw ImportError.invalidArchive }
                result[localStrings[key >> 2]] = try tagValue(value, flags: flags)
            }
            var keyIndex = 0
            while globalSize > 0 {
                let delta = try input.count()
                let value = try input.count(maximum: Int(UInt32.max))
                let flags = delta & 3
                globalSize -= flags & 2 == 0 ? 4 : 6
                keyIndex += delta >> 2
                guard globalSize >= 0, globalStrings.indices.contains(keyIndex) else { throw ImportError.invalidArchive }
                if keyIndex != 0 { result[globalStrings[keyIndex]] = try tagValue(value, flags: flags) }
            }
            return result
        }

        private func tagValue(_ value: Int, flags: Int) throws -> String {
            switch flags {
            case 0: return String(value - 256)
            case 1:
                guard globalStrings.indices.contains(value) else { throw ImportError.invalidArchive }
                return globalStrings[value]
            case 2:
                let number = (value >> 2) - 256
                let precision = value & 3
                guard precision != 0 else { return String(number) }
                let digits = String(abs(number))
                let padded = String(repeating: "0", count: max(0, precision + 1 - digits.count)) + digits
                return (number < 0 ? "-" : "") + padded.dropLast(precision) + "." + padded.suffix(precision)
            default:
                guard localStrings.indices.contains(value) else { throw ImportError.invalidArchive }
                return localStrings[value]
            }
        }

        private mutating func firstPoint() throws -> ProjectedPoint {
            previous = try readPoint(relativeTo: previous)
            return previous
        }

        private mutating func readPoint(relativeTo point: ProjectedPoint) throws -> ProjectedPoint {
            let dx = BinaryReader.signed(try input.unsigned())
            let dy = BinaryReader.signed(try input.unsigned())
            guard (-Int64(UInt32.max)...Int64(UInt32.max)).contains(dx),
                  (-Int64(UInt32.max)...Int64(UInt32.max)).contains(dy) else { throw ImportError.invalidArchive }
            return ProjectedPoint(x: Int64(Int32(truncatingIfNeeded: point.x + dx)),
                                  y: Int64(Int32(truncatingIfNeeded: point.y + dy)))
        }

        /// Lengths in the stream describe the decoded GOL table. Count its entries
        /// without materializing pointers, role strings or referenced OSM objects.
        private mutating func skipReferences(size: Int, kind: References) throws {
            var bytes = size
            var foreignParent = false
            while bytes > 0 {
                let entry = try input.unsigned()
                let foreign: Bool
                let changesTile: Bool
                let delta: UInt64
                switch kind {
                case .parents:
                    changesTile = entry & 1 != 0
                    foreignParent = foreignParent || changesTile
                    foreign = foreignParent
                    delta = entry >> 1
                case .nodes:
                    foreign = entry & 1 != 0
                    changesTile = foreign && entry & 2 != 0
                    delta = entry >> 2
                case .members:
                    foreign = entry & 1 != 0
                    changesTile = foreign && entry & 4 != 0
                    delta = entry >> 3
                }
                if foreign {
                    let bits = kind == .members ? 11 : 12
                    let offset = BinaryReader.signed(delta)
                    let limit = Int64(1) << (bits - 1)
                    bytes -= (-limit..<limit).contains(offset) ? 2 : 4
                    if changesTile {
                        let tile = BinaryReader.signed(try input.unsigned())
                        bytes -= (-16_384..<16_384).contains(tile) ? 2 : 4
                    }
                } else {
                    bytes -= 4
                }
                if kind == .members, entry & 2 != 0 {
                    bytes -= try input.unsigned() & 1 == 0 ? 4 : 2
                }
                guard bytes >= 0 else { throw ImportError.invalidArchive }
            }
        }
    }
}
