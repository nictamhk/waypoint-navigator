import Foundation

/// Identification only. Navigation continues to use each occurrence's physical coordinate.
public struct StopIdentity: Codable, Sendable, Equatable, Identifiable {
    public let id: Int64
    public let coordinate: GeoCoordinate
    public let names: [String: String]
    public let userDefinedLanguages: Set<String>

    public func renaming(title: String, translations: [String: String]) -> StopIdentity {
        var names = self.names
        var userLanguages = userDefinedLanguages
        var fields = translations
        fields["default"] = title
        for (key, value) in fields where !StreetNameNormalizer.isMetadata(key) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? nil : trimmed
            guard names[key] != name else { continue }
            names[key] = name
            userLanguages.insert(key)
            if key == "default" || key == "en" || key.hasPrefix("en-") {
                names[StreetNameNormalizer.featureTag] = nil
                names[StreetNameNormalizer.intersectionTag] = nil
            }
        }
        return StopIdentity(id: id, coordinate: coordinate, names: names, userDefinedLanguages: userLanguages)
    }

    public func number(stopCount: Int) -> String {
        String(format: "%0*lld", Int32(max(4, String(stopCount).count)), id)
    }
}

/// Name provenance belongs to the occurrence, independently of the selected/generated pin flag.
public struct StopLink: Codable, Sendable, Equatable {
    public var identity: StopIdentity?
    public var overrides: Set<String>
    public var kind: StopFeatureKind?

    public init(identity: StopIdentity? = nil, overrides: Set<String> = [], kind: StopFeatureKind? = nil) {
        self.identity = identity
        self.overrides = overrides
        self.kind = kind
    }

    public func displayNames(original: [String: String], title: String?) -> [String: String] {
        guard let identity, !identity.names.isEmpty else { return original }
        var result = identity.names
        if overrides.contains("default") {
            result["default"] = title
            result[StreetNameNormalizer.featureTag] = nil
            result[StreetNameNormalizer.intersectionTag] = nil
        }
        for key in overrides where key != "default" { result[key] = original[key] }
        let canonicalEnglishIsPreferred = identity.userDefinedLanguages.contains("en") ||
            (identity.userDefinedLanguages.contains("fr") && result["fr"] == nil)
        if overrides.contains("en") || (!overrides.contains("default") && canonicalEnglishIsPreferred) {
            result[StreetNameNormalizer.streetFallbackTag] = "en"
        }
        return result
    }
}

/// All writes run inside the existing route save, import or schema transaction.
public struct StopIdentityStore {
    private typealias Value = SQLiteDatabase.Value
    private let db: SQLiteDatabase
    public static let radius = 75.0
    public init(_ db: SQLiteDatabase) { self.db = db }

    public static let schema = """
        CREATE TABLE stop_identities (
            id INTEGER PRIMARY KEY AUTOINCREMENT, latitude REAL NOT NULL, longitude REAL NOT NULL,
            names BLOB NOT NULL, user_languages BLOB NOT NULL
        );
        CREATE INDEX identity_coordinates ON stop_identities(latitude, longitude);
        ALTER TABLE pattern_stops ADD COLUMN stop_identity_id INTEGER REFERENCES stop_identities(id) ON DELETE SET NULL;
        ALTER TABLE pattern_stops ADD COLUMN name_overrides BLOB;
        ALTER TABLE pattern_stops ADD COLUMN placement_kind TEXT;
        ALTER TABLE pattern_stops ADD COLUMN road_bearing REAL;
        CREATE INDEX identity_members ON pattern_stops(stop_identity_id);
        CREATE INDEX physical_candidates ON pattern_stops(latitude, longitude)
            WHERE stop_identity_id IS NOT NULL AND road_bearing IS NOT NULL;
        CREATE TRIGGER retire_stop_links AFTER UPDATE OF is_current ON pattern_versions
        WHEN new.is_current = 0 BEGIN
            UPDATE pattern_stops SET stop_identity_id = NULL WHERE version_id = new.id;
        END;
        CREATE TRIGGER archive_stop_links AFTER UPDATE OF archived ON routes
        WHEN new.archived = 1 BEGIN
            UPDATE pattern_stops SET stop_identity_id = NULL WHERE version_id IN (
                SELECT v.id FROM pattern_versions v JOIN patterns p ON p.id = v.pattern_id
                WHERE p.route_id = new.id AND v.is_current = 1
            );
        END;
        """

    public func upgrade() throws {
        if try db.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='stop_identities'").isEmpty {
            try db.script(Self.schema)
        }
        try associate()
    }

    public func removeOrphans() throws {
        try db.execute("""
            DELETE FROM stop_identities WHERE NOT EXISTS
                (SELECT 1 FROM pattern_stops WHERE stop_identity_id = stop_identities.id)
            """)
    }

    public func rename(id: Int64, title: String, translations: [String: String]) throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SQLiteDatabase.Failure("Enter a default stop name.")
        }
        try db.transaction {
            let row = try db.query("""
                SELECT id, latitude, longitude, names, user_languages FROM stop_identities WHERE id = ?
                """, [.integer(id)]).first
            guard let row, let identity = try Self.decode(row[...]) else {
                throw SQLiteDatabase.Failure("This stop is no longer in the library.")
            }
            let edited = identity.renaming(title: title, translations: translations)
            let encoder = JSONEncoder()
            try db.execute("UPDATE stop_identities SET names = ?, user_languages = ? WHERE id = ?",
                           [.blob(try encoder.encode(edited.names)), .blob(try encoder.encode(edited.userDefinedLanguages.sorted())),
                            .integer(id)])
        }
    }

    private struct Member {
        let point: GeoCoordinate
        let bearing: Double?
        let kind: StopFeatureKind?

        func accepts(_ other: Member) -> Bool {
            let distance = point.distance(to: other.point)
            guard distance <= StopIdentityStore.radius else { return false }
            guard let bearing, let second = other.bearing else { return true }
            // Opposite directions on the same corridor are compatible. A transverse
            // crossing at a known motorway exit is not evidence of a shared stop.
            let axis = abs(cos((bearing - second) * .pi / 180))
            if (kind == .highwayExit || other.kind == .highwayExit) && axis < 0.7 { return false }
            let lateral = distance * abs(sin((point.bearing(to: other.point) - bearing) * .pi / 180))
            let otherLateral = distance * abs(sin((point.bearing(to: other.point) - second) * .pi / 180))
            return !(axis > 0.97 && min(lateral, otherLateral) > 42)
        }
    }

    public static func decode(_ row: ArraySlice<SQLiteDatabase.Value>) throws -> StopIdentity? {
        let values = Array(row)
        guard let id = values.first?.int else { return nil }
        guard values.count == 5, let lat = values[1].double, let lon = values[2].double,
              let names = values[3].data, let languages = values[4].data else {
            throw SQLiteDatabase.Failure("Invalid stop identity.")
        }
        return StopIdentity(id: id, coordinate: .init(latitude: lat, longitude: lon),
                            names: try JSONDecoder().decode([String: String].self, from: names),
                            userDefinedLanguages: try JSONDecoder().decode(Set<String>.self, from: languages))
    }

    public func match(_ point: GeoCoordinate, bearing: Double? = nil, kind: StopFeatureKind? = nil,
                      draftAllows: (Int64) -> Bool = { _ in true }) throws -> StopIdentity? {
        let latitudeDelta = Self.radius / 110_000
        let longitudeDelta = latitudeDelta / max(0.000001, cos(point.latitude * .pi / 180))
        let rows = try db.query("""
            SELECT id, latitude, longitude, names, user_languages FROM stop_identities
            WHERE latitude BETWEEN ? AND ? AND longitude BETWEEN ? AND ?
            """, [.real(point.latitude - latitudeDelta), .real(point.latitude + latitudeDelta),
                  .real(point.longitude - longitudeDelta), .real(point.longitude + longitudeDelta)])
        let member = Member(point: point, bearing: bearing, kind: kind)
        let candidates = try rows.compactMap { try Self.decode($0[...]) }.filter {
            point.distance(to: $0.coordinate) <= Self.radius
        }.sorted {
            let a = point.distance(to: $0.coordinate), b = point.distance(to: $1.coordinate)
            return a == b ? $0.id < $1.id : a < b
        }
        for candidate in candidates where draftAllows(candidate.id) {
            let members = try db.query("""
                SELECT latitude, longitude, road_bearing, placement_kind FROM pattern_stops WHERE stop_identity_id = ?
                """, [.integer(candidate.id)])
            if members.allSatisfy({ row in
                guard let lat = row[0].double, let lon = row[1].double else { return false }
                return member.accepts(Member(point: .init(latitude: lat, longitude: lon), bearing: row[2].double,
                                             kind: row[3].string.flatMap(StopFeatureKind.init)))
            }) { return candidate }
        }
        return nil
    }

    public func candidates(along geometry: RouteGeometry) throws -> [SavedStopCandidate] {
        guard let first = geometry.vertices.first else { return [] }
        var south = first.latitude, north = south, west = first.longitude, east = west
        for point in geometry.vertices {
            south = min(south, point.latitude)
            north = max(north, point.latitude)
            west = min(west, point.longitude)
            east = max(east, point.longitude)
        }
        let latMargin = 5 / 110_000.0
        let lonMargin = latMargin / max(0.000001, cos(max(abs(south), abs(north)) * .pi / 180))
        return try db.query("""
            SELECT s.latitude, s.longitude, s.road_bearing, s.placement_kind, s.visit_id, i.names, s.title
            FROM pattern_stops s JOIN stop_identities i ON i.id = s.stop_identity_id
            WHERE s.stop_identity_id IS NOT NULL AND s.road_bearing IS NOT NULL
              AND s.latitude BETWEEN ? AND ? AND s.longitude BETWEEN ? AND ?
            """, [.real(south - latMargin), .real(north + latMargin), .real(west - lonMargin), .real(east + lonMargin)])
            .compactMap { row in
                guard let lat = row[0].double, let lon = row[1].double, let bearing = row[2].double,
                      let visit = row[4].string, let data = row[5].data else { return nil }
                let names = try JSONDecoder().decode([String: String].self, from: data)
                let feature = StopFeature(id: "saved/" + visit, coordinate: .init(latitude: lat, longitude: lon),
                                          kind: row[3].string.flatMap(StopFeatureKind.init) ?? .busStop,
                                          name: names["default"] ?? row[6].string, names: names)
                return SavedStopCandidate(feature: feature, bearing: bearing)
            }
    }

    private struct Seed {
        let point: GeoCoordinate
        let names: [String: String]
        let overrides: Set<String>
    }

    /// New groups are finalized once, after all directions in this transaction have been linked.
    public func associate(routeID: String? = nil) throws {
        let routeFilter = routeID == nil ? "AND s.stop_identity_id IS NULL" : "AND p.route_id = ?"
        let rows = try db.query("""
            SELECT s.version_id, s.stop_sequence, s.latitude, s.longitude, s.title, s.name_overrides,
                   s.placement_kind, s.stop_identity_id
            FROM patterns p JOIN routes r ON r.id = p.route_id
            JOIN pattern_versions v ON v.pattern_id = p.id AND v.is_current = 1
            JOIN pattern_stops s ON s.version_id = v.id
            WHERE r.archived = 0
              AND COALESCE(v.automatic_stop_mode, '') <> 'Road Trip'
              \(routeFilter)
            ORDER BY s.latitude, s.longitude, r.number, p.pattern_key, s.stop_sequence, p.id
            """, routeID.map { [.text($0)] } ?? [])
        var groups: [Int64: [Seed]] = [:]
        let encoder = JSONEncoder()
        for row in rows {
            guard let lat = row[2].double, let lon = row[3].double, let sequence = row[1].int else {
                throw SQLiteDatabase.Failure("Invalid route stop.")
            }
            let point = GeoCoordinate(latitude: lat, longitude: lon)
            let bearing = try roadBearing(version: row[0], sequence: sequence, point: point)
            // An unchanged pin may have a new approach after an edit to an adjacent leg.
            if row[7].int != nil {
                try db.execute("UPDATE pattern_stops SET road_bearing = ? WHERE version_id = ? AND stop_sequence = ?",
                               [bearing.map(Value.real) ?? .null, row[0], row[1]])
                continue
            }
            let kind = row[6].string.flatMap(StopFeatureKind.init)
            let id: Int64
            if let existing = try match(point, bearing: bearing, kind: kind) {
                id = existing.id
            } else {
                guard let created = try db.query("""
                    INSERT INTO stop_identities(latitude, longitude, names, user_languages)
                    VALUES (?, ?, ?, ?) RETURNING id
                    """, [row[2], row[3], .blob(Data("{}".utf8)), .blob(Data("[]".utf8))]).first?.first?.int else {
                    throw SQLiteDatabase.Failure("Could not create a stop identity.")
                }
                id = created
                groups[id] = []
            }
            if groups[id] != nil {
                var names: [String: String] = [:]
                for name in try db.query("""
                    SELECT language_tag, display_name FROM pattern_stop_names WHERE version_id = ? AND stop_sequence = ?
                    """, [row[0], row[1]]) {
                    if let key = name[0].string { names[key] = name[1].string }
                }
                if let title = row[4].string, !title.isEmpty { names["default"] = title }
                let overrides = try row[5].data.map { try JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
                groups[id]?.append(Seed(point: point, names: names, overrides: overrides))
            }
            try db.execute("""
                UPDATE pattern_stops SET stop_identity_id = ?, road_bearing = ?
                WHERE version_id = ? AND stop_sequence = ?
                """, [.integer(id), bearing.map(Value.real) ?? .null, row[0], row[1]])
        }
        for (id, seeds) in groups {
            let centre = GeoCoordinate(latitude: seeds.reduce(0) { $0 + $1.point.latitude } / Double(seeds.count),
                                       longitude: seeds.reduce(0) { $0 + $1.point.longitude } / Double(seeds.count))
            guard let nearest = seeds.min(by: { $0.point.distance(to: centre) < $1.point.distance(to: centre) }) else { continue }
            var names: [String: String] = [:]
            var userLanguages = Set<String>()
            for key in Set(seeds.flatMap({ $0.names.keys })) where !StreetNameNormalizer.isMetadata(key) {
                let explicit = seeds.filter { $0.overrides.contains(key) && $0.names[key] != nil }
                if !explicit.isEmpty { userLanguages.insert(key) }
                let votes = (explicit.isEmpty ? seeds : explicit).compactMap { $0.names[key] }.filter { !$0.isEmpty }
                let counts = Dictionary(grouping: votes, by: { $0 }).mapValues(\.count)
                names[key] = counts.keys.sorted().max { counts[$0, default: 0] < counts[$1, default: 0] }
            }
            if let source = seeds.first(where: { $0.names["default"] == names["default"] }) {
                for (key, value) in source.names where StreetNameNormalizer.isMetadata(key) { names[key] = value }
            }
            try db.execute("""
                UPDATE stop_identities SET latitude = ?, longitude = ?, names = ?, user_languages = ? WHERE id = ?
                """, [.real(nearest.point.latitude), .real(nearest.point.longitude), .blob(try encoder.encode(names)),
                      .blob(try encoder.encode(userLanguages.sorted())), .integer(id)])
        }
        try removeOrphans()
    }

    // MKMapPoint is Web Mercator. Require a nearby leg endpoint before treating its
    // direction as evidence that a physical stop can be reached along the roadway.
    private func roadBearing(version: Value, sequence: Int64, point: GeoCoordinate) throws -> Double? {
        for incoming in [false, true] {
            let leg = incoming ? sequence - 1 : sequence
            guard leg >= 0 else { continue }
            let rows = try db.query("""
                SELECT x, y FROM leg_points WHERE version_id = ? AND leg_sequence = ?
                ORDER BY point_sequence \(incoming ? "DESC" : "ASC") LIMIT 6
                """, [version, .integer(leg)])
            let points = rows.compactMap { row -> GeoCoordinate? in
                guard let x = row[0].double, let y = row[1].double else { return nil }
                let world = 268_435_456.0
                return GeoCoordinate(latitude: atan(sinh(.pi * (1 - 2 * y / world))) * 180 / .pi,
                                     longitude: x / world * 360 - 180)
            }
            guard let end = points.first, end.distance(to: point) <= 5,
                  let next = points.dropFirst().first(where: { end.distance(to: $0) >= 1 }) else { continue }
            return incoming ? next.bearing(to: end) : end.bearing(to: next)
        }
        return nil
    }
}
