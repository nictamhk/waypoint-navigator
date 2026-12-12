import Foundation

struct OSMCacheStore: Sendable {
    enum Kind: String, CaseIterable { case area, query }

    static let local: Self = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return Self(databaseURL: support.appendingPathComponent("OSMCache/osm.sqlite3"),
                    legacyArea: support.appendingPathComponent("OSMAreaCache-v1"),
                    legacyQuery: caches.appendingPathComponent("overpass"))
    }()

    let databaseURL: URL
    let legacyArea: URL
    let legacyQuery: URL
    private static let lifetime = TimeInterval(OSMCache.retentionDays * 24 * 3600)
    var storageLimit = OSMCache.maximumStorageBytes
    private static let mobileWindow: TimeInterval = 24 * 3600

    enum WriteError: Error {
        case cacheCleared
        case storageLimitReached
    }

    private static let downloadSchema = """
        CREATE TABLE cache_state (generation INTEGER NOT NULL);
        INSERT INTO cache_state VALUES (0);
        CREATE TABLE mobile_downloads (reserved_at REAL NOT NULL, byte_count INTEGER NOT NULL);
        CREATE INDEX mobile_downloads_date ON mobile_downloads(reserved_at);
        """

    private func connection() throws -> SQLiteDatabase {
        var directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        try? directory.setResourceValues(resource)
        let db = try SQLiteDatabase(url: databaseURL)
        if try db.query("PRAGMA auto_vacuum").first?.first?.int != 1 {
            try db.script("PRAGMA auto_vacuum = FULL")
        }
        try db.initialize(version: 2, schema: """
            CREATE TABLE osm_cache_entries (
                kind TEXT NOT NULL CHECK(kind IN ('area', 'query')), cache_key TEXT NOT NULL,
                fetched_at REAL NOT NULL, expires_at REAL NOT NULL,
                south REAL, west REAL, north REAL, east REAL,
                byte_count INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(kind, cache_key)
            );
            CREATE INDEX osm_cache_expiry ON osm_cache_entries(kind, expires_at, cache_key);
            CREATE TABLE cache_migrations (name TEXT PRIMARY KEY NOT NULL);
            \(Self.downloadSchema)
            """) { _ in
                try db.script(Self.downloadSchema)
            }
        let maxPages = storageLimit / (try pageSize(in: db))
        if try (db.query("PRAGMA page_count").first?.first?.int ?? 0) > maxPages {
            try db.transaction { try makeSpace(for: 0, now: .now, in: db) }
            try db.script("PRAGMA incremental_vacuum")
        }
        try db.script("PRAGMA max_page_count = \(maxPages)")
        let migration = "SELECT 1 FROM cache_migrations WHERE name = 'legacy-files'"
        if try db.query(migration).isEmpty {
            try db.transaction {
                guard try db.query(migration).isEmpty else { return }
                let now = Date()
                for kind in Kind.allCases {
                    try importFiles(kind: kind, now: now, into: db)
                }
                try db.execute("INSERT INTO cache_migrations VALUES ('legacy-files')")
            }
        }
        // Both directories contain disposable cache files. The SQLite marker
        // prevents a failed cleanup from reimporting any of them.
        for directory in [legacyArea, legacyQuery] where FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.removeItem(at: directory)
        }
        return db
    }

    private func importFiles(kind: Kind, now: Date, into db: SQLiteDatabase) throws {
        let directory = kind == .area ? legacyArea : legacyQuery
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                options: .skipsHiddenFiles)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        for file in files where file.pathExtension == "json" {
            let key = file.deletingPathExtension().lastPathComponent
            guard let resource = try? file.resourceValues(forKeys: keys), resource.isRegularFile == true,
                  let fetchedAt = resource.contentModificationDate, fetchedAt.addingTimeInterval(Self.lifetime) > now,
                  let size = resource.fileSize, size <= storageLimit
            else { continue }
            if kind == .area {
                guard OSMAreaCell(identifier: key) != nil,
                      (resource.fileSize ?? 0) <= OSMCache.maximumAreaResponseBytes else { continue }
            }
            guard let data = try? Data(contentsOf: file), (try? OSMFeatureProvider.responseElements(data)) != nil else { continue }
            do {
                try makeSpace(for: Int64(data.count), now: now, in: db)
                try write(data, key: key, kind: kind, fetchedAt: fetchedAt, in: db)
            } catch WriteError.storageLimitReached {
                continue
            }
        }
    }

    func response(key: String, kind: Kind, now: Date) throws -> Data? {
        try read(key: key, kind: kind, now: now, from: connection())
    }

    private func read(key: String, kind: Kind, now: Date, from db: SQLiteDatabase) throws -> Data? {
        try db.query("""
            SELECT payload FROM osm_cache_entries WHERE kind = ? AND cache_key = ? AND expires_at > ?
            """, [.text(kind.rawValue), .text(key), .real(now.timeIntervalSince1970)]).first?.first?.data
    }

    func put(_ data: Data, key: String, kind: Kind, fetchedAt: Date,
             generation: Int64? = nil, preserving: Set<String> = [], mobileBytes: Int64 = 0) throws {
        let db = try connection()
        try db.transaction {
            if let generation, generation != (try self.generation(in: db)) { throw WriteError.cacheCleared }
            if mobileBytes > 0, try !reserveMobileDownload(bytes: mobileBytes, now: fetchedAt, in: db) { return }
            try db.execute("DELETE FROM osm_cache_entries WHERE kind = ? AND cache_key = ?", [.text(kind.rawValue), .text(key)])
            try makeSpace(for: Int64(data.count), now: fetchedAt, in: db, preserving: preserving)
            try write(data, key: key, kind: kind, fetchedAt: fetchedAt, in: db)
        }
    }

    func generation() throws -> Int64 { try generation(in: connection()) }

    private func generation(in db: SQLiteDatabase) throws -> Int64 {
        try db.query("SELECT generation FROM cache_state").first?.first?.int ?? 0
    }

    func clear() throws {
        let db = try connection()
        try db.transaction {
            try db.execute("UPDATE cache_state SET generation = generation + 1")
            try db.execute("DELETE FROM osm_cache_entries")
        }
    }

    func reserveMobileDownload(bytes: Int64, generation: Int64, now: Date) throws -> Bool {
        let db = try connection()
        return try db.transaction {
            guard generation == (try self.generation(in: db)) else { throw WriteError.cacheCleared }
            return try reserveMobileDownload(bytes: bytes, now: now, in: db)
        }
    }

    private func reserveMobileDownload(bytes: Int64, now: Date, in db: SQLiteDatabase) throws -> Bool {
        try pruneMobileDownloads(now: now, in: db)
        let used = try mobileBytes(now: now, in: db)
        guard bytes > 0, bytes < OSMCache.mobileDownloadLimit - used else { return false }
        try db.execute("INSERT INTO mobile_downloads VALUES (?, ?)", [.real(now.timeIntervalSince1970), .integer(bytes)])
        return true
    }

    private func mobileBytes(now: Date, in db: SQLiteDatabase) throws -> Int64 {
        try db.query("SELECT COALESCE(SUM(byte_count), 0) FROM mobile_downloads WHERE reserved_at > ?",
                     [.real(now.timeIntervalSince1970 - Self.mobileWindow)]).first?.first?.int ?? 0
    }

    private func pruneMobileDownloads(now: Date, in db: SQLiteDatabase) throws {
        try db.execute("DELETE FROM mobile_downloads WHERE reserved_at <= ?", [.real(now.timeIntervalSince1970 - Self.mobileWindow)])
    }

    private func write(_ data: Data, key: String, kind: Kind, fetchedAt: Date, in db: SQLiteDatabase) throws {
        let bounds = kind == .area ? OSMCache.AreaProfile.cell(for: key)?.0.bounds : nil
        let coordinates: [SQLiteDatabase.Value] = [bounds?.south, bounds?.west, bounds?.north, bounds?.east]
            .map { $0.map(SQLiteDatabase.Value.real) ?? .null }
        try db.execute("""
            INSERT INTO osm_cache_entries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(kind, cache_key) DO UPDATE SET fetched_at=excluded.fetched_at, expires_at=excluded.expires_at,
                south=excluded.south, west=excluded.west, north=excluded.north, east=excluded.east,
                byte_count=excluded.byte_count, payload=excluded.payload
            """, [.text(kind.rawValue), .text(key), .real(fetchedAt.timeIntervalSince1970),
                  .real(fetchedAt.addingTimeInterval(Self.lifetime).timeIntervalSince1970)] + coordinates +
                [.integer(Int64(data.count)), .blob(data)])
    }

    func removeInvalidArea(key: String, now: Date) throws {
        let db = try connection()
        try db.transaction {
            if let data = try read(key: key, kind: .area, now: now, from: db),
               (try? OSMFeatureProvider.responseElements(data)) == nil {
                try db.execute("DELETE FROM osm_cache_entries WHERE kind = 'area' AND cache_key = ?", [.text(key)])
            }
        }
    }

    func coverage(now: Date) throws -> [OSMCache.Coverage] {
        try connection().query("""
            SELECT cache_key, byte_count, expires_at FROM osm_cache_entries
            WHERE kind = 'area' AND expires_at > ? ORDER BY expires_at DESC, cache_key
            """, [.real(now.timeIntervalSince1970)]).compactMap { row in
                guard let key = row[0].string, let (cell, profile) = OSMCache.AreaProfile.cell(for: key),
                      let size = row[1].int, let expiry = row[2].double else { return nil }
                return .init(cell: cell, bytes: size, expiresAt: Date(timeIntervalSince1970: expiry), profile: profile)
            }
    }

    func usage(now: Date) throws -> OSMCache.Usage {
        let db = try connection()
        let rows = try db.query("""
            SELECT COALESCE(SUM(byte_count), 0), COUNT(*),
                   COALESCE(SUM(kind = 'area' AND expires_at > ?1), 0),
                   COALESCE(SUM(expires_at <= ?1), 0),
                   MIN(CASE WHEN expires_at > ?1 THEN expires_at END)
            FROM osm_cache_entries
            """, [.real(now.timeIntervalSince1970)])
        let row = rows[0]
        let pages = try db.query("PRAGMA page_count").first?.first?.int ?? 0
        return .init(bytes: row[0].int ?? 0, storageBytes: pages * (try pageSize(in: db)),
                     mobileBytes: try mobileBytes(now: now, in: db), responses: Int(row[1].int ?? 0), areaCells: Int(row[2].int ?? 0),
                     expiredResponses: Int(row[3].int ?? 0), nextExpiry: row[4].double.map(Date.init(timeIntervalSince1970:)))
    }

    func prune(now: Date) throws {
        let db = try connection()
        try db.transaction {
            try pruneMobileDownloads(now: now, in: db)
            try makeSpace(for: 0, now: now, in: db)
        }
    }

    private func pageSize(in db: SQLiteDatabase) throws -> Int64 {
        try db.query("PRAGMA page_size").first?.first?.int ?? 4_096
    }

    private func makeSpace(for bytes: Int64, now: Date, in db: SQLiteDatabase,
                           preserving: Set<String> = []) throws {
        let pageSize = try pageSize(in: db)
        let pageLimit = storageLimit / pageSize
        // Leave room for row/index changes and the mobile ledger. Overflow
        // pages reserve four bytes each for the next page pointer.
        let payloadPages = (bytes + pageSize - 5) / (pageSize - 4)
        let sparePages = min(64, pageLimit / 8)
        let target = pageLimit - payloadPages - sparePages
        guard target > 0 else { throw WriteError.storageLimitReached }

        try db.execute("DELETE FROM osm_cache_entries WHERE expires_at <= ?", [.real(now.timeIntervalSince1970)])
        func livePages() throws -> Int64 {
            let total = try db.query("PRAGMA page_count").first?.first?.int ?? 0
            let free = try db.query("PRAGMA freelist_count").first?.first?.int ?? 0
            return total - free
        }
        guard try livePages() > target else { return }
        let oldest = try db.query("SELECT kind, cache_key FROM osm_cache_entries ORDER BY expires_at, kind, cache_key")
        for entry in oldest {
            if entry[0].string == Kind.area.rawValue, let key = entry[1].string, preserving.contains(key) { continue }
            try db.execute("DELETE FROM osm_cache_entries WHERE kind = ? AND cache_key = ?", entry)
            if try livePages() <= target { return }
        }
        throw WriteError.storageLimitReached
    }
}
