import Foundation
import zlib

/// Imports the GeoDesk GOB 2.0 snapshot published by OpenPlanetData using HTTP byte ranges.
/// The regional cache stores the planner's feature subset in the same shape as its Overpass responses.
public enum OpenPlanetData {
    private static let endpoint = URL(string: "https://download.openplanetdata.com/osm/planet/gob/v1/planet-latest.osm.gob")!
    private static let maximumImportBytes = 64 * 1024 * 1024

    public enum ImportError: Error {
        case invalidArchive
        case invalidRangeResponse
        case importTooLarge
        case mobileLimitReached
    }

    /// Cache missing cells in order of distance. Keep the nearby cells already
    /// stored if this download reaches the device storage limit.
    @discardableResult
    public static func cacheNearby(_ location: GeoCoordinate, allowsMobileData: Bool) async throws -> Int {
        let generation = try OSMCache.generation()
        let nearby = OSMCache.nearbyCells(around: location)
        let available = OSMCache.availableCells()
        let missing = nearby.filter { !available.contains($0) }
        let preserving = Set(nearby.map(\.identifier))
        return try await download(missing, maximumBytes: .max, allowsMobileData: allowsMobileData) { length in
            if allowsMobileData, try !OSMCache.reserveMobileDownload(bytes: length, generation: generation) {
                throw ImportError.mobileLimitReached
            }
        } store: { data, cell in
            try OSMCache.storeAreaData(data, for: cell, generation: generation, preserving: preserving)
        }
    }

    /// Reports bytes transferred, including the archive catalog and metadata.
    @discardableResult
    public static func cache(_ cells: [OSMAreaCell]) async throws -> Int {
        try await cache(cells, profile: .regular)
    }

    @discardableResult
    static func cache(_ cells: [OSMAreaCell], profile: OSMCache.AreaProfile) async throws -> Int {
        let generation = try OSMCache.generation()
        return try await download(cells, profile: profile) { data, cell in
            try OSMCache.storeAreaData(data, for: cell, profile: profile, generation: generation)
        }
    }

    private static func download(_ cells: [OSMAreaCell], profile: OSMCache.AreaProfile = .regular,
                                 maximumBytes: Int = maximumImportBytes, allowsMobileData: Bool = false,
                                 beforeRead: (Int) throws -> Void = { _ in },
                                 store: (Data, OSMAreaCell) throws -> Void) async throws -> Int {
        var seen = Set<OSMAreaCell>()
        let supported = cells.filter {
            abs($0.bounds.south) <= 85.05 && abs($0.bounds.north) <= 85.05 && seen.insert($0).inserted
        }
            .map { ($0, ProjectedBox($0.bounds)) }
        guard !supported.isEmpty else { return 0 }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = allowsMobileData
        configuration.allowsExpensiveNetworkAccess = allowsMobileData
        configuration.allowsConstrainedNetworkAccess = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration, delegate: RangeDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var etag: String?
        var fileLength: Int?
        var transferred = 0
        func read(_ start: Int, _ length: Int) async throws -> Data {
            try Task.checkCancellation()
            guard length <= maximumBytes - transferred else { throw ImportError.importTooLarge }
            try beforeRead(length)
            let end = start + length - 1
            var request = URLRequest(url: endpoint)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue(etag, forHTTPHeaderField: "If-Match")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 206, data.count == length,
                  let validator = http.value(forHTTPHeaderField: "ETag"), !validator.hasPrefix("W/"),
                  etag == nil || etag == validator,
                  let contentRange = http.value(forHTTPHeaderField: "Content-Range") else { throw ImportError.invalidRangeResponse }
            let prefix = "bytes \(start)-\(end)/"
            guard contentRange.hasPrefix(prefix), let total = Int(contentRange.dropFirst(prefix.count)),
                  total > end, fileLength == nil || fileLength == total else { throw ImportError.invalidRangeResponse }
            etag = validator
            fileLength = total
            transferred += data.count
            return data
        }

        let header = try await read(0, 64)
        let catalog = try Catalog(header)
        let tail = try await read(64, catalog.catalogSize - 64 + catalog.metadataSize)
        let tiles = try catalog.tiles(header: header, tail: tail, fileLength: fileLength ?? 0)
        var features = Dictionary(uniqueKeysWithValues: supported.map { ($0.0, [FeatureKey: CacheFeature]()) })
        var remaining = Dictionary(uniqueKeysWithValues: supported.map { ($0.0, 0) })
        let ranks = Dictionary(uniqueKeysWithValues: supported.enumerated().map { ($0.element.0, $0.offset) })
        let work = tiles.entries.compactMap { tile -> (entry: TileEntry, cells: [(OSMAreaCell, ProjectedBox)], rank: Int)? in
            let tileCells = supported.filter { tile.tile.bounds.intersects($0.1) }
            guard let first = tileCells.first, let rank = ranks[first.0] else { return nil }
            for (cell, _) in tileCells { remaining[cell, default: 0] += 1 }
            return (tile, tileCells, rank)
        }.sorted {
            $0.rank == $1.rank ? $0.entry.offset < $1.entry.offset : $0.rank < $1.rank
        }
        var writeError: Error?
        func saveCompletedCell(_ cell: OSMAreaCell) throws {
            try Task.checkCancellation()
            let objects = features.removeValue(forKey: cell) ?? [:]
            do {
                let data = try JSONEncoder().encode(CacheResponse(elements: Array(objects.values)))
                try store(data, cell)
            } catch let error as OSMCacheStore.WriteError {
                throw error
            } catch {
                // An unusually dense cell must not prevent adjacent cells from being stored.
                writeError = error
            }
        }

        // Some tiles cover several cells. Publish a cell only after all of
        // its tiles and all nearer cells have finished.
        var nextCell = 0
        func publishReadyCells() throws {
            while nextCell < supported.count, remaining[supported[nextCell].0] == 0 {
                try saveCompletedCell(supported[nextCell].0)
                nextCell += 1
            }
        }

        try publishReadyCells()
        for (tile, tileCells, _) in work {
            try Task.checkCancellation()
            let compressed = try await read(tile.offset, tile.length)
            var decoder = TileDecoder(data: try unpack(compressed), tile: tile.tile,
                                      globalStrings: tiles.strings, targetBoxes: tileCells.map(\.1), profile: profile)
            try decoder.read { feature, box in
                for (cell, cellBox) in tileCells where cellBox.intersects(box) {
                    features[cell]?[FeatureKey(type: feature.type, id: feature.id)] = feature
                }
            }
            for (cell, _) in tileCells { remaining[cell, default: 0] -= 1 }
            try publishReadyCells()
        }
        if let writeError { throw writeError }
        return transferred
    }

    private final class RangeDelegate: NSObject, URLSessionDataDelegate {
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            // Reject a server that ignores Range before it can send a whole-planet file.
            let range = dataTask.originalRequest?.value(forHTTPHeaderField: "Range")?.dropFirst("bytes=".count)
            let positions = range?.split(separator: "-").compactMap { Int64($0) }
            let allowed: Bool
            if let positions, positions.count == 2 {
                allowed = (response as? HTTPURLResponse)?.statusCode == 206 &&
                    response.expectedContentLength == positions[1] - positions[0] + 1
            } else {
                allowed = false
            }
            completionHandler(allowed ? .allow : .cancel)
        }
    }

    struct Catalog {
        let catalogSize: Int
        let metadataSize: Int
        private let entryCount: Int

        init(_ header: Data) throws {
            guard header.count == 64, header.word(at: 0) == 0xE0F6B060,
                  header.word(at: 4) == 2, header.word(at: 32) == 0 else { throw ImportError.invalidArchive }
            entryCount = Int(header.word(at: 28))
            metadataSize = Int(header.word(at: 48))
            guard (1...1_000_000).contains(entryCount), (8...8_000_000).contains(metadataSize) else {
                throw ImportError.invalidArchive
            }
            catalogSize = 64 + entryCount * 8 + 4
        }

        func tiles(header: Data, tail: Data, fileLength: Int) throws -> (entries: [TileEntry], strings: [String]) {
            let entryBytes = entryCount * 8
            guard tail.count == entryBytes + 4 + metadataSize else { throw ImportError.invalidArchive }
            let checksumInput = header + tail.prefix(entryBytes)
            guard checksum(checksumInput) == tail.word(at: entryBytes) else { throw ImportError.invalidArchive }

            let metadata = try Metadata(unpack(Data(tail.suffix(metadataSize))))
            var offset = catalogSize + metadataSize
            var entries: [TileEntry] = []
            var seen: Set<Int> = []
            for index in 0..<entryCount {
                let tip = Int(tail.word(at: index * 8))
                let length = Int(tail.word(at: index * 8 + 4))
                guard length >= 8, length <= fileLength - offset, seen.insert(tip).inserted else {
                    throw ImportError.invalidArchive
                }
                if let tile = metadata.tiles[tip] {
                    entries.append(TileEntry(tile: tile, offset: offset, length: length))
                }
                offset += length
            }
            guard offset == fileLength else { throw ImportError.invalidArchive }
            return (entries, metadata.strings)
        }
    }

    struct TileEntry {
        let tile: Tile
        let offset: Int
        let length: Int
    }

    private struct Metadata {
        let tiles: [Int: Tile]
        let strings: [String]

        init(_ data: Data) throws {
            var reader = BinaryReader(data)
            var sections: [Int: Data] = [:]
            while reader.remaining > 0 {
                let type = try reader.byte()
                let size = try reader.count()
                guard sections[type] == nil else { throw ImportError.invalidArchive }
                sections[type] = try reader.bytes(size)
            }
            guard let settings = sections[2], settings.count == 12, let index = sections[3],
                  index.count.isMultiple(of: 4), index.count >= 8,
                  let table = sections[4], table.count >= 2 else { throw ImportError.invalidArchive }
            let zoomMask = settings.word(at: 0) & 0xffff
            let zooms = (0...15).filter { zoomMask & (1 << $0) != 0 }
            guard zooms.first == 0 else { throw ImportError.invalidArchive }
            var tree: [Int: Tile] = [:]

            func walk(_ tile: Tile, at tip: Int, level: Int) throws {
                guard tip > 0, tip < index.count / 4, tree.updateValue(tile, forKey: tip) == nil else {
                    throw ImportError.invalidArchive
                }
                guard level + 1 < zooms.count else { return }
                let step = zooms[level + 1] - tile.zoom
                guard (1...3).contains(step) else { throw ImportError.invalidArchive }
                let words = step == 3 ? 2 : 1
                guard tip + words < index.count / 4 else { throw ImportError.invalidArchive }
                var mask = UInt64(index.word(at: (tip + 1) * 4))
                if words == 2 { mask |= UInt64(index.word(at: (tip + 2) * 4)) << 32 }
                let width = 1 << step
                if width < 8, mask >> (width * width) != 0 { throw ImportError.invalidArchive }
                var slot = tip + 1 + words
                while mask != 0 {
                    let bit = mask.trailingZeroBitCount
                    mask &= mask - 1
                    guard slot < index.count / 4 else { throw ImportError.invalidArchive }
                    let child = Tile(zoom: zooms[level + 1], row: tile.row * width + bit / width,
                                     column: tile.column * width + bit % width)
                    let value = index.word(at: slot * 4)
                    if value & 3 == 1 {
                        let displacement = Int(Int32(bitPattern: value & ~3)) / 4
                        try walk(child, at: slot + displacement, level: level + 1)
                    } else {
                        guard tree.updateValue(child, forKey: slot) == nil else { throw ImportError.invalidArchive }
                    }
                    slot += 1
                }
            }

            try walk(Tile(zoom: 0, row: 0, column: 0), at: 1, level: 0)
            tiles = tree
            var stringReader = BinaryReader(table)
            let count = try stringReader.byte() + (stringReader.byte() << 8)
            strings = try (0..<count).map { _ in try stringReader.string() }
        }
    }

    struct Tile {
        let zoom: Int
        let row: Int
        let column: Int

        var bounds: ProjectedBox {
            let width = Int64(1) << (32 - zoom)
            let left = Int64(Int32.min) + Int64(column) * width
            let bottom = Int64(Int32.max) + 1 - (Int64(row) + 1) * width
            return ProjectedBox(left: left, bottom: bottom, right: left + width - 1, top: bottom + width - 1)
        }
    }

    private static let crcTable = (0..<256).map { byte in
        (0..<8).reduce(UInt32(byte)) { crc, _ in (crc >> 1) ^ ((crc & 1 == 1) ? 0x82f63b78 : 0) }
    }

    static func checksum(_ data: Data) -> UInt32 {
        ~data.withUnsafeBytes { bytes in
            bytes.reduce(UInt32.max) { crc, byte in (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 255)] }
        }
    }

    static func unpack(_ chunk: Data) throws -> Data {
        guard chunk.count > 8 else { throw ImportError.invalidArchive }
        let length = Int(chunk.word(at: 0))
        guard (1...64 * 1024 * 1024).contains(length) else { throw ImportError.importTooLarge }
        let checksumValue = chunk.word(at: 4)
        var data = Data(count: length)
        let complete = data.withUnsafeMutableBytes { output in
            chunk.withUnsafeBytes { input in
                var stream = z_stream()
                stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: 8))
                stream.avail_in = UInt32(input.count - 8)
                stream.next_out = output.baseAddress?.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = UInt32(output.count)
                guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                    return false
                }
                defer { inflateEnd(&stream) }
                return inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_in == 0 && stream.avail_out == 0
            }
        }
        guard complete, checksum(data) == checksumValue else { throw ImportError.invalidArchive }
        return data
    }
}

private extension Data {
    func word(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
