import Foundation

/// Chooses ordered stops on independently routed corridors. No Apple frameworks required.
enum ReverseRoutePlanner {
    struct Candidate {
        let chainage: Double
        let distance: Double
        let headingError: Double
    }

    struct Corridor<Payload> {
        let length: Double
        let candidates: [[Candidate]]
        let payload: Payload
    }

    struct Section<Payload> {
        let start: Int
        let end: Int
        let chainages: [Double]
        let payload: Payload
    }

    struct Plan<Payload> {
        let sections: [Section<Payload>]
        let reviewIndices: Set<Int>
    }

    enum PlanningError: Error { case invalidCorridor }

    /// Requests each corridor once. An unmatched/ambiguous stop becomes a mandatory
    /// anchor; both subcorridors are then independently routed, with that stop flagged.
    @MainActor
    static func plan<Payload>(count: Int,
        corridor: (Int, Int) async throws -> Corridor<Payload>
    ) async throws -> Plan<Payload> {
        guard count >= 2 else { throw PlanningError.invalidCorridor }
        func build(_ start: Int, _ end: Int) async throws -> Plan<Payload> {
            try Task.checkCancellation()
            let route = try await corridor(start, end)
            guard route.length.isFinite, route.length > 0,
                  route.candidates.count == end - start - 1 else {
                throw PlanningError.invalidCorridor
            }
            var chainages = [0.0]
            for (offset, candidates) in route.candidates.enumerated() {
                let eligible = candidates.filter {
                    $0.chainage.isFinite && $0.distance.isFinite && $0.distance >= 0 &&
                    $0.headingError.isFinite &&
                    $0.chainage >= chainages.last! + 2 &&
                    $0.chainage <= route.length - 2 &&
                    ($0.distance <= 30 || ($0.distance <= 60 && $0.headingError <= 45))
                }.sorted {
                    if abs($0.distance - $1.distance) > 0.001 { return $0.distance < $1.distance }
                    return $0.headingError < $1.headingError
                }
                if let best = eligible.first,
                   !eligible.dropFirst().contains(where: {
                       $0.distance <= best.distance + 5 &&
                       abs($0.chainage - best.chainage) > 20
                   }) {
                    chainages.append(best.chainage)
                } else {
                    let anchor = start + offset + 1
                    let before = try await build(start, anchor)
                    let after = try await build(anchor, end)
                    return Plan(sections: before.sections + after.sections,
                                reviewIndices: before.reviewIndices.union(after.reviewIndices).union([anchor]))
                }
            }
            chainages.append(route.length)
            return Plan(sections: [Section(start: start, end: end,
                                           chainages: chainages, payload: route.payload)],
                        reviewIndices: [])
        }
        return try await build(0, count - 1)
    }
}
