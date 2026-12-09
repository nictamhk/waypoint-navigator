import Foundation

public protocol SnapshotStore: Sendable {
    func save(_ snapshot: RouteSnapshot) throws
    func load() throws -> RouteSnapshot?
}
