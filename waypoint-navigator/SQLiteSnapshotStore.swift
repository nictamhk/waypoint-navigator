import Foundation
import NavigationCore

nonisolated struct SQLiteSnapshotStore: SnapshotStore {
    let database: RouteDatabase

    func save(_ snapshot: RouteSnapshot) throws {
        let db = try database.connection()
        try importLegacy(in: db)
        try db.transaction { try store(snapshot, in: db) }
    }

    func load() throws -> RouteSnapshot? {
        let db = try database.connection()
        try importLegacy(in: db)
        return try db.transaction(writing: false) {
            let row = try db.query("""
                SELECT p.snapshot FROM latest_navigation_plan l JOIN navigation_plans p ON p.id = l.plan_id
                WHERE l.slot = 1
                """).first
            return try row?.first?.data.map { try PropertyListDecoder().decode(RouteSnapshot.self, from: $0) }
        }
    }

    func importLegacy(in db: SQLiteDatabase) throws {
        try database.importLegacyFile(at: database.legacySnapshotURL, marker: "navigation-plan-cutover-v2", in: db) { data in
            let snapshot = try JSONDecoder().decode(RouteSnapshot.self, from: data)
            if try db.query("SELECT 1 FROM latest_navigation_plan WHERE slot = 1").isEmpty {
                try store(snapshot, in: db)
            } else {
                // Keep the current SQLite plan when an older build left a separate snapshot.
                try database.insertPlan(snapshot, in: db)
            }
        }
    }

    private func store(_ snapshot: RouteSnapshot, in db: SQLiteDatabase) throws {
        let previous = try db.query("SELECT plan_id FROM latest_navigation_plan WHERE slot = 1").first?.first
        try database.insertPlan(snapshot, in: db)
        try db.execute("""
            INSERT INTO latest_navigation_plan VALUES (1, ?)
            ON CONFLICT(slot) DO UPDATE SET plan_id = excluded.plan_id
            """, [.text(snapshot.id.uuidString)])
        if let previous, previous.string != snapshot.id.uuidString {
            try db.execute("DELETE FROM navigation_plans WHERE id = ? AND id NOT IN (SELECT plan_id FROM runs)", [previous])
        }
    }
}

nonisolated extension RouteDatabase {
    static func encodePlan(_ snapshot: RouteSnapshot) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(snapshot)
    }

    func insertPlan(_ snapshot: RouteSnapshot, versionID: String? = nil, in db: SQLiteDatabase) throws {
        try db.execute("""
            INSERT INTO navigation_plans (id, version_id, planned_departure, snapshot, planned_distance_m)
            VALUES (?, ?, ?, ?, ?) ON CONFLICT(id) DO NOTHING
            """, [.text(snapshot.id.uuidString), Self.text(versionID), .real(snapshot.plannedDeparture.timeIntervalSince1970),
                  .blob(try Self.encodePlan(snapshot)), Self.real(Self.plannedDistance(of: snapshot))])
    }

    static func plannedDistance(of snapshot: RouteSnapshot) -> Double? {
        let distances = snapshot.legs.map(\.distance)
        if !distances.isEmpty, distances.allSatisfy({ $0.isFinite && $0 >= 0 }) {
            let total = distances.reduce(0, +)
            if total.isFinite, total > 0 { return total }
        }
        let length = snapshot.geometry.totalLength
        return length.isFinite && length >= 0 ? length : nil
    }
}
