import Foundation

/// Combines quality filtering, signal monitoring and route matching into one deterministic unit.
/// The NavigationEngine feeds it fixes (and a watchdog tick) and reads the resulting observations.
public struct RouteMatchingService: Sendable {
    public struct Observation: Sendable {
        public let fix: LocationFix
        public let verdict: LocationQualityFilter.Verdict
        /// nil when the fix was rejected (or the route is degenerate).
        public let match: RouteMatch?
        public let signal: SignalState

        public let isOffRoute: Bool
        public let provisionalChainage: Double?

        public init(fix: LocationFix, verdict: LocationQualityFilter.Verdict, match: RouteMatch?, signal: SignalState,
                    isOffRoute: Bool = false, provisionalChainage: Double? = nil) {
            self.isOffRoute = isOffRoute
            self.provisionalChainage = provisionalChainage
            self.fix = fix
            self.verdict = verdict
            self.match = match
            self.signal = signal
        }

        /// True when announcements may be driven by this observation.
        public var isReliable: Bool {
            guard !isOffRoute, signal == .good, let match else { return false }
            return match.confidence != .low && !match.isReversing
        }
    }

    private var filter: LocationQualityFilter
    private var matcher: RouteMatcher
    private var monitor: SignalMonitor

    private var isOffRoute = false
    private var confirmedProgress: Double?
    private var departureStart: Date?
    private var departureCount = 0
    private var rejoinCount = 0
    private var rejoinChainage: Double?
    private var lastEvidenceTime: Date?

    public init(geometry: RouteGeometry,
                filter: LocationQualityFilter.Configuration = LocationQualityFilter.Configuration(),
                matcher: RouteMatcher.Configuration = RouteMatcher.Configuration(),
                signal: SignalMonitor.Configuration = SignalMonitor.Configuration(),
                restoringProgress: Double? = nil) {
        self.filter = LocationQualityFilter(configuration: filter)
        self.matcher = RouteMatcher(geometry: geometry, configuration: matcher, restoringProgress: restoringProgress)
        self.monitor = SignalMonitor(configuration: signal)
        if let restoringProgress, restoringProgress.isFinite,
           restoringProgress >= 0, restoringProgress <= geometry.totalLength {
            self.confirmedProgress = restoringProgress
        }
    }

    public var geometry: RouteGeometry { matcher.geometry }
    public var signalState: SignalState { monitor.state }

    /// - Parameter now: wall-clock time for staleness and signal timing; nil in replays (fix time is used).
    public mutating func ingest(_ fix: LocationFix, now: Date? = nil) -> Observation {
        let verdict = filter.assess(fix, now: now)
        let signal = monitor.record(verdict, at: now ?? fix.timestamp)
        var match: RouteMatch?
        var preview: RouteGeometry.Projection?
        if verdict != .good || lastEvidenceTime.map({ fix.timestamp.timeIntervalSince($0) > 5 }) == true {
            clearEvidence()
        }
        if verdict == .good {
            let elapsed = lastEvidenceTime.map { fix.timestamp.timeIntervalSince($0) } ?? 0
            let lastStepAllowance = max(15, (fix.speed ?? 15) * max(0, elapsed) * 1.5)
            lastEvidenceTime = fix.timestamp
            var trial = matcher
            match = trial.update(fix)
            let far = max(30, 3 * fix.horizontalAccuracy)
            if isOffRoute || (match?.distanceToRoute ?? 0) > far {
                let candidates = geometry.candidates(near: fix.coordinate, maxDistance: .infinity)
                let nearest = candidates.map(\.distance).min()
                if let nearest, nearest > far {
                    departureStart = departureStart ?? fix.timestamp
                    departureCount += 1
                    if departureCount >= 3, let start = departureStart,
                       fix.timestamp.timeIntervalSince(start) >= 5 {
                        isOffRoute = true
                    }
                } else {
                    departureStart = nil
                    departureCount = 0
                }

                if isOffRoute, let nearest {
                    preview = plausibleProjection(candidates, nearest: nearest, fix: fix)
                    if let point = preview, point.distance <= 20,
                       (fix.speed ?? 0) < 2 || fix.course.map({ directedAngleDifference($0, point.segmentBearing) <= 45 }) == true {
                        let consistent = rejoinChainage.map {
                            let delta = point.chainage - $0
                            return delta >= -10 && delta <= fix.horizontalAccuracy * 2 + lastStepAllowance
                        } ?? false
                        rejoinCount = consistent ? rejoinCount + 1 : 1
                        rejoinChainage = point.chainage
                        if rejoinCount >= 3 {
                            match = matcher.update(fix, rejoiningAt: point)
                            isOffRoute = false
                            preview = nil
                            clearEvidence()
                        }
                    } else {
                        rejoinCount = 0
                        rejoinChainage = nil
                    }
                }
            } else {
                clearEvidence()
                matcher = trial
            }
        } else if verdict == .degraded {
            var trial = matcher
            match = trial.update(fix)
        }
        let observation = Observation(fix: fix, verdict: verdict, match: match, signal: signal,
                                      isOffRoute: isOffRoute, provisionalChainage: preview?.chainage)
        if observation.isReliable { confirmedProgress = match?.progress }
        return observation
    }

    private mutating func clearEvidence() {
        departureCount = 0
        departureStart = nil
        rejoinCount = 0
        rejoinChainage = nil
    }

    private func plausibleProjection(_ candidates: [RouteGeometry.Projection], nearest: Double,
                                     fix: LocationFix) -> RouteGeometry.Projection? {
        let tolerance = max(5, fix.horizontalAccuracy)
        var choices = candidates.filter { $0.distance <= nearest + tolerance }
        if choices.count > 1, (fix.speed ?? 0) >= 2, let course = fix.course {
            let aligned = choices.filter { directedAngleDifference(course, $0.segmentBearing) <= 45 }
            if !aligned.isEmpty { choices = aligned }
        }
        if choices.count > 1, let confirmedProgress {
            let forward = choices.filter { $0.chainage >= confirmedProgress - tolerance }
            if !forward.isEmpty { choices = forward }
        }
        guard let best = choices.min(by: { $0.distance < $1.distance }),
              choices.allSatisfy({ abs($0.chainage - best.chainage) <= tolerance }) else { return nil }
        return best
    }

    /// Watchdog: call about once a second so signal loss is noticed even when no fixes arrive.
    @discardableResult
    public mutating func tick(now: Date) -> SignalState {
        let state = monitor.tick(at: now)
        if state != .good { clearEvidence() }
        return state
    }

    /// Switches to new geometry (after a reroute). Progress restarts on the new route.
    public mutating func replaceGeometry(_ geometry: RouteGeometry) {
        matcher.reset(geometry: geometry)
        filter.reset()
        confirmedProgress = nil
        isOffRoute = false
        lastEvidenceTime = nil
        clearEvidence()
    }
}
