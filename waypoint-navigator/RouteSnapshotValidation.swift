import Foundation
import NavigationCore

enum RouteSnapshotConversionError: LocalizedError, Equatable {
    case incompleteRoute
    case missingGeometry(leg: Int)
    case invalidGeometry(leg: Int)
    case disconnectedLegs(afterLeg: Int, gap: Double)
    case invalidLegMetadata(leg: Int)
    case invalidMergedGeometry
    case invalidEndpoints
    case invalidLegBoundaries
    case invalidWaypointReference(index: Int)
    case invalidStopPlan(index: Int)

    var errorDescription: String? {
        switch self {
        case .incompleteRoute:
            return "The route is incomplete. Wait for every driving leg to finish calculating."
        case .missingGeometry(let leg):
            return "Driving leg \(leg + 1) has no route geometry. Recalculate the route."
        case .invalidGeometry(let leg):
            return "Driving leg \(leg + 1) has invalid or zero-length route geometry."
        case .disconnectedLegs(let leg, let gap):
            return "Driving legs \(leg + 1) and \(leg + 2) are disconnected by about \(Int(gap.rounded())) m. Recalculate the route."
        case .invalidLegMetadata(let leg):
            return "Driving leg \(leg + 1) has invalid distance or travel time."
        case .invalidMergedGeometry:
            return "The calculated route geometry cannot be used for navigation."
        case .invalidEndpoints:
            return "The route needs a valid origin and destination before driving can start."
        case .invalidLegBoundaries:
            return "The route has invalid leg boundaries. Recalculate the route before starting a drive."
        case .invalidWaypointReference(let index):
            return "Route leg \(index + 1) does not connect the expected waypoints. Recalculate the route."
        case .invalidStopPlan(let index):
            return "The arrival plan for waypoint \(index + 1) is invalid. Recalculate the route."
        }
    }
}

extension RouteSnapshot {
    func validateForDrive() throws {
        guard waypoints.count >= 2,
              waypoints.first?.source == .origin,
              waypoints.last?.source == .destination,
              Set(waypoints.map(\.id)).count == waypoints.count,
              waypoints.allSatisfy({ $0.coordinate.isValidForNavigation }) else {
            throw RouteSnapshotConversionError.invalidEndpoints
        }
        guard legs.count == waypoints.count - 1,
              legs.allSatisfy({ $0.distance.isFinite && $0.distance > 0
                  && $0.expectedTravelTime.isFinite && $0.expectedTravelTime >= 0 }),
              geometry.vertices.count >= 2,
              geometry.cumulativeDistance.count == geometry.vertices.count,
              geometry.totalLength.isFinite, geometry.totalLength > 0,
              geometry.vertices.allSatisfy(\.isValidForNavigation),
              geometry.cumulativeDistance.allSatisfy(\.isFinite) else {
            throw RouteSnapshotConversionError.invalidMergedGeometry
        }

        let boundaries = geometry.legEndVertexIndices
        guard boundaries.count == legs.count,
              boundaries.last == geometry.vertices.indices.last,
              boundaries.allSatisfy({ geometry.vertices.indices.contains($0) && $0 > 0 }),
              zip(boundaries, boundaries.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else {
            throw RouteSnapshotConversionError.invalidLegBoundaries
        }
        for index in legs.indices {
            guard legs[index].fromWaypointID == waypoints[index].id,
                  legs[index].toWaypointID == waypoints[index + 1].id else {
                throw RouteSnapshotConversionError.invalidWaypointReference(index: index)
            }
        }

        guard stops.count == waypoints.count,
              plannedDeparture.timeIntervalSince1970.isFinite else {
            throw RouteSnapshotConversionError.invalidStopPlan(index: 0)
        }
        for index in waypoints.indices {
            let stop = stops[index]
            let expectedChainage = index == 0 ? 0 : geometry.cumulativeDistance[boundaries[index - 1]]
            guard stop.index == index,
                  stop.waypointID == waypoints[index].id,
                  (0...geometry.totalLength).contains(stop.chainage),
                  abs(stop.chainage - expectedChainage) <= 0.01,
                  stop.baselineOffset.isFinite,
                  stop.baselineArrival.timeIntervalSince1970.isFinite,
                  stop.baselineDeparture.timeIntervalSince1970.isFinite,
                  stop.baselineDeparture >= stop.baselineArrival else {
                throw RouteSnapshotConversionError.invalidStopPlan(index: index)
            }
        }

        guard zip(geometry.cumulativeDistance, geometry.cumulativeDistance.dropFirst())
            .allSatisfy({ $0.0 < $0.1 }) else {
            throw RouteSnapshotConversionError.invalidMergedGeometry
        }
    }
}

extension GeoCoordinate {
    var isValidForNavigation: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}
