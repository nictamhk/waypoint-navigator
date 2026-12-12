import Foundation
import CoreLocation
import Observation
import OSLog
import NavigationCore

/// Serializes filtering, route matching and signal monitoring away from the UI actor.
private actor DriveLocationProcessor {
    private var service: RouteMatchingService
    private var lastFix: LocationFix?
    private var lastFixWall: Date?

    init(geometry: RouteGeometry) {
        service = RouteMatchingService(geometry: geometry)
    }

    func ingest(_ fix: LocationFix, liveGPS: Bool, now: Date) -> RouteMatchingService.Observation {
        let observation = service.ingest(fix, now: liveGPS ? now : nil)
        lastFix = fix
        lastFixWall = now
        return observation
    }

    func tick(liveGPS: Bool, replaySpeed: Double, now: Date) -> SignalState {
        guard let lastFix, let lastFixWall else { return service.signalState }
        let signalTime = liveGPS
            ? now
            : lastFix.timestamp.addingTimeInterval(now.timeIntervalSince(lastFixWall) * replaySpeed)
        return service.tick(now: signalTime)
    }
}

/// Owns one live or replay drive session. The route planner and debug harness both use this
/// controller so GPS, matching, signal monitoring and task cleanup have a single implementation.
@MainActor
@Observable
final class DriveSessionModel {
    private static weak var activeSession: DriveSessionModel?
    private static let storageLog = Logger(subsystem: "WaypointNavigator", category: "DriveHistory")
    private static let stopoverDepartureDistance = 12.0
    private static let destinationArrivalRadius = 10.0

    enum State: Equatable {
        case idle
        case acquiringGPS
        case driving
        case locationPermissionDenied(LocationAuthorization)
        case locationUnavailable
        case signalLost
        case arrived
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
    private(set) var destinationTimeZone: TimeZone?
    private(set) var originTimeZone: TimeZone?
    private(set) var arrivedAt: Date?

    // Session-local timetable shift; set only once on the first reliable match.
    private(set) var scheduleOffset: TimeInterval = 0
    private var hasCalibratedSchedule = false
    private(set) var activeStopover: StopPlan?
    private var lastStopoverSequence = 0
    private let history: DriveHistoryStore?
    private let historyPatternKey: String?
    private var recordingHistory = false
    private var nextHistoryVisit = 0

    func calibratedArrival(_ baseline: Date) -> Date {
        baseline.addingTimeInterval(scheduleOffset)
    }

    func scheduleDeviation(at progress: Double, timestamp: Date) -> TimeInterval? {
        guard hasCalibratedSchedule, let planned = snapshot?.plannedArrival(at: progress) else { return nil }
        return deviation(at: timestamp, plannedPassage: planned)
    }

    private(set) var skippedStopIDs: Set<UUID> = []
    private var announcementEngine = AnnouncementEngine()
    var announcementContent = AnnouncementContent()
    private(set) var announcementsMuted = false
    private let scheduler: AnnouncementScheduler
    private var quebecLookupTask: Task<Bool, Never>?
    private var isInQuebec: Bool?
    private var announcementRequestGeneration = 0

    func setAnnouncementsMuted(_ muted: Bool) {
        announcementsMuted = muted
        if muted { scheduler.clearPending() }
    }

    func repeatNextStop() {
        guard let nextStop else { return }
        requestAnnouncement([.manual], stop: nextStop)
    }

    func playPreset(_ index: Int) {
        guard announcementContent.presets.indices.contains(index) else { return }
        requestAnnouncement([.preset(index)], stop: nil)
    }

    private func validAnnouncement(_ event: Announcement) -> Bool {
        guard event.sessionID == sessionGeneration, isDriving, !announcementsMuted else { return false }
        if event.kinds == [.detour] {
            return latest?.isOffRoute == true && latest?.verdict == .good && signal == .good
        }
        if case .preset = event.kinds.first { return true }
        guard let stop = nextStop, stop == event.stop, latest?.verdict == .good else { return false }
        if event.kinds.contains(.terminus) {
            return remainingTime(to: stop).map { $0 < AnnouncementEngine.terminusLeadTime } == true
        }
        if event.kinds.contains(.reminder) {
            return remainingTime(to: stop).map { $0 <= 60 } == true
        }
        return true
    }

    private func remainingTime(to stop: StopPlan) -> TimeInterval? {
        guard let progress else { return nil }
        return snapshot?.remainingTime(to: stop.baselineArrival, at: progress)
    }

    private func requestAnnouncement(_ kinds: [AnnouncementKind], stop: StopPlan?) {
        guard !kinds.isEmpty, !announcementsMuted, let snapshot else { return }
        var sequence = kinds
        if kinds == [.terminus], let pending = scheduler.pending, pending.stop == stop,
           pending.kinds.contains(.nextStop) {
            sequence = pending.kinds + kinds
        }
        let sessionID = sessionGeneration
        announcementRequestGeneration += 1
        let requestGeneration = announcementRequestGeneration
        Task { [weak self] in
            guard let self else { return }
            let quebec = self.announcementContent.order == .automatic ? await self.resolveQuebecPreference() : false
            guard self.sessionGeneration == sessionID,
                  self.announcementRequestGeneration == requestGeneration,
                  self.isDriving, !self.announcementsMuted else { return }
            self.announcementContent.voices = self.announcementContent.order.voices(inQuebec: quebec)
            self.scheduler.submit(Announcement(sessionID: sessionID, kinds: sequence, stop: stop,
                                               created: self.now(),
                                               parts: self.announcementContent.parts(for: sequence, snapshot: snapshot, stop: stop)))
        }
    }

    private func resolveQuebecPreference() async -> Bool {
        if let isInQuebec { return isInQuebec }
        if quebecLookupTask == nil {
            guard let coordinate = rawFix?.coordinate else {
                isInQuebec = false
                return false
            }
            quebecLookupTask = Task {
                do {
                    let placemarks = try await CLGeocoder().reverseGeocodeLocation(
                        CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
                    guard let placemark = placemarks.first,
                          placemark.isoCountryCode == "CA" else { return false }
                    let province = placemark.administrativeArea?.folding(
                        options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    return province == "QC" || province == "Quebec"
                } catch {
                    return false
                }
            }
        }
        let result = await quebecLookupTask?.value ?? false
        isInQuebec = result
        quebecLookupTask = nil
        return result
    }

    var activityRouteColor: SavedRouteColor?
    var activityRouteID: UUID?

    func scheduleDeviation(at progress: Double, observation: RouteMatchingService.Observation) -> TimeInterval? {
        let isConfirmed = observation.isReliable
        let isUsableDetourProjection = observation.isOffRoute
            && signal == .good
            && observation.signal == .good
            && observation.verdict == .good
            && observation.provisionalChainage != nil
        guard (isConfirmed || isUsableDetourProjection), hasCalibratedSchedule,
              progress.isFinite,
              let passage = snapshot?.plannedArrival(at: progress) else { return nil }
        return deviation(at: observation.fix.timestamp, plannedPassage: passage)
    }

    private func deviation(at timestamp: Date, plannedPassage: Date) -> TimeInterval {
        if let stop = activeStopover {
            let arrival = calibratedArrival(stop.baselineArrival)
            let departure = calibratedArrival(stop.baselineDeparture)
            return timestamp.timeIntervalSince(min(max(timestamp, arrival), departure))
        }
        return timestamp.timeIntervalSince(calibratedArrival(plannedPassage))
    }

    private func activityState(_ snapshot: RouteSnapshot) -> DriveActivityAttributes.ContentState {
        let offRoute = latest?.isOffRoute == true
        let position = offRoute ? provisionalProgress : progress
        let stop = displayNextStop
        let status: DriveActivityAttributes.Status
        if state == .arrived { status = .arrived }
        else if state == .acquiringGPS { status = .acquiring }
        else if offRoute { status = .offRoute }
        else if progress == nil { status = .uncertain }
        else { status = .onRoute }
        var content = DriveActivityAttributes.ContentState(status: status, updated: now(),
                                                           totalStops: snapshot.stops.count - 1)
        content.destinationTimeZoneIdentifier = destinationTimeZone?.identifier
        content.originTimeZoneIdentifier = originTimeZone?.identifier
        if status == .arrived {
            content.progress = 1
            return content
        }
        if let stop {
            content.stopID = stop.id
            content.occurrence = stop.index
            content.nextName = Self.activityName(snapshot, stop.index)
            if let french = snapshot.waypoints[stop.index].name.resolved(preferring: ["fr"]),
               !french.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let label = Self.activityLabel(french)
                if label != content.nextName { content.nextNameFrench = label }
            }
        }
        content.speedKPH = Self.activitySpeedKPH(latest)
        guard let position, let latest, latest.verdict == .good,
              let deviation = scheduleDeviation(at: position, observation: latest) else { return content }
        content.progress = position / snapshot.geometry.totalLength
        content.deviation = deviation
        content.scheduled = stop.map { calibratedArrival($0.baselineArrival) }
        // A projected stop has no trustworthy countdown until route matching rejoins.
        content.arrival = offRoute ? nil : stop.map { calibratedArrival($0.baselineArrival).addingTimeInterval(deviation) }
        content.meters = offRoute ? nil : stop.flatMap { remainingDistance(to: $0) }
        if let destination = snapshot.stops.last?.baselineArrival {
            content.destinationArrival = calibratedArrival(destination).addingTimeInterval(deviation)
        }
        return content
    }

    private static func activitySpeedKPH(_ observation: RouteMatchingService.Observation?) -> Double? {
        guard let observation,
              observation.signal == .good,
              observation.verdict == .good,
              let speed = observation.fix.speed,
              speed.isFinite, (0...70).contains(speed),
              let accuracy = observation.fix.speedAccuracy,
              accuracy.isFinite, (0...2).contains(accuracy) else { return nil }
        return speed * 3.6
    }

    private static func activityName(_ snapshot: RouteSnapshot, _ index: Int) -> String {
        let names = LocalizedText(snapshot.waypoints[index].name.values.filter {
            !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
        let name = names.resolved(preferring: ["en", "fr", "default"])
            ?? names.values.sorted { $0.key < $1.key }.first?.value
            ?? "Stop"
        return activityLabel(name)
    }

    // Bound all free text in the ActivityKit payload, including multi-byte stop names.
    private static func activityLabel(_ name: String) -> String {
        var end = name.utf8.index(name.utf8.startIndex, offsetBy: 150, limitedBy: name.utf8.endIndex)
            ?? name.utf8.endIndex
        if end != name.endIndex {
            // Back up to a character boundary so an accented name is never cut into invalid UTF-8.
            while String.Index(end, within: name) == nil { end = name.utf8.index(before: end) }
        }
        return String(decoding: name.utf8[..<end], as: UTF8.self)
            .components(separatedBy: .controlCharacters).joined(separator: " ")
    }

    private var processor: DriveLocationProcessor?
    private var driveTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var timeZoneTask: Task<Void, Never>?
    private let sourceFactory: ((Bool, RouteGeometry) -> any LocationServicing)?
    private let acquisitionTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private let waitForWatchdog: @Sendable () async throws -> Void
    private var acquisitionStartedAt: Date?
    private var sessionGeneration = UUID()

    init(acquisitionTimeout: TimeInterval = 20,
         history: DriveHistoryStore? = nil, historyPatternKey: String? = nil,
         playback: (any AnnouncementPlayback)? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         waitForWatchdog: @escaping @Sendable () async throws -> Void = {
             try await Task.sleep(for: .milliseconds(250))
         },
         sourceFactory: ((Bool, RouteGeometry) -> any LocationServicing)? = nil) {
        self.acquisitionTimeout = acquisitionTimeout
        self.history = history
        self.historyPatternKey = historyPatternKey
        scheduler = AnnouncementScheduler(playback: playback ?? AudioPlaybackController())
        self.now = now
        self.waitForWatchdog = waitForWatchdog
        self.sourceFactory = sourceFactory
    }

    var isDriving: Bool {
        switch state {
        case .acquiringGPS, .driving, .signalLost: true
        default: false
        }
    }

    var activeHistoryTripID: UUID? { recordingHistory ? sessionGeneration : nil }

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

    var provisionalProgress: Double? {
        guard latest?.isOffRoute == true,
              signal == .good,
              latest?.signal == .good,
              latest?.verdict == .good,
              let projected = latest?.provisionalChainage,
              projected.isFinite,
              let length = snapshot?.geometry.totalLength,
              length.isFinite, length > 0 else { return nil }
        return min(max(projected, 0), length)
    }

    var nextStop: StopPlan? {
        guard let progress else { return nil }
        return nextStop(after: progress)
    }

    var displayNextStop: StopPlan? {
        let offRoute = latest?.isOffRoute == true
        let position = provisionalProgress ?? progress ?? lastReliableProgress
        if offRoute && position == nil { return nil }
        return nextStop(after: position ?? 0)
    }

    /// The driver can also ask for the next stop from its last confirmed position.
    func nextStop(after progress: Double) -> StopPlan? {
        guard state != .arrived else { return nil }
        return activeStopover ?? snapshot?.stops.first { $0.chainage > progress + 1 }
            ?? (isDriving ? snapshot?.stops.last : nil)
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
                    addDropout: Bool = false) throws {
        try snapshot.validateForDrive()
        if Self.activeSession === self, isDriving { return }
        if let activeSession = Self.activeSession, activeSession !== self {
            activeSession.stopDrive()
        }
        cancelSessionTasks()
        let generation = UUID()
        sessionGeneration = generation
        scheduler.valid = { [weak self] in self?.validAnnouncement($0) == true }
        scheduler.onCompleted = { [weak self] in self?.announcementCompleted($0) }
        Self.activeSession = self
        self.snapshot = snapshot
        let processor = DriveLocationProcessor(geometry: snapshot.geometry)
        self.processor = processor
        latest = nil
        lastReliableObservation = nil
        lastReliableProgress = nil
        arrivedAt = nil
        skippedStopIDs.removeAll()
        scheduleOffset = 0
        hasCalibratedSchedule = false
        activeStopover = nil
        lastStopoverSequence = 0
        nextHistoryVisit = 0
        recordingHistory = false
        if liveGPS, let history {
            do {
                try history.start(id: generation, snapshot: snapshot, routeID: activityRouteID,
                                  patternKey: historyPatternKey, number: announcementContent.number,
                                  name: announcementContent.routeNames.historyDisplayName ?? announcementContent.routeName,
                                  color: activityRouteColor, at: now())
                recordingHistory = true
            } catch {
                Self.storageLog.error("Could not start recording the drive: \(error.localizedDescription, privacy: .public)")
            }
        }
        announcementEngine = AnnouncementEngine()
        scheduler.stop()
        rawFix = nil
        signal = .acquiring
        acceptedCount = 0
        rejectedCount = 0
        destinationTimeZone = nil
        originTimeZone = nil

        let source: any LocationServicing
        if let sourceFactory {
            source = sourceFactory(liveGPS, snapshot.geometry)
        } else if liveGPS {
            var configuration = CoreLocationService.Configuration()
            configuration.requestsBackgroundUpdates = true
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
        if liveGPS, let color = activityRouteColor {
            let attributes = DriveActivityAttributes(sessionID: generation, routeID: activityRouteID ?? snapshot.id,
                routeNumber: Self.activityLabel(announcementContent.number), routeName: Self.activityLabel(announcementContent.routeName),
                destination: Self.activityName(snapshot, snapshot.waypoints.count - 1),
                red: color.red, green: color.green, blue: color.blue)
            LiveActivityManager.shared.start(attributes, initial: activityState(snapshot))
        }
        if liveGPS, let origin = snapshot.waypoints.first?.coordinate, let destination = snapshot.waypoints.last?.coordinate {
            resolveRouteTimeZones(from: origin, to: destination, generation: generation)
        }
        acquisitionStartedAt = liveGPS ? now() : nil
        driveTask = Task { [weak self, now] in
            guard !Task.isCancelled else { return }
            for await fix in source.fixStream() {
                guard let self, !Task.isCancelled else { break }
                let observation = await processor.ingest(fix, liveGPS: liveGPS, now: now())
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.receive(observation, generation: generation)
            }
            guard !Task.isCancelled, let self,
                  self.sessionGeneration == generation else { return }
            self.finishDrive(as: .finished, reason: "location_stream_ended")
        }

        if let authorizationSource = source as? any LocationAuthorizationProviding {
            authorizationTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                for await authorization in authorizationSource.authorizationStream() {
                    guard let self, !Task.isCancelled,
                          self.sessionGeneration == generation else { return }
                    switch authorization {
                    case .denied, .restricted:
                        self.finishDrive(as: .locationPermissionDenied(authorization), reason: "location_denied", generation: generation)
                    case .whenInUse, .always, .notDetermined:
                        break
                    }
                }
            }
        }

        // This watchdog covers initial GPS acquisition and signal gaps during a live drive.
        watchdogTask = Task { [weak self, now, waitForWatchdog] in
            while !Task.isCancelled {
                do {
                    try await waitForWatchdog()
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, self.sessionGeneration == generation,
                      let processor = self.processor else { return }
                let currentTime = now()
                if liveGPS, self.state == .acquiringGPS,
                   let started = self.acquisitionStartedAt,
                   currentTime.timeIntervalSince(started) >= self.acquisitionTimeout {
                    self.finishDrive(as: .locationUnavailable, reason: "location_unavailable", generation: generation)
                    return
                }
                let signal = await processor.tick(liveGPS: liveGPS, replaySpeed: replaySpeed, now: currentTime)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.receive(signal: signal)
            }
        }
    }

    func stopDrive() {
        if state == .arrived {
            scheduler.stop()
            return
        }
        guard state != .idle && state != .finished else { return }
        finishDrive(as: .finished, reason: "manual_end")
    }

    private func cancelSessionTasks() {
        driveTask?.cancel()
        watchdogTask?.cancel()
        authorizationTask?.cancel()
        timeZoneTask?.cancel()
        driveTask = nil
        watchdogTask = nil
        authorizationTask = nil
        timeZoneTask = nil
        acquisitionStartedAt = nil
    }

    private func resolveRouteTimeZones(from origin: GeoCoordinate, to destination: GeoCoordinate, generation: UUID) {
        timeZoneTask = Task { [weak self] in
            let resolver = AddressResolver.driveTimeZones
            async let originLookup = resolver.timeZone(at: origin)
            let destinationZone = await resolver.timeZone(at: destination)
            guard !Task.isCancelled, self?.sessionGeneration == generation else { return }
            self?.destinationTimeZone = destinationZone
            LiveActivityManager.shared.setRouteTimeZones(origin: nil, destination: destinationZone, session: generation)

            let originZone = await originLookup
            guard !Task.isCancelled, self?.sessionGeneration == generation else { return }
            self?.originTimeZone = originZone
            LiveActivityManager.shared.setRouteTimeZones(origin: originZone, destination: destinationZone, session: generation)
        }
    }

    private func finishDrive(as state: State, reason: String, generation: UUID? = nil) {
        if let generation, sessionGeneration != generation { return }
        finishHistory(reason: reason)
        activeStopover = nil
        self.state = state
        let finalActivity = state == .arrived ? snapshot.map(activityState) : nil
        LiveActivityManager.shared.end(sessionGeneration, final: finalActivity)
        if state == .arrived {
            // A fix can jump straight from outside the announcement window to arrival.
            let terminus = snapshot.flatMap { snapshot -> Announcement? in
                guard !announcementsMuted else { return nil }
                return Announcement(sessionID: sessionGeneration, kinds: [.terminus], stop: snapshot.stops.last,
                                    created: now(),
                                    parts: announcementContent.parts(for: [.terminus], snapshot: snapshot, stop: snapshot.stops.last))
            }
            scheduler.finishAtDestination(with: terminus)
        } else {
            scheduler.stop()
        }
        sessionGeneration = UUID()
        announcementRequestGeneration += 1
        quebecLookupTask?.cancel()
        quebecLookupTask = nil
        isInQuebec = nil
        cancelSessionTasks()
        announcementEngine = AnnouncementEngine()
        processor = nil
        if Self.activeSession === self { Self.activeSession = nil }
    }

    private func receive(_ observation: RouteMatchingService.Observation, generation: UUID) {
        guard sessionGeneration == generation else { return }
        rawFix = observation.fix
        let wasOffRoute = latest?.isOffRoute == true
        latest = observation
        signal = observation.signal
        if case .rejected = observation.verdict {
            rejectedCount += 1
        } else {
            acceptedCount += 1
            state = .driving
            acquisitionStartedAt = nil
        }
        if observation.isReliable,
           let match = observation.match, match.progress.isFinite,
           let snapshot {
            let routeLength = snapshot.geometry.totalLength
            let previous = lastReliableProgress
            let firstMatch = !hasCalibratedSchedule
            let reachedDestination = observation.verdict == .good
                && isAtDestination(observation.fix, matchedChainage: match.chainage, in: snapshot)
            let progress = reachedDestination ? routeLength : min(max(match.progress, 0), routeLength)
            updateStopover(in: snapshot, at: progress)
            if wasOffRoute, let previous {
                for stop in snapshot.stops where stop.index > 0 && stop.index < snapshot.waypoints.count - 1
                    && stop.chainage > previous + 1 && stop.chainage < progress - 1 {
                    skippedStopIDs.insert(stop.waypointID)
                }
            }
            if firstMatch,
               let passage = snapshot.plannedArrival(at: progress) {
                // Preserve the original schedule for departures near the origin.
                // Beyond 25 m, start a fresh timetable at the matched position.
                if progress > 25 {
                    scheduleOffset = observation.fix.timestamp.timeIntervalSince(passage)
                }
                hasCalibratedSchedule = true
            }
            lastReliableObservation = observation
            lastReliableProgress = progress
            if reachedDestination {
                arrive(in: snapshot, at: observation.fix.timestamp, generation: generation, firstMatch: firstMatch)
                return
            }
            if recordingHistory {
                recordHistory(in: snapshot, progress: progress, firstMatch: firstMatch,
                              timestamp: observation.fix.timestamp, reachedDestination: false)
            }
        }
        scheduler.revalidate()
        guard let snapshot else { return }
        if activityRouteColor != nil {
            if signal == .good && observation.verdict == .good {
                LiveActivityManager.shared.publish(activityState(snapshot), session: generation)
            } else {
                LiveActivityManager.shared.unavailable(generation, at: now())
            }
        }
        if activeStopover != nil, !observation.isOffRoute {
            announcementEngine.suspend()
            return
        }
        let stop = nextStop
        let remaining = stop.flatMap { remainingTime(to: $0) }
        let fix = observation.fix
        let speed = fix.speedAccuracy.map { (0...2).contains($0) } == true ? fix.speed : nil
        let calls = announcementEngine.evaluate(time: fix.timestamp, offRoute: observation.isOffRoute,
                                                goodFix: observation.verdict == .good && signal == .good,
                                                progress: progress, speed: speed, stop: stop,
                                                snapshot: snapshot, remaining: remaining)
        requestAnnouncement(calls, stop: stop)
    }

    private func announcementCompleted(_ event: Announcement) {
        guard event.kinds.contains(.terminus), let snapshot, let destination = snapshot.stops.last,
              event.stop == destination else { return }
        arrive(in: snapshot, at: now(), generation: event.sessionID)
    }

    private func arrive(in snapshot: RouteSnapshot, at timestamp: Date, generation: UUID, firstMatch: Bool = false) {
        guard isDriving, sessionGeneration == generation else { return }
        let progress = snapshot.geometry.totalLength
        arrivedAt = timestamp
        lastReliableProgress = progress
        if recordingHistory {
            recordHistory(in: snapshot, progress: progress, firstMatch: firstMatch,
                          timestamp: timestamp, reachedDestination: true)
        }
        finishDrive(as: .arrived, reason: "destination_reached", generation: generation)
    }

    private func isAtDestination(_ fix: LocationFix, matchedChainage: Double, in snapshot: RouteSnapshot) -> Bool {
        guard let destination = snapshot.geometry.vertices.last,
              let previousStop = snapshot.stops.dropLast().last else { return false }
        // Keep the arrival radius smaller on short final legs.
        let radius = min(Self.destinationArrivalRadius, (snapshot.geometry.totalLength - previousStop.chainage) / 4)
        return snapshot.geometry.totalLength - matchedChainage <= radius
            && fix.coordinate.distance(to: destination) <= radius
    }

    private func updateStopover(in snapshot: RouteSnapshot, at progress: Double) {
        if let stop = activeStopover, progress > stop.chainage + Self.stopoverDepartureDistance {
            lastStopoverSequence = stop.index
            activeStopover = nil
        }
        guard activeStopover == nil else { return }
        activeStopover = snapshot.stops.first {
            $0.index > lastStopoverSequence && $0.plannedDwell > 0 &&
                progress >= $0.chainage - 1 && progress <= $0.chainage + Self.stopoverDepartureDistance
        }
    }

    private func recordHistory(in snapshot: RouteSnapshot, progress: Double, firstMatch: Bool,
                               timestamp: Date, reachedDestination: Bool) {
        guard let history else { return }
        var visits: [DriveHistoryStore.Visit] = []
        for stop in snapshot.stops.dropFirst(nextHistoryVisit) {
            if stop.index == snapshot.stops.count - 1 && !reachedDestination { break }
            let isStopover = stop.plannedDwell > 0
            let boundary = isStopover ? stop.chainage + Self.stopoverDepartureDistance : stop.chainage - 1
            guard progress >= min(boundary, snapshot.geometry.totalLength) else { break }
            if skippedStopIDs.contains(stop.waypointID) {
                visits.append(.init(stop: stop, outcome: .skipped))
            } else if firstMatch && progress > stop.chainage + 25 {
                visits.append(.init(stop: stop, outcome: .unknown))
            } else {
                visits.append(.init(stop: stop, outcome: .passed, observedAt: timestamp))
            }
        }
        guard firstMatch || !visits.isEmpty else { return }
        do {
            try history.record(id: sessionGeneration, visits: visits, scheduleOffset: scheduleOffset,
                               progress: progress, at: timestamp)
            nextHistoryVisit += visits.count
        } catch {
            Self.storageLog.error("Could not record waypoint progress: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func finishHistory(reason: String) {
        guard recordingHistory, let history else { return }
        recordingHistory = false
        do {
            try history.finish(id: sessionGeneration, reason: reason, at: now())
        } catch {
            Self.storageLog.error("Could not finish the drive record: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func receive(signal: SignalState) {
        self.signal = signal
        if signal != .good && state != .acquiringGPS { LiveActivityManager.shared.unavailable(sessionGeneration, at: now(), lost: signal == .lost) }
        if signal != .good { announcementEngine.suspend(); scheduler.clearPending() }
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
        case .arrived: return "Destination reached."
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
            if let progress {
                lines.append(String(format: "chainage %.0f m • confirmed progress %.0f m • speed %.1f m/s",
                                    match.chainage, progress, match.alongSpeed))
            } else {
                lines.append(String(format: "route progress unavailable • last match at %.0f m",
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

extension RouteSnapshot {
    func remainingTime(to arrival: Date, at progress: Double) -> TimeInterval? {
        guard let passage = plannedArrival(at: progress) else { return nil }
        let remaining = arrival.timeIntervalSince(passage)
        return remaining.isFinite ? max(0, remaining) : nil
    }

    func plannedArrival(at chainage: Double) -> Date? {
        let stops = self.stops
        guard let first = stops.first, let last = stops.last else { return nil }
        if chainage <= first.chainage { return first.baselineArrival }
        if chainage >= last.chainage { return last.baselineArrival }
        guard let upperIndex = stops.firstIndex(where: { $0.chainage >= chainage }), upperIndex > 0 else {
            return nil
        }
        let lower = stops[upperIndex - 1]
        let upper = stops[upperIndex]
        let span = upper.chainage - lower.chainage
        guard span.isFinite, span > 0 else { return nil }
        let fraction = min(max((chainage - lower.chainage) / span, 0), 1)
        let lowerTime = lower.baselineDeparture.timeIntervalSince1970
        let upperTime = upper.baselineArrival.timeIntervalSince1970
        guard lowerTime.isFinite, upperTime.isFinite, upperTime >= lowerTime else { return nil }
        return Date(timeIntervalSince1970: lowerTime + (upperTime - lowerTime) * fraction)
    }
}
