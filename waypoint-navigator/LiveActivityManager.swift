import ActivityKit
import Foundation
import OSLog

/// All ActivityKit operations for a drive pass through one ordered stream. A newer fix
/// replaces any buffered fix while ActivityKit is still accepting the previous update.
@MainActor
final class LiveActivityManager {
    typealias State = DriveActivityAttributes.ContentState
    typealias DriveActivity = Activity<DriveActivityAttributes>
    static let shared = LiveActivityManager()
    private let log = Logger(subsystem: "WaypointNavigator", category: "DriveActivity")
    private var sessionID: UUID?
    private var input: AsyncStream<State>.Continuation?
    private var worker: Task<Void, Never>?
    private var activity: DriveActivity?
    private var completed: DriveActivity?
    private var lastFixState: State?
    private var previous: State?
    private var forceRecoveryUpdate = false
    private var unreliableSince: Date?

    func reconcile(restoredSessionID: UUID? = nil) {
        // An interrupted drive starts its activity again when the driver resumes it.
        let obsolete = DriveActivity.activities.filter { $0.attributes.sessionID != restoredSessionID }
        let preceding = worker
        worker = Task {
            await preceding?.value
            for item in obsolete { await item.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func start(_ attributes: DriveActivityAttributes, initial: State) {
        if let completed { end(completed.attributes.sessionID) }
        if let sessionID { end(sessionID) }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        sessionID = attributes.sessionID
        let (stream, continuation) = AsyncStream<State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        input = continuation
        let preceding = worker
        worker = Task {
            await preceding?.value
            guard sessionID == attributes.sessionID else { return }
            do {
                let content = ActivityContent(state: initial, staleDate: initial.staleDate)
                let item: DriveActivity
                if let existing = DriveActivity.activities.first(where: { $0.attributes.sessionID == attributes.sessionID }) {
                    item = existing
                } else {
                    item = try DriveActivity.request(attributes: attributes, content: content, pushType: nil)
                }
                activity = item
                var displayed = item.content.state
                for await state in stream {
                    guard sessionID == attributes.sessionID,
                          item.activityState == .active || item.activityState == .stale else { break }
                    displayed = state.refreshed(after: displayed)
                    await item.update(ActivityContent(state: displayed, staleDate: displayed.staleDate))
                    log.debug("Drive activity update accepted: \(state.status.rawValue, privacy: .public)")
                }
            } catch {
                log.error("Could not start drive activity: \(error.localizedDescription, privacy: .public)")
            }
        }
        previous = initial
    }

    func unavailable(_ id: UUID, at date: Date, lost: Bool = false) {
        guard id == sessionID, var held = previous else { return }
        if unreliableSince == nil { unreliableSince = date }
        forceRecoveryUpdate = true
        guard held.status != .gpsUnavailable, let since = unreliableSince else { return }
        if date.timeIntervalSince(since) < 60 {
            guard lost, held.status != .held, let confirmed = lastFixState else { return }
            held = confirmed
            held.status = .held
            previous = held
            input?.yield(held)
            return
        }
        held = State(status: .gpsUnavailable, updated: date, totalStops: held.totalStops,
                     stopID: held.stopID, occurrence: held.occurrence, nextName: held.nextName,
                     nextNameFrench: held.nextNameFrench, alternateNextNames: held.alternateNextNames,
                     nextNameLocaleIdentifiers: held.nextNameLocaleIdentifiers,
                     nextNameIndex: held.nextNameIndex, connectingRoutes: held.connectingRoutes,
                     lastDestinationArrival: held.destinationArrival ?? held.lastDestinationArrival,
                     destinationTimeZoneIdentifier: held.destinationTimeZoneIdentifier,
                     originTimeZoneIdentifier: held.originTimeZoneIdentifier)
        previous = held
        input?.yield(held)
    }

    func setConnectingRoutes(_ routes: [UUID: [DriveActivityAttributes.ConnectionChip]], session id: UUID) {
        guard sessionID == id, var state = previous else { return }
        if let stop = lastFixState?.stopID { lastFixState?.connectingRoutes = routes[stop] }
        let chips = state.stopID.flatMap { routes[$0] }
        guard state.connectingRoutes != chips else { return }
        state.connectingRoutes = chips
        previous = state
        input?.yield(state)
    }

    func setRouteTimeZones(origin: TimeZone?, destination: TimeZone?, session id: UUID) {
        let originID = origin?.identifier
        let destinationID = destination?.identifier
        guard sessionID == id, var state = previous,
              state.originTimeZoneIdentifier != originID || state.destinationTimeZoneIdentifier != destinationID else { return }
        // A presentation update leaves the original fix timestamp and signal status intact.
        state.originTimeZoneIdentifier = originID
        state.destinationTimeZoneIdentifier = destinationID
        lastFixState?.originTimeZoneIdentifier = originID
        lastFixState?.destinationTimeZoneIdentifier = destinationID
        previous = state
        input?.yield(state)
    }

    func publish(_ state: State, session id: UUID) {
        guard sessionID == id else { return }
        var state = state
        state.destinationTimeZoneIdentifier = state.destinationTimeZoneIdentifier ?? previous?.destinationTimeZoneIdentifier
        state.originTimeZoneIdentifier = state.originTimeZoneIdentifier ?? previous?.originTimeZoneIdentifier
        if state.destinationArrival == nil {
            state.lastDestinationArrival = previous?.destinationArrival ?? previous?.lastDestinationArrival
        }
        lastFixState = state
        if state.status == .arrived { end(id, final: state); return }
        guard forceRecoveryUpdate || previous.map({ state.needsUpdate(after: $0) }) != false else { return }
        forceRecoveryUpdate = false
        unreliableSince = nil
        previous = state
        input?.yield(state)
    }

    func end(_ id: UUID, final: State? = nil) {
        if let completed, completed.attributes.sessionID == id {
            self.completed = nil
            let preceding = worker
            worker = Task {
                await preceding?.value
                await completed.end(nil, dismissalPolicy: .immediate)
            }
            return
        }
        guard sessionID == id else { return }
        sessionID = nil
        input?.finish()
        input = nil
        let preceding = worker
        let ending = activity
        completed = final == nil ? nil : ending
        activity = nil
        lastFixState = nil
        previous = nil
        unreliableSince = nil
        forceRecoveryUpdate = false
        worker = Task {
            await preceding?.value
            await ending?.end(final.map { ActivityContent(state: $0, staleDate: nil) },
                              dismissalPolicy: final == nil ? .immediate : .after(.now.addingTimeInterval(60)))
        }
    }
}
