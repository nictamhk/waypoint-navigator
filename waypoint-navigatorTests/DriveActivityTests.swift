import ActivityKit
import Foundation
import Testing
@testable import waypoint_navigator

@MainActor
struct DriveActivityTests {
    @Test func updatePolicy() {
        let initial = DriveActivityAttributes.ContentState(status: .onRoute, updated: .now,
            totalStops: 5, stopID: UUID(), occurrence: 1, meters: 1000, progress: 0.1)
        var changed = initial
        changed.updated.addTimeInterval(1)
        changed.meters = 900
        #expect(!changed.needsUpdate(after: initial))
        changed.updated.addTimeInterval(19)
        #expect(changed.needsUpdate(after: initial))
        changed = initial
        changed.occurrence = 2
        #expect(changed.needsUpdate(after: initial))
        changed = initial
        changed.status = .offRoute
        #expect(changed.needsUpdate(after: initial))
        changed = initial
        changed.destinationTimeZoneIdentifier = "America/Toronto"
        #expect(changed.needsUpdate(after: initial))
        changed = initial
        changed.updated.addTimeInterval(60)
        #expect(changed.needsUpdate(after: initial))
    }

    // Exercises the system service on the device and records the time to observe its
    // changed content. The OS controls when the corresponding UI is actually displayed.
    @Test(.enabled(if: ActivityAuthorizationInfo().areActivitiesEnabled))
    func localActivityDelivery() async throws {
        typealias DriveActivity = Activity<DriveActivityAttributes>
        let id = UUID()
        let attributes = DriveActivityAttributes(sessionID: id, routeID: nil, routeNumber: "42",
            routeName: "Measurement", destination: "Terminus", red: 0, green: 0.3, blue: 0.7)
        let manager = LiveActivityManager.shared
        var state = DriveActivityAttributes.ContentState(status: .acquiring, updated: .now, totalStops: 2)
        manager.start(attributes, initial: state)
        defer { manager.end(id) }
        func current() -> DriveActivity? { DriveActivity.activities.first { $0.attributes.sessionID == id } }
        func waitFor(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(predicate())
        }
        try await waitFor { current() != nil }
        for index in 1...2 {
            state.status = .onRoute
            state.stopID = UUID()
            state.occurrence = index
            state.nextName = "Stop \(index)"
            state.updated = .now
            let start = ContinuousClock.now
            manager.publish(state, session: id)
            try await waitFor { current()?.content.state.occurrence == index }
            print("DriveActivity stop \(index) observed after \(start.duration(to: .now))")
        }
        let loss = state.updated.addingTimeInterval(1)
        manager.unavailable(id, at: loss, lost: true)
        try await waitFor { current()?.content.state.status == .held }
        manager.unavailable(id, at: loss.addingTimeInterval(61), lost: true)
        try await waitFor { current()?.content.state.status == .gpsUnavailable }
        state.updated = loss.addingTimeInterval(62)
        manager.publish(state, session: id)
        try await waitFor { current()?.content.state.status == .onRoute }

        let item = try #require(current())
        state = DriveActivityAttributes.ContentState(status: .arrived, updated: .now, totalStops: 2)
        manager.publish(state, session: id)
        try await waitFor { item.activityState == .ended || item.activityState == .dismissed }
        #expect(item.content.state.status == .arrived)
        #expect(item.content.state.nextName == nil)
        manager.end(id)
        try await waitFor { current() == nil }
    }
}
