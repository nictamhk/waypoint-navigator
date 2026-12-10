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
    private static let areaBudget = Int64(150 * 1024 * 1024)

    private func connection() throws -> SQLiteDatabase {
        var directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        try? directory.setResourceValues(resource)
        let db = try SQLiteDatabase(url: databaseURL)
        if try db.query("PRAGMA user_version").first?.first?.int == 0 {
            try db.script("PRAGMA auto_vacuum = INCREMENTAL")
        }
        try db.initialize(version: 1, schema: """
            CREATE TABLE osm_cache_entries (
                kind TEXT NOT NULL CHECK(kind IN ('area', 'query')), cache_key TEXT NOT NULL,
                fetched_at REAL NOT NULL, expires_at REAL NOT NULL,
                south REAL, west REAL, north REAL, east REAL,
                byte_count INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(kind, cache_key)
            );
            CREATE INDEX osm_cache_expiry ON osm_cache_entries(kind, expires_at, cache_key);
            CREATE TABLE cache_migrations (name TEXT PRIMARY KEY NOT NULL);
            """)
        let migration = "SELECT 1 FROM cache_migrations WHERE name = 'legacy-files'"
        if try db.query(migration).isEmpty {
            try db.transaction {
                guard try db.query(migration).isEmpty else { return }
                let now = Date()
                for kind in Kind.allCases {
                    try importFiles(kind: kind, now: now, into: db)
                }
                try trimAreas(now: now, in: db)
                try db.execute("INSERT INTO cache_migrations VALUES ('legacy-files')")
            }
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
                  let fetchedAt = resource.contentModificationDate, fetchedAt.addingTimeInterval(Self.lifetime) > now
            else { continue }
            if kind == .area {
                guard OSMAreaCell(identifier: key) != nil,
                      (resource.fileSize ?? 0) <= OSMCache.maximumAreaResponseBytes else { continue }
            }
            guard let data = try? Data(contentsOf: file), (try? OSMFeatureProvider.responseElements(data)) != nil else { continue }
            try write(data, key: key, kind: kind, fetchedAt: fetchedAt, in: db)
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

    func put(_ data: Data, key: String, kind: Kind, fetchedAt: Date) throws {
        let db = try connection()
        try db.transaction {
            try write(data, key: key, kind: kind, fetchedAt: fetchedAt, in: db)
            if kind == .area { try trimAreas(now: fetchedAt, in: db) }
        }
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
        let rows = try connection().query("""
            SELECT COALESCE(SUM(byte_count), 0), COUNT(*),
                   COALESCE(SUM(kind = 'area' AND expires_at > ?1), 0),
                   COALESCE(SUM(expires_at <= ?1), 0),
                   MIN(CASE WHEN expires_at > ?1 THEN expires_at END)
            FROM osm_cache_entries
            """, [.real(now.timeIntervalSince1970)])
        let row = rows[0]
        return .init(bytes: row[0].int ?? 0, responses: Int(row[1].int ?? 0), areaCells: Int(row[2].int ?? 0),
                     expiredResponses: Int(row[3].int ?? 0), nextExpiry: row[4].double.map(Date.init(timeIntervalSince1970:)))
    }

    func prune(now: Date) throws {
        let db = try connection()
        try db.transaction {
            try db.execute("DELETE FROM osm_cache_entries WHERE expires_at <= ?", [.real(now.timeIntervalSince1970)])
            try trimAreas(now: now, in: db)
        }
        try db.script("PRAGMA incremental_vacuum")
    }

    private func trimAreas(now: Date, in db: SQLiteDatabase) throws {
        try db.execute("DELETE FROM osm_cache_entries WHERE kind = 'area' AND expires_at <= ?", [.real(now.timeIntervalSince1970)])
        let areas = try db.query("""
            SELECT cache_key, byte_count FROM osm_cache_entries WHERE kind = 'area' ORDER BY expires_at, cache_key
            """)
        var remaining = areas.reduce(Int64(0)) { $0 + ($1[1].int ?? 0) }
        for area in areas where remaining > Self.areaBudget {
            try db.execute("DELETE FROM osm_cache_entries WHERE kind = 'area' AND cache_key = ?", [area[0]])
            remaining -= area[1].int ?? 0
        }
    }
}
