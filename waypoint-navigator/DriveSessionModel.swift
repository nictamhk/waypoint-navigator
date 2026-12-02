import Foundation
import Observation
import NavigationCore

/// Serializes filtering, route matching and signal monitoring away from the UI actor.
private actor DriveLocationProcessor {
    private var service: RouteMatchingService
    private var lastFix: LocationFix?
    private var lastFixWall = Date()

    init(geometry: RouteGeometry) {
        service = RouteMatchingService(geometry: geometry)
    }

    func ingest(_ fix: LocationFix, liveGPS: Bool) -> RouteMatchingService.Observation {
        let observation = service.ingest(fix, now: liveGPS ? Date() : nil)
        lastFix = fix
        lastFixWall = Date()
        return observation
    }

    func tick(liveGPS: Bool, replaySpeed: Double) -> SignalState {
        guard let lastFix else { return service.signalState }
        let now = liveGPS
            ? Date()
            : lastFix.timestamp.addingTimeInterval(Date().timeIntervalSince(lastFixWall) * replaySpeed)
        return service.tick(now: now)
    }
}

/// Owns one live or replay drive session. The route planner and debug harness both use this
/// controller so GPS, matching, signal monitoring and task cleanup have a single implementation.
@MainActor
@Observable
final class DriveSessionModel {
    private static weak var activeSession: DriveSessionModel?

    enum State: Equatable {
        case idle
        case acquiringGPS
        case driving
        case locationPermissionDenied(LocationAuthorization)
        case locationUnavailable
        case signalLost
        case finished
    }

    private(set) var state: State = .idle
    private(set) var snapshot: RouteSnapshot?
    private(set) var latest: RouteMatchingService.Observation?
    private(set) var lastReliableObservation: RouteMatchingService.Observation?
    private(set) var lastReliableProgress: Double?
    private(set) var rawFix: LocationFix?
    private(set) var signal: SignalState = .acquiring
    private(set) var acceptedCount = 0
    private(set) var rejectedCount = 0

    private(set) var skippedStopIDs: Set<UUID> = []

    private var processor: DriveLocationProcessor?
    private var driveTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private let sourceFactory: ((Bool, RouteGeometry) -> any LocationServicing)?
    private let acquisitionTimeout: TimeInterval
    private var acquisitionStartedAt: Date?
    private var sessionGeneration = UUID()

    init(acquisitionTimeout: TimeInterval = 20,
         sourceFactory: ((Bool, RouteGeometry) -> any LocationServicing)? = nil) {
        self.acquisitionTimeout = acquisitionTimeout
        self.sourceFactory = sourceFactory
    }

    var isDriving: Bool {
        switch state {
        case .acquiringGPS, .driving, .signalLost: true
        default: false
        }
    }

    /// Confirmed chainage along the planned geometry. Unreliable, reversing, or stale matches
    /// are deliberately unavailable instead of being reported as zero or raw GPS displacement.
    var progress: Double? {
        guard state == .driving,
              signal == .good,
              let snapshot,
              snapshot.geometry.totalLength.isFinite,
              snapshot.geometry.totalLength > 0,
              let observation = latest,
              observation.isReliable,
              let matchedProgress = observation.match?.progress,
              matchedProgress.isFinite else { return nil }
        return min(max(matchedProgress, 0), snapshot.geometry.totalLength)
    }

    var nextStop: StopPlan? {
        guard let snapshot, let progress else { return nil }
        return snapshot.stops
            .filter { $0.chainage.isFinite && $0.chainage > progress + 1 }
            .sorted { $0.chainage < $1.chainage }
            .first
    }

    var remainingDistance: Double? {
        guard let snapshot, let progress,
              snapshot.geometry.totalLength.isFinite,
              snapshot.geometry.totalLength > 0 else { return nil }
        return max(snapshot.geometry.totalLength - progress, 0)
    }

    func remainingDistance(to stop: StopPlan) -> Double? {
        guard let snapshot, let progress,
              snapshot.geometry.totalLength.isFinite,
              snapshot.geometry.totalLength > 0,
              stop.chainage.isFinite,
              stop.chainage >= 0,
              stop.chainage <= snapshot.geometry.totalLength else { return nil }
        return max(stop.chainage - progress, 0)
    }

    func startDrive(snapshot: RouteSnapshot, liveGPS: Bool = true,
                    replaySpeed: Double = 10, addJitter: Bool = false,
                    addDropout: Bool = false) {
        if Self.activeSession === self, isDriving { return }
        if let activeSession = Self.activeSession, activeSession !== self {
            activeSession.stopDrive()
        }
        cancelSessionTasks()
        let generation = UUID()
        sessionGeneration = generation
        Self.activeSession = self
        self.snapshot = snapshot
        let processor = DriveLocationProcessor(geometry: snapshot.geometry)
        self.processor = processor
        latest = nil
        lastReliableObservation = nil
        lastReliableProgress = nil
        skippedStopIDs.removeAll()
        rawFix = nil
        signal = .acquiring
        acceptedCount = 0
        rejectedCount = 0

        let source: any LocationServicing
        if let sourceFactory {
            source = sourceFactory(liveGPS, snapshot.geometry)
        } else if liveGPS {
            var configuration = CoreLocationService.Configuration()
            configuration.requestsBackgroundUpdates = false
            source = CoreLocationService(configuration: configuration)
        } else {
            let track = TrackBuilder.along(snapshot.geometry, speed: 12, interval: 1)
            var faults = ReplayLocationService.Faults()
            if addJitter { faults.jitterSigma = 5 }
            if addDropout {
                let start = Double(track.count) * 0.4
                faults.dropouts = [start...(start + 20)]
            }
            source = ReplayLocationService(track: track, speedMultiplier: replaySpeed, faults: faults)
        }

        state = liveGPS ? .acquiringGPS : .driving
        acquisitionStartedAt = liveGPS ? Date() : nil
        driveTask = Task { [weak self] in
            for await fix in source.fixStream() {
                guard let self, !Task.isCancelled else { break }
                let observation = await processor.ingest(fix, liveGPS: liveGPS)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.receive(observation, generation: generation)
            }
            guard !Task.isCancelled, let self,
                  self.sessionGeneration == generation else { return }
            self.finishDrive(as: .finished)
        }

        if let authorizationSource = source as? any LocationAuthorizationProviding {
            authorizationTask = Task { [weak self] in
                for await authorization in authorizationSource.authorizationStream() {
                    guard let self, !Task.isCancelled,
                          self.sessionGeneration == generation else { return }
                    switch authorization {
                    case .denied, .restricted:
                        self.finishDrive(as: .locationPermissionDenied(authorization), generation: generation)
                    case .whenInUse, .always, .notDetermined:
                        break
                    }
                }
            }
        }

        // This watchdog covers initial GPS acquisition and signal gaps during a live drive.
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, self.sessionGeneration == generation,
                      let processor = self.processor else { return }
                if liveGPS, self.state == .acquiringGPS,
                   let started = self.acquisitionStartedAt,
                   Date().timeIntervalSince(started) >= self.acquisitionTimeout {
                    self.finishDrive(as: .locationUnavailable, generation: generation)
                    return
                }
                let signal = await processor.tick(liveGPS: liveGPS, replaySpeed: replaySpeed)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.receive(signal: signal)
            }
        }
    }

    func stopDrive() {
        guard state != .idle && state != .finished else { return }
        finishDrive(as: .finished)
    }

    private func cancelSessionTasks() {
        driveTask?.cancel()
        watchdogTask?.cancel()
        authorizationTask?.cancel()
        driveTask = nil
        watchdogTask = nil
        authorizationTask = nil
        acquisitionStartedAt = nil
    }

    private func finishDrive(as state: State, generation: UUID? = nil) {
        if let generation, sessionGeneration != generation { return }
        sessionGeneration = UUID()
        cancelSessionTasks()
        self.state = state
        processor = nil
        if Self.activeSession === self { Self.activeSession = nil }
    }

    private func receive(_ observation: RouteMatchingService.Observation, generation: UUID) {
        guard sessionGeneration == generation else { return }
        rawFix = observation.fix
        let wasOffRoute = latest?.isOffRoute == true
        latest = observation
        signal = observation.signal
        if observation.isReliable,
           let matchedProgress = observation.match?.progress,
           matchedProgress.isFinite,
           let routeLength = snapshot?.geometry.totalLength,
           routeLength.isFinite, routeLength > 0 {
            if wasOffRoute, let previous = lastReliableProgress, let snapshot {
                for stop in snapshot.stops where stop.index > 0 && stop.index < snapshot.waypoints.count - 1
                    && stop.chainage > previous + 1 && stop.chainage < matchedProgress - 1 {
                    skippedStopIDs.insert(stop.waypointID)
                }
            }
            lastReliableObservation = observation
            lastReliableProgress = min(max(matchedProgress, 0), routeLength)
        }
        if case .rejected = observation.verdict {
            rejectedCount += 1
        } else {
            acceptedCount += 1
            state = .driving
            acquisitionStartedAt = nil
        }
    }

    private func receive(signal: SignalState) {
        self.signal = signal
        if signal == .lost, state == .driving { state = .signalLost }
        else if signal != .lost, state == .signalLost { state = .driving }
    }

    var status: String {
        switch state {
        case .idle: return ""
        case .acquiringGPS: return "Waiting for a GPS location…"
        case .locationPermissionDenied(.restricted):
            return "Location access is restricted on this device. Check Screen Time or device management restrictions."
        case .locationPermissionDenied:
            return "Location access is off. Allow While Using the App in Settings to start a live drive."
        case .locationUnavailable:
            return "Could not acquire a GPS location. Move to an open area and try again."
        case .signalLost: break
        case .finished: return "Drive finished."
        case .driving: break
        }
        guard let observation = latest else {
            return state == .signalLost ? "GPS signal lost. Waiting for a location fix…" : "Waiting for the first fix..."
        }
        var lines: [String] = []
        if state == .signalLost { lines.append("GPS signal lost; waiting for a fix") }
        lines.append("signal \(signal.rawValue) • fix \(describe(observation.verdict)) • accepted \(acceptedCount), rejected \(rejectedCount)")
        if let match = observation.match {
            if observation.isReliable {
                lines.append(String(format: "chainage %.0f m • confirmed progress %.0f m • speed %.1f m/s",
                                    match.chainage, progress ?? 0, match.alongSpeed))
            } else {
                lines.append(String(format: "route progress unavailable • match at %.0f m is not reliable",
                                    match.chainage))
            }
            let heading = match.headingDelta.map { String(format: "%.0f°", $0) } ?? "n/a"
            lines.append(String(format: "lateral %+.1f m • heading Δ %@ • confidence %@ • reversing %@ • reliable %@",
                                match.lateralOffset, heading, match.confidence.rawValue,
                                match.isReversing ? "yes" : "no", observation.isReliable ? "yes" : "no"))
            if let nextStop {
                let name = snapshot?.waypoints[nextStop.index].name.resolved(preferring: ["en"]) ?? "stop"
                lines.append(String(format: "next: %@ in %.0f m", name, nextStop.chainage - match.progress))
            }
        }
        return lines.joined(separator: "\n")
    }

    private func describe(_ verdict: LocationQualityFilter.Verdict) -> String {
        switch verdict {
        case .good: return "good"
        case .degraded: return "degraded"
        case .rejected(let reason): return "rejected (\(reason.rawValue))"
        }
    }
}
