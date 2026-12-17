import Foundation
import NavigationCore

/// Temporary working data for the active refinement. Saved routes use the regular route store.
nonisolated struct RoadTripRefinement: Codable, Identifiable, Sendable {
    let id: UUID
    let expiresAt: Date
    let baseline: SavedRouteDirection
    let expressMode: Bool
    var placedSections: [Int: [PlacedStop]] = [:]
    var hasReducedCoverage: Bool?
    var intervalWaypointIDs: Set<UUID>?
    var result: SavedRouteDirection?

    // Explicit initialization lets persisted jobs retain their original identity and expiration.
    init(baseline: SavedRouteDirection, expressMode: Bool) {
        id = UUID()
        expiresAt = Date.now.addingTimeInterval(86_400)
        self.baseline = baseline
        self.expressMode = expressMode
    }
}

nonisolated extension RouteDatabase {
    func loadRoadTripRefinement() throws -> RoadTripRefinement? {
        let db = try connection()
        try db.execute("DELETE FROM road_trip_refinement WHERE expires_at <= ?", [.real(Date.now.timeIntervalSince1970)])
        guard let data = try db.query("SELECT payload FROM road_trip_refinement WHERE slot = 1").first?[0].data else {
            return nil
        }
        return try JSONDecoder().decode(RoadTripRefinement.self, from: data)
    }

    func saveRoadTripRefinement(_ job: RoadTripRefinement, replacing: Bool = false) throws {
        let db = try connection()
        let payload = SQLiteDatabase.Value.blob(try JSONEncoder().encode(job))
        if replacing {
            try db.execute("INSERT OR REPLACE INTO road_trip_refinement VALUES (1, ?, ?, ?)",
                           [.text(job.id.uuidString), .real(job.expiresAt.timeIntervalSince1970), payload])
        } else {
            try db.execute("UPDATE road_trip_refinement SET payload = ? WHERE slot = 1 AND job_id = ?",
                           [payload, .text(job.id.uuidString)])
        }
    }

    func deleteRoadTripRefinement(id: UUID) throws {
        try connection().execute("DELETE FROM road_trip_refinement WHERE slot = 1 AND job_id = ?", [.text(id.uuidString)])
    }
}
