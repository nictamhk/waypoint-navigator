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

    init(geometry: RouteGeometry, restoringProgress: Double? = nil) {
        service = RouteMatchingService(geometry: geometry, restoringProgress: restoringProgress)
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
    private static let shortStopoverArrivalTolerance = 12.0
    private static let shortStopoverDepartureDistance = 50.0
    private static let longStopoverDepartureDistance = 75.0
    private static let layoverArrivalRadius = 50.0
    private static let minimumLayoverDuration: TimeInterval = 5 * 60
    private static let departureWarningLeadTime: TimeInterval = 30
    private static let destinationArrivalRadius = 10.0
    private static let announcementRegionReuseDistance = 50.0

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
    private var plannedStopoverDeparture: Date?
    private var departureWarningRequested = false
    private var stopoverDepartureEvidence = DepartureEvidence()
    private var lastStopoverSequence = 0
    private let history: DriveHistoryStore?
    private let historyPatternKey: String?
    private var recordingHistory = false
    private var nextHistoryVisit = 0
    private var canResumeFromDisk = false
    private var lastCheckpointAt: Date?
    private var lastCheckpoint: DriveResumeCheckpoint?
    private var awaitingRecoveryFix = false
    private var unobservedThrough: Double?

    func calibratedArrival(_ baseline: Date) -> Date {
        baseline.addingTimeInterval(scheduleOffset)
    }

    private(set) var interchange: [UUID: [SavedRoute]] = [:]
    @ObservationIgnored private var activityInterchange: [UUID: [DriveActivityAttributes.ConnectionChip]] = [:]

    func setInterchange(_ connections: [UUID: [SavedRoute]]) {
        interchange = connections
        activityInterchange = connections.mapValues { routes in
            // The compact activity has limited room and a bounded ActivityKit payload.
            var seen = Set<String>()
            return routes.prefix(4).compactMap { route -> DriveActivityAttributes.ConnectionChip? in
                let number = String(Self.activityLabel(route.routeNumber).prefix(16))
                guard seen.insert(number).inserted else { return nil }
                return .init(number: number, red: route.color.red, green: route.color.green, blue: route.color.blue)
            }
        }
        LiveActivityManager.shared.setConnectingRoutes(activityInterchange, session: sessionGeneration)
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
    private let lookupQuebec: @Sendable (GeoCoordinate) async -> Bool?
    private var announcementLocation: GeoCoordinate?
    private var deviceRegion: (coordinate: GeoCoordinate, inQuebec: Bool)?
    private var regionLookup: (coordinate: GeoCoordinate, task: Task<Bool?, Never>)?
    private var lastRegionLookupAt: ContinuousClock.Instant?
    private var arrivalAnnouncementTask: Task<Void, Never>?
    private var announcementRequestGeneration = 0

    var isOffRoute: Bool {
        guard let latest, latest.isOffRoute else { return false }
        guard plannedStopoverDeparture != nil, let stop = activeStopover, let snapshot else { return true }
        if latest.verdict != .good { return false }
        return latest.fix.coordinate.distance(to: snapshot.waypoints[stop.index].coordinate) > Self.layoverArrivalRadius
    }

    var stopoverDeparture: Date? { isOffRoute ? nil : plannedStopoverDeparture }

    func setAnnouncementsMuted(_ muted: Bool) {
        announcementsMuted = muted
        if muted {
            scheduler.clearPending()
            arrivalAnnouncementTask?.cancel()
            arrivalAnnouncementTask = nil
        }
        saveResumeCheckpoint()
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
        if event.kinds.contains(where: \.isStopover) {
            guard let departure = stopoverDeparture, let stop = activeStopover, stop == event.stop else { return false }
            let remaining = departure.timeIntervalSince(now())
            return event.kinds.contains(.departShortly)
                ? remaining > 0 && remaining <= Self.departureWarningLeadTime
                : remaining > Self.departureWarningLeadTime
        }
        if event.kinds == [.detour] {
            return isOffRoute && latest?.verdict == .good && signal == .good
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
            guard let self, self.sessionGeneration == sessionID,
                  self.announcementRequestGeneration == requestGeneration else { return }
            var inQuebec = self.deviceRegion?.inQuebec ?? false
            if let coordinate = self.announcementLocation, self.cachedDeviceRegion(near: coordinate) == nil,
               self.announcementContent.order == .automatic || stop != nil {
                inQuebec = await self.deviceRegionLookup(at: coordinate).value ?? inQuebec
            }
            guard self.sessionGeneration == sessionID,
                  self.announcementRequestGeneration == requestGeneration,
                  self.isDriving, !self.announcementsMuted else { return }
            self.scheduler.submit(self.announcement(sequence, stop: stop, in: snapshot, sessionID: sessionID, inQuebec: inQuebec))
        }
    }

    private func announcement(_ kinds: [AnnouncementKind], stop: StopPlan?, in snapshot: RouteSnapshot,
                              sessionID: UUID, inQuebec: Bool) -> Announcement {
        var sequence = kinds
        if !scheduler.needsWelcome(for: sessionID) {
            sequence.removeAll { $0 == .welcome }
        } else if stop?.index == 1, !sequence.contains(.welcome), sequence.contains(where: \.announcesNextStop) {
            sequence.insert(.welcome, at: 0)
        }
        var content = announcementContent
        content.voices = content.order.voices(inQuebec: inQuebec, custom: content.customLanguages)
        return Announcement(sessionID: sessionID, kinds: sequence, stop: stop, created: now(),
                            parts: content.parts(for: sequence, snapshot: snapshot, stop: stop, inQuebec: inQuebec))
    }

    private func cachedDeviceRegion(near coordinate: GeoCoordinate) -> Bool? {
        guard let deviceRegion,
              deviceRegion.coordinate.distance(to: coordinate) < Self.announcementRegionReuseDistance else { return nil }
        return deviceRegion.inQuebec
    }

    private func deviceRegionLookup(at coordinate: GeoCoordinate) -> Task<Bool?, Never> {
        if let regionLookup, regionLookup.coordinate.distance(to: coordinate) < Self.announcementRegionReuseDistance {
            return regionLookup.task
        }
        regionLookup?.task.cancel()
        let resolver = lookupQuebec
        let generation = sessionGeneration
        let lookup = Task<Bool?, Never> { [weak self] in
            let result = await resolver(coordinate)
            guard !Task.isCancelled else { return nil }
            if let self, self.sessionGeneration == generation, self.regionLookup?.coordinate == coordinate {
                self.regionLookup = nil
                if let result { self.deviceRegion = (coordinate, result) }
            }
            return result
        }
        lastRegionLookupAt = .now
        regionLookup = (coordinate, lookup)
        return lookup
    }

    private func updateAnnouncementLocation(_ coordinate: GeoCoordinate) {
        announcementLocation = coordinate
        guard regionLookup == nil, cachedDeviceRegion(near: coordinate) == nil else { return }
        if let lastRegionLookupAt, lastRegionLookupAt.duration(to: .now) < .seconds(15) { return }
        _ = deviceRegionLookup(at: coordinate)
    }

    private func cancelRegionLookup() {
        regionLookup?.task.cancel()
        regionLookup = nil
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
        let offRoute = isOffRoute
        let position = offRoute ? provisionalProgress : progress
        let stop = displayNextStop
        let status: DriveActivityAttributes.Status
        if state == .arrived { status = .arrived }
        else if stopoverDeparture != nil { status = .stopover }
        else if state == .acquiringGPS { status = .acquiring }
        else if offRoute { status = .offRoute }
        else if progress == nil { status = .uncertain }
        else { status = .onRoute }
        var content = DriveActivityAttributes.ContentState(status: status, updated: now(),
                                                           totalStops: snapshot.stops.count - 1)
        content.destinationTimeZoneIdentifier = destinationTimeZone?.identifier
        content.originTimeZoneIdentifier = originTimeZone?.identifier
        content.stopoverDeparture = stopoverDeparture
        if status == .arrived {
            content.progress = 1
            if let terminus = snapshot.stops.last {
                content.connectingRoutes = activityInterchange[terminus.id]
            }
            return content
        }
        if let stop {
            content.stopID = stop.id
            content.connectingRoutes = activityInterchange[stop.id]
            content.occurrence = stop.index
            var seen = Set<String>()
            let variants = presentationLanguages().compactMap { language -> (name: String, localeIdentifier: String)? in
                let name = Self.activityLabel(displayName(snapshot.waypoints[stop.index], language: language) ?? "Stop")
                guard seen.insert(name).inserted else { return nil }
                return (name, AnnouncementLanguage(rawValue: language)?.voice ?? language)
            }
            content.nextName = variants.first?.name
            let alternatives = variants.dropFirst().map(\.name)
            content.alternateNextNames = alternatives.isEmpty ? nil : alternatives
            if !variants.isEmpty { content.nextNameLocaleIdentifiers = variants.map(\.localeIdentifier) }
        }
        content.speedKPH = Self.activitySpeedKPH(latest)
        guard let position, let latest, latest.verdict == .good,
              let deviation = scheduleDeviation(at: position, observation: latest) else { return content }
        content.progress = position / snapshot.geometry.totalLength
        content.deviation = deviation
        if status != .stopover {
            content.scheduled = stop.map { calibratedArrival($0.baselineArrival) }
            // A projected stop has no trustworthy countdown until route matching rejoins.
            content.arrival = offRoute ? nil : stop.map { calibratedArrival($0.baselineArrival).addingTimeInterval(deviation) }
            content.meters = offRoute ? nil : stop.flatMap { remainingDistance(to: $0) }
        }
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

    func presentationLanguages() -> [String] {
        announcementContent.order.voices(inQuebec: deviceRegion?.inQuebec ?? false, custom: announcementContent.customLanguages)
            .map(AnnouncementLanguage.code(forVoice:))
    }

    func displayName(_ waypoint: Waypoint, language: String? = nil) -> String? {
        announcementContent.displayName(waypoint, language: language ?? presentationLanguages().first ?? "en")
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
         lookupQuebec: @escaping @Sendable (GeoCoordinate) async -> Bool? = {
             await AddressResolver.shared.isInQuebec(at: $0)
         },
         sourceFactory: ((Bool, RouteGeometry) -> any LocationServicing)? = nil) {
        self.acquisitionTimeout = acquisitionTimeout
        self.history = history
        self.historyPatternKey = historyPatternKey
        scheduler = AnnouncementScheduler(playback: playback ?? AudioPlaybackController())
        self.now = now
        self.waitForWatchdog = waitForWatchdog
        self.lookupQuebec = lookupQuebec
        self.sourceFactory = sourceFactory
    }

    var isDriving: Bool {
        switch state {
        case .acquiringGPS, .driving, .signalLost: true
        default: false
        }
    }

    var activeHistoryTripID: UUID? { recordingHistory ? sessionGeneration : nil }
    private(set) var lastHistoryTripID: UUID?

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
        guard isOffRoute,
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
        if let activeStopover, !isOffRoute { return activeStopover }
        guard let progress else { return nil }
        return nextStop(after: progress)
    }

    var displayNextStop: StopPlan? {
        let offRoute = isOffRoute
        let position = provisionalProgress ?? progress ?? lastReliableProgress
        if offRoute && position == nil { return nil }
        return nextStop(after: position ?? 0)
    }

    /// The driver can also ask for the next stop from its last confirmed position.
    func nextStop(after progress: Double) -> StopPlan? {
        guard state != .arrived else { return nil }
        if let activeStopover, !isOffRoute { return activeStopover }
        return snapshot?.stops.first { $0.chainage > progress + 1 }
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
                    addDropout: Bool = false, assignsSpecialNumber: Bool = false, stopIdentities: [UUID: Int64] = [:],
                    resumeContext: DriveResumeContext? = nil, resuming interrupted: InterruptedDrive? = nil) throws {
        try snapshot.validateForDrive()
        if Self.activeSession === self, isDriving { return }
        let generation = interrupted?.id ?? UUID()
        var historyTripID: UUID?
        let startedAt = now()
        if let interrupted, liveGPS, history != nil {
            historyTripID = interrupted.id
        } else if liveGPS, let history {
            do {
                announcementContent.number = try history.start(
                    id: generation, snapshot: snapshot, routeID: activityRouteID, patternKey: historyPatternKey,
                    number: announcementContent.number,
                    name: announcementContent.routeNames.historyDisplayName ?? announcementContent.routeName,
                    color: activityRouteColor, at: startedAt, assignsSpecialNumber: assignsSpecialNumber,
                    stopIdentities: stopIdentities, resumeContext: resumeContext)
                historyTripID = generation
            } catch {
                Self.storageLog.error("Could not start recording the drive: \(error.localizedDescription, privacy: .public)")
                if assignsSpecialNumber { throw error }
            }
        } else if assignsSpecialNumber {
            throw SQLiteDatabase.Failure("Could not assign a temporary route number without a trip Journal.")
        }
        if let activeSession = Self.activeSession, activeSession !== self {
            activeSession.stopDrive()
        }
        cancelSessionTasks()
        cancelRegionLookup()
        announcementLocation = nil
        deviceRegion = nil
        lastRegionLookupAt = nil
        arrivalAnnouncementTask?.cancel()
        arrivalAnnouncementTask = nil
        sessionGeneration = generation
        scheduler.valid = { [weak self] in self?.validAnnouncement($0) == true }
        scheduler.onCompleted = { [weak self] in self?.announcementCompleted($0) }
        Self.activeSession = self
        self.snapshot = snapshot
        let processor = DriveLocationProcessor(geometry: snapshot.geometry, restoringProgress: interrupted?.progress)
        self.processor = processor
        latest = nil
        lastReliableObservation = nil
        lastReliableProgress = interrupted?.progress
        arrivedAt = nil
        skippedStopIDs = interrupted?.checkpoint?.skippedStopIDs ?? []
        scheduleOffset = interrupted?.scheduleOffset ?? 0
        hasCalibratedSchedule = interrupted?.progress != nil
        clearStopover()
        if let stopID = interrupted?.checkpoint?.activeStopoverID,
           let stop = snapshot.stops.first(where: { $0.id == stopID }) {
            activeStopover = stop
            if stop.plannedDwell >= Self.minimumLayoverDuration {
                plannedStopoverDeparture = calibratedArrival(stop.baselineDeparture)
            }
            departureWarningRequested = interrupted?.checkpoint?.departureWarningRequested ?? false
        }
        lastStopoverSequence = interrupted?.checkpoint?.lastStopoverSequence ?? 0
        nextHistoryVisit = interrupted?.nextHistoryVisit ?? 0
        lastHistoryTripID = historyTripID
        recordingHistory = historyTripID != nil
        canResumeFromDisk = recordingHistory && (resumeContext != nil || interrupted != nil)
        lastCheckpointAt = startedAt
        lastCheckpoint = interrupted?.checkpoint
        awaitingRecoveryFix = interrupted?.progress != nil
        unobservedThrough = interrupted?.checkpoint?.unobservedThrough
        announcementEngine = AnnouncementEngine(resuming: interrupted?.checkpoint?.announcements)
        if let interrupted { announcementsMuted = interrupted.checkpoint?.announcementsMuted ?? false }
        scheduler.stop()
        if interrupted?.checkpoint?.welcomeStarted == true { scheduler.restoreWelcome(for: generation) }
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
        if interrupted != nil { saveResumeCheckpoint() }
        if liveGPS, let color = activityRouteColor {
            let attributes = DriveActivityAttributes(sessionID: generation, routeID: activityRouteID ?? snapshot.id,
                routeNumber: Self.activityLabel(announcementContent.number), routeName: Self.activityLabel(announcementContent.routeName),
                destination: Self.activityLabel(displayName(snapshot.waypoints[snapshot.waypoints.count - 1]) ?? "Destination"),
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
                self.announceStopoverDepartureIfNeeded(at: currentTime)
                if self.lastCheckpointAt.map({ currentTime.timeIntervalSince($0) >= 60 }) == true {
                    self.saveResumeCheckpoint()
                }
            }
        }
    }

    func stopDrive() {
        if state == .arrived {
            arrivalAnnouncementTask?.cancel()
            arrivalAnnouncementTask = nil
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
            let resolver = AddressResolver.shared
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
        let endedSessionID = sessionGeneration
        finishHistory(reason: reason)
        clearStopover()
        self.state = state
        let finalActivity = state == .arrived ? snapshot.map(activityState) : nil
        LiveActivityManager.shared.end(endedSessionID, final: finalActivity)
        sessionGeneration = UUID()
        announcementRequestGeneration += 1
        if state == .arrived, let snapshot {
            finishAnnouncementsAtDestination(in: snapshot, endedSessionID: endedSessionID)
        } else {
            scheduler.stop()
        }
        cancelRegionLookup()
        cancelSessionTasks()
        announcementEngine = AnnouncementEngine()
        processor = nil
        if Self.activeSession === self { Self.activeSession = nil }
    }

    private func finishAnnouncementsAtDestination(in snapshot: RouteSnapshot, endedSessionID: UUID) {
        guard !announcementsMuted, scheduler.needsTerminus(for: endedSessionID), let stop = snapshot.stops.last else {
            scheduler.finishAtDestination(with: nil)
            return
        }
        let lastKnownRegion = deviceRegion?.inQuebec ?? false
        guard let coordinate = announcementLocation, cachedDeviceRegion(near: coordinate) == nil else {
            let event = announcement([.terminus], stop: stop, in: snapshot, sessionID: endedSessionID, inQuebec: lastKnownRegion)
            scheduler.finishAtDestination(with: event)
            return
        }

        // The final announcement can finish the device lookup after the drive ends.
        scheduler.finishAtDestination(with: nil)
        let lookup = deviceRegionLookup(at: coordinate)
        regionLookup = nil
        let generation = sessionGeneration
        arrivalAnnouncementTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await lookup.value
            } onCancel: {
                lookup.cancel()
            }
            guard let self, !Task.isCancelled, self.sessionGeneration == generation, !self.announcementsMuted else { return }
            self.arrivalAnnouncementTask = nil
            if let result { self.deviceRegion = (coordinate, result) }
            let event = self.announcement([.terminus], stop: stop, in: snapshot, sessionID: endedSessionID,
                                          inQuebec: result ?? lastKnownRegion)
            self.scheduler.finishAtDestination(with: event)
        }
    }

    private func receive(_ observation: RouteMatchingService.Observation, generation: UUID) {
        guard sessionGeneration == generation, let snapshot else { return }
        rawFix = observation.fix
        let wasOffRoute = isOffRoute
        let previousStopover = activeStopover
        let previousProgress = lastReliableProgress
        let firstMatch = !hasCalibratedSchedule
        latest = observation
        signal = observation.signal
        if observation.verdict == .good, signal == .good { updateAnnouncementLocation(observation.fix.coordinate) }
        if case .rejected = observation.verdict {
            rejectedCount += 1
        } else {
            acceptedCount += 1
            state = .driving
            acquisitionStartedAt = nil
        }
        var confirmedProgress: Double?
        if observation.isReliable, let match = observation.match, match.progress.isFinite {
            let routeLength = snapshot.geometry.totalLength
            let reachedDestination = observation.verdict == .good
                && isAtDestination(observation.fix, matchedChainage: match.chainage, in: snapshot)
            let progress = reachedDestination ? routeLength : min(max(match.progress, 0), routeLength)
            if awaitingRecoveryFix {
                unobservedThrough = max(unobservedThrough ?? 0, progress)
                awaitingRecoveryFix = false
            }
            if firstMatch, let passage = snapshot.plannedArrival(at: progress) {
                // Preserve the original schedule for departures near the origin.
                // Beyond 25 m, start a fresh timetable at the matched position.
                if progress > 25 {
                    scheduleOffset = observation.fix.timestamp.timeIntervalSince(passage)
                }
                hasCalibratedSchedule = true
            }
            lastReliableObservation = observation
            lastReliableProgress = progress
            confirmedProgress = progress
            if reachedDestination {
                markSkippedStops(in: snapshot, from: wasOffRoute ? previousProgress : nil,
                                 to: progress, excluding: previousStopover)
                arrive(in: snapshot, at: observation.fix.timestamp, generation: generation, firstMatch: firstMatch)
                return
            }
        }

        updateStopover(in: snapshot, observation: observation, confirmedProgress: confirmedProgress)
        defer {
            if let progress = confirmedProgress, recordingHistory {
                recordHistory(in: snapshot, progress: progress, firstMatch: firstMatch,
                              timestamp: observation.fix.timestamp, reachedDestination: false)
            } else if canResumeFromDisk, resumeCheckpoint != lastCheckpoint {
                saveResumeCheckpoint()
            }
        }
        if let progress = confirmedProgress {
            markSkippedStops(in: snapshot, from: wasOffRoute ? previousProgress : nil,
                             to: progress, excluding: previousStopover)
        }
        scheduler.revalidate()
        if activityRouteColor != nil {
            if stopoverDeparture != nil || (signal == .good && observation.verdict == .good) {
                LiveActivityManager.shared.publish(activityState(snapshot), session: generation)
            } else {
                LiveActivityManager.shared.unavailable(generation, at: now())
            }
        }
        if activeStopover != nil, !isOffRoute {
            announcementEngine.suspend()
            return
        }
        let stop = nextStop
        let remaining = stop.flatMap { remainingTime(to: $0) }
        let fix = observation.fix
        let calls = announcementEngine.evaluate(time: fix.timestamp, offRoute: isOffRoute,
                                                goodFix: observation.verdict == .good && signal == .good,
                                                progress: progress, speed: Self.verifiedSpeed(fix), stop: stop,
                                                snapshot: snapshot, remaining: remaining)
        requestAnnouncement(calls, stop: stop)
    }

    private func markSkippedStops(in snapshot: RouteSnapshot, from previous: Double?, to progress: Double,
                                  excluding previousStopover: StopPlan?) {
        guard let previous else { return }
        for stop in snapshot.stops.dropFirst().dropLast()
            where stop.chainage > previous + 1 && stop.chainage < progress - 1
                && stop.id != activeStopover?.id && stop.id != previousStopover?.id {
            skippedStopIDs.insert(stop.id)
        }
    }

    private static func verifiedSpeed(_ fix: LocationFix) -> Double? {
        fix.speedAccuracy.map { (0...2).contains($0) } == true ? fix.speed : nil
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

    private func updateStopover(in snapshot: RouteSnapshot, observation: RouteMatchingService.Observation,
                                confirmedProgress: Double?) {
        let fix = observation.fix
        if let stop = activeStopover {
            let departed: Bool
            if plannedStopoverDeparture == nil {
                departed = confirmedProgress.map { $0 > stop.chainage + Self.shortStopoverDepartureDistance } == true
            } else if observation.verdict == .good, observation.isReliable, let match = observation.match {
                departed = stopoverDepartureEvidence.observe(time: fix.timestamp, progress: match.chainage - stop.chainage,
                                                              speed: Self.verifiedSpeed(fix),
                                                              minimumDistance: Self.longStopoverDepartureDistance)
            } else {
                stopoverDepartureEvidence = DepartureEvidence()
                departed = false
            }
            guard departed else { return }
            lastStopoverSequence = stop.index
            clearStopover()
        }

        let along = observation.match?.chainage ?? observation.provisionalChainage ?? lastReliableProgress
        guard let stop = snapshot.stops.dropFirst().dropLast().first(where: { stop in
            guard stop.index > lastStopoverSequence, stop.plannedDwell > 0 else { return false }
            if stop.plannedDwell < Self.minimumLayoverDuration {
                return confirmedProgress.map {
                    $0 >= stop.chainage - 1 && $0 <= stop.chainage + Self.shortStopoverArrivalTolerance
                } == true
            }
            guard hasCalibratedSchedule, observation.verdict == .good, observation.signal == .good, let along else { return false }
            if let lastReliableProgress, lastReliableProgress > stop.chainage + Self.layoverArrivalRadius { return false }
            let distance = fix.coordinate.distance(to: snapshot.waypoints[stop.index].coordinate)
            guard distance <= Self.layoverArrivalRadius, abs(along - stop.chainage) <= Self.layoverArrivalRadius else {
                return false
            }
            // The wider arrival window is for a vehicle slowing or stopped near the waypoint.
            // A moving vehicle still has to reach the actual stop area.
            let isSlow = Self.verifiedSpeed(fix).map { $0 <= DepartureEvidence.minimumSpeed } == true
            return isSlow || (abs(along - stop.chainage) <= 12 && distance <= 35)
        }) else { return }

        activeStopover = stop
        if stop.plannedDwell >= Self.minimumLayoverDuration {
            let departure = calibratedArrival(stop.baselineDeparture)
            plannedStopoverDeparture = departure
            let remaining = departure.timeIntervalSince(fix.timestamp)
            scheduler.clearPending()
            if remaining >= Self.minimumLayoverDuration, let minutes = Int(exactly: (remaining / 60).rounded()) {
                requestAnnouncement([.layover(minutes: minutes)], stop: stop)
            }
        }
    }

    private func clearStopover() {
        activeStopover = nil
        plannedStopoverDeparture = nil
        departureWarningRequested = false
        stopoverDepartureEvidence = DepartureEvidence()
    }

    private func announceStopoverDepartureIfNeeded(at time: Date) {
        guard !departureWarningRequested, let stop = activeStopover, let departure = stopoverDeparture else { return }
        let remaining = departure.timeIntervalSince(time)
        guard remaining > 0, remaining <= Self.departureWarningLeadTime else { return }
        departureWarningRequested = true
        requestAnnouncement([.departShortly], stop: stop)
    }

    private func recordHistory(in snapshot: RouteSnapshot, progress: Double, firstMatch: Bool,
                               timestamp: Date, reachedDestination: Bool) {
        guard let history else { return }
        var visits: [DriveHistoryStore.Visit] = []
        for stop in snapshot.stops.dropFirst(nextHistoryVisit) {
            if !reachedDestination, stop.index == snapshot.stops.count - 1 || stop.id == activeStopover?.id { break }
            let boundary: Double
            if stop.plannedDwell >= Self.minimumLayoverDuration {
                let distance = stop.index == lastStopoverSequence ? Self.longStopoverDepartureDistance : Self.layoverArrivalRadius
                boundary = stop.chainage + distance
            } else if stop.plannedDwell > 0 {
                let distance = stop.index == lastStopoverSequence ? Self.shortStopoverDepartureDistance : Self.shortStopoverArrivalTolerance
                boundary = stop.chainage + distance
            } else {
                boundary = stop.chainage - 1
            }
            guard progress >= min(boundary, snapshot.geometry.totalLength) else { break }
            if skippedStopIDs.contains(stop.waypointID) {
                visits.append(.init(stop: stop, outcome: .skipped))
            } else if (firstMatch ? progress : unobservedThrough ?? 0) > stop.chainage + 25 {
                visits.append(.init(stop: stop, outcome: .unknown))
            } else {
                visits.append(.init(stop: stop, outcome: .passed, observedAt: timestamp))
            }
        }
        let savedAt = now()
        let checkpoint = canResumeFromDisk ? resumeCheckpoint : nil
        let checkpointDue = checkpoint != nil && (checkpoint != lastCheckpoint
            || lastCheckpointAt.map { savedAt.timeIntervalSince($0) >= 5 } != false)
        guard firstMatch || !visits.isEmpty || checkpointDue || reachedDestination else { return }
        do {
            try history.record(id: sessionGeneration, visits: visits, scheduleOffset: scheduleOffset,
                               progress: progress, at: timestamp, checkpoint: checkpoint, savedAt: savedAt,
                               arrivedAt: reachedDestination ? savedAt : nil)
            nextHistoryVisit += visits.count
            if let checkpoint {
                lastCheckpoint = checkpoint
                lastCheckpointAt = savedAt
            }
            if reachedDestination { recordingHistory = false }
        } catch {
            Self.storageLog.error("Could not record waypoint progress: \(error.localizedDescription, privacy: .public)")
        }
    }

    private var resumeCheckpoint: DriveResumeCheckpoint {
        DriveResumeCheckpoint(activeStopoverID: activeStopover?.id, lastStopoverSequence: lastStopoverSequence,
            departureWarningRequested: departureWarningRequested, skippedStopIDs: skippedStopIDs,
            announcementsMuted: announcementsMuted, welcomeStarted: !scheduler.needsWelcome(for: sessionGeneration),
            announcements: announcementEngine.resumeState,
            unobservedThrough: unobservedThrough)
    }

    func saveResumeCheckpoint() {
        guard isDriving, canResumeFromDisk, recordingHistory, let history else { return }
        let checkpoint = resumeCheckpoint
        let savedAt = now()
        do {
            if let progress = lastReliableProgress, let timestamp = lastReliableObservation?.fix.timestamp {
                try history.record(id: sessionGeneration, visits: [], scheduleOffset: scheduleOffset,
                                   progress: progress, at: timestamp, checkpoint: checkpoint, savedAt: savedAt)
            } else {
                try history.checkpoint(id: sessionGeneration, state: checkpoint, at: savedAt)
            }
            lastCheckpoint = checkpoint
            lastCheckpointAt = savedAt
        } catch {
            Self.storageLog.error("Could not save drive recovery: \(error.localizedDescription, privacy: .public)")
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
        if signal != .good {
            announcementEngine.suspend()
            stopoverDepartureEvidence = DepartureEvidence()
            if stopoverDeparture == nil {
                scheduler.clearPending()
                if state != .acquiringGPS { LiveActivityManager.shared.unavailable(sessionGeneration, at: now(), lost: signal == .lost) }
            }
        }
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
                let name = snapshot.flatMap { displayName($0.waypoints[nextStop.index]) } ?? "stop"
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
