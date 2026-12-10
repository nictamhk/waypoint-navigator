import MapKit
import NavigationCore
import SwiftUI
import UIKit

/// Production driving screen. Route matching and GPS lifecycle are owned by DriveSessionModel.
struct DriverView: View {
    let snapshot: RouteSnapshot
    let routeNumber: String
    let routeName: String
    let routeColor: Color
    let navigation: AppNavigation
    let onHome: () -> Void
    let onEnd: () -> Void
    private let routeCoordinates: [CLLocationCoordinate2D]

    @Environment(\.openURL) private var openURL
    @State private var session: DriveSessionModel
    @State private var screenAwakeID = UUID()
    @State private var showsPassengers = false
    @State private var passengerFrench = false
    @AppStorage(DrivePreferences.driverKey) private var storedDriverName = DrivePreferences.defaultDriver
    @State private var cameraPosition: MapCameraPosition
    @State private var stationaryCameraTask: Task<Void, Never>?
    @State private var stationarySince: Date?
    @State private var lastCameraProgress: Double?
    @State private var lastCameraUpdate = Date.distantPast

    private var driverName: String {
        let trimmed = storedDriverName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? DrivePreferences.defaultDriver : trimmed
    }

    init(snapshot: RouteSnapshot, session: DriveSessionModel,
         routeNumber: String, routeName: String, routeColor: Color,
         navigation: AppNavigation, onHome: @escaping () -> Void, onEnd: @escaping () -> Void) {
        self.snapshot = snapshot
        self.routeNumber = routeNumber
        self.routeName = routeName
        self.routeColor = routeColor
        self.navigation = navigation
        self.onHome = onHome
        self.onEnd = onEnd
        routeCoordinates = snapshot.geometry.vertices.map(\.clCoordinate)
        _session = State(initialValue: session)
        _cameraPosition = State(initialValue: Self.routeCamera(for: snapshot.geometry.vertices))
    }

    /// A match is suitable for navigation figures only while its underlying observation remains reliable.
    private var reliableProgress: Double? { session.progress }
    private var hasArrived: Bool { session.state == .arrived }
    private var badgeColor: Color { hasArrived ? .gray : routeColor }
    private var offRoute: Bool { session.isDriving && session.latest?.isOffRoute == true }
    private var provisionalProgress: Double? {
        guard offRoute else { return nil }
        return session.provisionalProgress
    }
    private var progressForNextStop: Double? {
        provisionalProgress ?? reliableProgress ?? session.lastReliableProgress
    }
    private var metricProgress: Double? {
        provisionalProgress ?? reliableProgress ?? session.lastReliableProgress
    }
    private var metricObservation: RouteMatchingService.Observation? {
        if provisionalProgress != nil { return session.latest }
        return reliableProgress == nil ? session.lastReliableObservation : session.latest
    }
    private var speedObservation: RouteMatchingService.Observation? {
        guard session.signal == .good,
              let latest = session.latest,
              latest.signal == .good,
              latest.verdict == .good else { return metricObservation }
        return latest
    }

    private var reliableMatch: RouteMatch? {
        guard reliableProgress != nil else { return nil }
        return session.latest?.match
    }

    private var displayedMatch: RouteMatch? {
        guard !offRoute, session.state == .driving, session.signal != .lost else { return nil }
        return session.latest?.match
    }

    private var gpsPositionIsCurrent: Bool {
        session.state == .driving && session.signal == .good && session.latest?.verdict == .good
    }

    private var nextTarget: (name: String, chainage: Double, baselineArrival: Date)? {
        guard let stop = session.displayNextStop else { return nil }
        let waypoint = snapshot.waypoints[stop.index]
        let fallback = waypoint.source == .destination ? "Destination" : "Stop"
        let name = waypoint.name.resolved(preferring: ["en"]) ?? fallback
        return (name, stop.chainage, stop.baselineArrival)
    }

    private var nextTargetDistance: Double? {
        guard (!offRoute || provisionalProgress != nil), nextTarget != nil else { return nil }
        guard let progress = progressForNextStop, let target = nextTarget else { return nil }
        return max(target.chainage - progress, 0)
    }

    private var nextTargetTimeRemaining: TimeInterval? {
        guard !offRoute, let progress = metricProgress, let target = nextTarget else { return nil }
        return snapshot.remainingTime(to: target.baselineArrival, at: progress)
    }

    private var nextTargetDistanceDescription: String {
        if reliableProgress != nil { return "along route" }
        if session.lastReliableProgress != nil { return "from last confirmed position" }
        return "unavailable until GPS confirms route position"
    }

    private var speedText: String {
        guard let observation = speedObservation,
              observation.signal == .good,
              case .good = observation.verdict,
              let speed = observation.fix.speed,
              speed.isFinite, (0...70).contains(speed),
              let accuracy = observation.fix.speedAccuracy,
              accuracy.isFinite, (0...2).contains(accuracy) else {
            return "—"
        }
        return String(format: "%.0f km/h", speed * 3.6)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsPassengers {
                PassengerPanel(snapshot: snapshot, session: session, progress: metricProgress,
                               deviation: scheduleDeviation,
                               referenceTime: metricObservation?.fix.timestamp,
                               isFrench: passengerFrench,
                               isOffRoute: offRoute,
                               hasProvisionalNextStop: provisionalProgress != nil)
            } else {
                if hasArrived {
                    Label("Destination reached", systemImage: "flag.checkered")
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else {
                    nextStopPanel
                }
                routeMap
                    .frame(maxHeight: .infinity)
                    .frame(minHeight: 96)
                    .layoutPriority(-1)
                navigationMetricsPanel
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                RouteGenerationBanner(navigation: navigation)
                if !showsPassengers && !hasArrived { gpsStatusFooter }
                Button {
                    showsPassengers.toggle()
                } label: {
                    Text(showsPassengers && passengerFrench
                         ? "Votre conducteur est \(driverName)"
                         : "Driver \(driverName) is serving you")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 42)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .trailing) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.caption).padding(.trailing, 16)
                        }
                        .background(badgeColor.opacity(0.10))
                }
                .accessibilityLabel(showsPassengers ? "Switch to Driver’s View" : "Switch to Passenger’s View")
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .onChange(of: session.rawFix?.timestamp) { _, _ in updateCameraForLatestFix() }
        .onChange(of: hasArrived) { _, arrived in
            if arrived { stationaryCameraTask?.cancel() }
        }
        .task(id: showsPassengers) {
            passengerFrench = false
            guard showsPassengers else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                passengerFrench.toggle()
            }
        }
        .onAppear { ScreenAwake.acquire(screenAwakeID) }
        .onDisappear {
            ScreenAwake.release(screenAwakeID)
            stationaryCameraTask?.cancel()
        }
        .interactiveDismissDisabled()
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(showsPassengers && !hasArrived
                     ? (passengerFrench ? "Bienvenue à bord" : "Welcome aboard")
                     : (showsPassengers ? "Passenger’s View" : "Driver’s View"))
                    .font(.title2.weight(.bold))
                Text(hasArrived ? "Drive completed" : showsPassengers
                     ? (passengerFrench ? "Circuit" : "On Route")
                     : (offRoute ? "Off route" : (reliableProgress == nil ? stateTitle : "On route")))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(!showsPassengers && offRoute ? Color.orange : Color.secondary)
                HStack(spacing: 8) {
                    Text(hasArrived ? "NA" : routeNumber)
                        .font(.system(size: 30, weight: .heavy, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 58, minHeight: 50)
                        .padding(.horizontal, 4)
                        .background(badgeColor, in: RoundedRectangle(cornerRadius: 5))
                    Text(hasArrived ? "Out of Service" : routeName)
                        .font(showsPassengers ? .title2.weight(.bold) : .title3.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer()
            if !showsPassengers || hasArrived {
                VStack(alignment: .trailing, spacing: 5) {
                    Button("Home", systemImage: "house", action: onHome)
                        .font(.caption)
                        .accessibilityHint(hasArrived ? "Return to the Home tab" : "Keep the current drive running")
                    if !hasArrived {
                        Button(action: onEnd) {
                            Label("End Drive", systemImage: "stop.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var nextStopHeading: String {
        if session.activeStopover != nil && !offRoute { return "PLANNED STOPOVER" }
        guard offRoute else { return "NEXT STOP" }
        if provisionalProgress != nil { return "NEXT IF REJOINING HERE" }
        return session.lastReliableProgress == nil ? "NEXT STOP" : "LAST CONFIRMED NEXT STOP"
    }

    private var nextStopPanel: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(nextStopHeading).font(.caption.bold())
                Button { session.setAnnouncementsMuted(!session.announcementsMuted) } label: {
                    Image(systemName: session.announcementsMuted ? "speaker.slash" : "speaker.wave.2")
                }
                .accessibilityLabel(session.announcementsMuted ? "Unmute announcements" : "Mute announcements")
                Spacer()
                Button { session.repeatNextStop() } label: { Image(systemName: "repeat") }
                    .disabled(session.nextStop == nil || session.announcementsMuted)
                    .accessibilityLabel("Repeat next stop")
                ForEach(session.announcementContent.presets.indices, id: \.self) { i in
                    Button { session.playPreset(i) } label: { Text("\(i + 1)").padding(4) }
                        .accessibilityLabel(session.announcementContent.presets[i])
                        .disabled(session.announcementsMuted)
                }
            }
            .buttonStyle(.bordered)
            Text(nextTarget?.name ?? noMatchTargetText)
                .font(.system(size: 30, weight: .bold))
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .fixedSize(horizontal: false, vertical: true)
            if let stopover = session.activeStopover, !offRoute {
                let resumeTime = session.calibratedArrival(stopover.baselineDeparture)
                Text("Planned departure · \(resumeTime.formatted(date: .omitted, time: .shortened))")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if let nextTargetDistance {
                Text("\(formattedDistance(nextTargetDistance)) | \(formattedMinutes(nextTargetTimeRemaining))")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Text("— | —")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var routeMap: some View {
        Map(position: $cameraPosition) {
            MapPolyline(coordinates: routeCoordinates)
                .stroke(.blue, lineWidth: 6)

            ForEach(Array(snapshot.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                let skipped = session.skippedStopIDs.contains(waypoint.id)
                let name = waypoint.name.resolved(preferring: ["en"]) ?? "Stop \(index + 1)"
                Marker(skipped ? "\(name) · Skipped" : name,
                       coordinate: waypoint.coordinate.clCoordinate)
                    .tint(skipped ? .gray : (index == 0 ? .green : (index == snapshot.waypoints.count - 1 ? .red : .orange)))
            }

            if let fix = session.rawFix {
                Annotation(gpsPositionIsCurrent ? "GPS position" : "Last GPS fix",
                           coordinate: fix.coordinate.clCoordinate) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(gpsPositionIsCurrent ? .blue : .gray)
                        .padding(7)
                        .background(.white, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .shadow(radius: 3)
                }
            }

            if let match = displayedMatch {
                Annotation(reliableMatch == nil ? "Unreliable route match" : "Matched route position",
                           coordinate: match.snapped.clCoordinate) {
                    Circle()
                        .fill(reliableMatch == nil ? .orange : .green)
                        .frame(width: 13, height: 13)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .shadow(radius: 3)
                }
            }
        }
        .mapControls {
            MapCompass()
            MapScaleView()
        }
        .overlay(alignment: .topTrailing) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    cameraPosition = Self.routeCamera(for: snapshot.geometry.vertices)
                }
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.body.weight(.semibold))
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel("Show full route")
            .padding(12)
        }
    }

    private var navigationMetricsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let progress = metricProgress {
                    ProgressView(value: progress / max(snapshot.geometry.totalLength, 1))
                        .tint(.blue)
                } else {
                    Capsule()
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 4)
                }
                Text(progressText)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .frame(minWidth: 48, alignment: .trailing)
            }

            HStack(spacing: 8) {
                metricBox(title: "TO DESTINATION", value: remainingDestinationText)
                metricBox(title: hasArrived ? "LAST SPEED" : "CURRENT SPEED", value: speedText)
                if let arrivedAt = session.arrivedAt {
                    metricBox(title: "ARRIVED AT", value: DestinationETATime.format(arrivedAt, in: session.destinationTimeZone))
                } else {
                    metricBox(title: "EST. DESTINATION ETA", value: plannedETA)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("ACCUMULATED DELAY")
                    .font(.caption.weight(.bold))
                Text(scheduleDeviationText)
                    .font(.largeTitle.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .foregroundStyle(delayForeground)
            .background(delayBackground, in: RoundedRectangle(cornerRadius: 16))

            // Keep this slot in the layout even while GPS is healthy so the metrics never shift.
            Text(metricsFootnote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(height: 12, alignment: .leading)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var gpsStatusFooter: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text("GPS STATUS · \(stateTitle) · \(session.signal.rawValue.capitalized)")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            Spacer(minLength: 4)
            if case .locationPermissionDenied = session.state {
                Button("Settings") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    openURL(url)
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.bordered)
            } else if session.state == .locationUnavailable || session.state == .finished {
                Button("Retry") { try? session.startDrive(snapshot: snapshot, liveGPS: true) }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(height: 52, alignment: .center)
    }

    private func metricBox(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, minHeight: 66, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var stateTitle: String {
        switch session.state {
        case .idle: "Ready to drive"
        case .acquiringGPS: "Acquiring GPS"
        case .driving: "Driving"
        case .locationPermissionDenied: "Location permission needed"
        case .locationUnavailable: "Location unavailable"
        case .signalLost: "GPS signal lost"
        case .arrived: "Destination reached"
        case .finished: "Drive ended"
        }
    }

    private var statusMessage: String {
        switch session.state {
        case .idle: "Start a drive to begin route guidance."
        case .acquiringGPS: "Searching for a GPS location. Navigation distances will appear when a reliable route match is available."
        case .locationPermissionDenied(.restricted):
            "Location access is restricted on this device. Check Screen Time or device management settings."
        case .locationPermissionDenied:
            "Allow location access while using the app in Settings to follow this route."
        case .locationUnavailable:
            "No GPS fix arrived in time. Move to an open area and try again."
        case .signalLost:
            "GPS signal lost. Next stop uses the last confirmed route position; live progress is paused."
        case .finished: "This drive has ended."
        case .arrived: "This drive is complete."
        case .driving where session.signal != .good:
            "GPS signal is weak. Next stop uses the last confirmed position; live progress is paused."
        case .driving where offRoute:
            "Off route. Stop progression is paused until a rejoin is confirmed."
        case .driving where reliableProgress == nil:
            "Waiting for a reliable match to the planned route."
        case .driving:
            "Following the planned route."
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .driving where session.signal == .good: .green
        case .arrived: .green
        case .signalLost, .locationUnavailable, .locationPermissionDenied: .orange
        case .finished: .secondary
        case .idle, .acquiringGPS, .driving: .blue
        }
    }

    private var noMatchTargetText: String {
        if provisionalProgress != nil { return "No stop ahead of projected position" }
        if let progress = progressForNextStop,
           snapshot.geometry.totalLength - progress <= 1 {
            return reliableProgress == nil ? "Destination (last confirmed)" : "Destination reached"
        }
        return reliableProgress == nil ? "Waiting for reliable location" : "Destination reached"
    }

    private var remainingDestinationText: String {
        guard let progress = metricProgress,
              snapshot.geometry.totalLength.isFinite else { return "—" }
        let value = formattedDistance(max(snapshot.geometry.totalLength - progress, 0))
        return provisionalProgress == nil ? value : "~\(value)"
    }

    private var progressText: String {
        guard let progress = metricProgress, snapshot.geometry.totalLength > 0 else { return "—" }
        let value = "\(Int((progress / snapshot.geometry.totalLength * 100).rounded()))%"
        return provisionalProgress == nil ? value : "~\(value)"
    }

    private var plannedETA: String {
        let baseline = session.calibratedArrival(snapshot.stops.last?.baselineArrival ?? snapshot.plannedDeparture)
        let projected = scheduleDeviation.map { baseline.addingTimeInterval($0) } ?? baseline
        let value = projected.formatted(date: .omitted, time: .shortened)
        return provisionalProgress == nil ? value : "~\(value)"
    }

    /// Deviation from the session timetable at the current matched chainage.
    /// Planned passage time is interpolated between the surrounding stop chainages.
    private var scheduleDeviation: TimeInterval? {
        guard let progress = metricProgress,
              let observation = metricObservation,
              (!offRoute || provisionalProgress != nil),
              observation.isReliable || provisionalProgress != nil else { return nil }
        return session.scheduleDeviation(at: progress, observation: observation)
    }

    private var metricsFootnote: String {
        if hasArrived { return "Final trip metrics" }
        if provisionalProgress != nil { return "Metrics projected from nearest route point" }
        if reliableProgress == nil && metricProgress != nil {
            return "Metrics held at last confirmed status"
        }
        return " "
    }

    private var scheduleDeviationText: String {
        guard let deviation = scheduleDeviation, deviation.isFinite else { return "—" }
        guard abs(deviation) >= 30 else { return "On time" }
        let minutes = Int((abs(deviation) / 60).rounded())
        return deviation > 0 ? "Delay +\(minutes) min" : "Early -\(minutes) min"
    }

    private var delayBackground: Color {
        guard let deviation = scheduleDeviation, deviation.isFinite else {
            return Color.secondary.opacity(0.15)
        }
        if abs(deviation) < 30 {
            return Color(red: 0.83, green: 0.95, blue: 0.84)
        }
        let minutes = abs(deviation) / 60
        let intensity = sqrt(min(max(minutes / 15, 0), 1))
        if deviation > 0 {
            return Self.interpolate(from: Color(red: 1, green: 0.93, blue: 0.93),
                                    to: Color(red: 0.58, green: 0.08, blue: 0.08),
                                    fraction: intensity)
        }
        return Self.interpolate(from: Color(red: 0.92, green: 0.96, blue: 1),
                                to: Color(red: 0.06, green: 0.28, blue: 0.64),
                                fraction: intensity)
    }

    private var delayForeground: Color {
        guard let deviation = scheduleDeviation else { return .primary }
        if abs(deviation) < 30 {
            return Color(red: 0.02, green: 0.38, blue: 0.12)
        }
        return Self.tintedForeground(for: delayBackground, delayed: deviation > 0)
    }

    private func formattedDistance(_ meters: Double) -> String {
        guard meters.isFinite else { return "—" }
        if meters > 1_000 { return String(format: "%.1f km", meters / 1_000) }
        return "\(Int(meters.rounded())) m"
    }

    private func formattedMinutes(_ interval: TimeInterval?) -> String {
        guard let interval, interval.isFinite else { return "—" }
        return "\(Int((interval / 60).rounded())) min"
    }

    private func updateCameraForLatestFix() {
        guard session.isDriving else { return }
        if offRoute {
            stationaryCameraTask?.cancel()
            stationarySince = nil
            if let fix = session.rawFix, session.signal == .good,
               Date().timeIntervalSince(lastCameraUpdate) >= 3 {
                var points = [fix.coordinate.clCoordinate]
                if let provisionalProgress {
                    points.append(snapshot.geometry.coordinate(atChainage: provisionalProgress).clCoordinate)
                }
                cameraPosition = Self.routeCamera(for: points)
                lastCameraUpdate = Date()
            }
            return
        }
        guard let observation = session.latest,
              observation.isReliable,
              let match = observation.match else { return }

        let isMoving = match.alongSpeed > 1 && !match.isReversing
        if isMoving {
            stationarySince = nil
            stationaryCameraTask?.cancel()
            stationaryCameraTask = nil

            let progress = min(max(match.progress, 0), snapshot.geometry.totalLength)
            let movedEnough = lastCameraProgress.map { abs(progress - $0) >= 80 } ?? true
            let waitedEnough = Date().timeIntervalSince(lastCameraUpdate) >= 3
            guard movedEnough || waitedEnough else { return }

            let upcoming = snapshot.stops
                .filter { $0.chainage > progress + 1 }
                .sorted { $0.chainage < $1.chainage }
                .prefix(2)
                .compactMap { stop -> CLLocationCoordinate2D? in
                    guard snapshot.waypoints.indices.contains(stop.index) else { return nil }
                    return snapshot.waypoints[stop.index].coordinate.clCoordinate
                }
            var visiblePoints = [match.snapped.clCoordinate] + upcoming
            if visiblePoints.count < 3, let destination = snapshot.waypoints.last?.coordinate.clCoordinate,
               !visiblePoints.contains(where: { $0.latitude == destination.latitude && $0.longitude == destination.longitude }) {
                visiblePoints.append(destination)
            }
            withAnimation(.easeInOut(duration: 0.45)) {
                cameraPosition = Self.routeCamera(for: visiblePoints)
            }
            lastCameraProgress = progress
            lastCameraUpdate = Date()
            return
        }

        guard stationarySince == nil else { return }
        let start = Date()
        stationarySince = start
        stationaryCameraTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, session.isDriving, stationarySince == start else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                cameraPosition = Self.routeCamera(for: snapshot.geometry.vertices)
            }
            stationaryCameraTask = nil
        }
    }

    private static func interpolate(from: Color, to: Color, fraction: Double) -> Color {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let start = UIColor(from).resolvedColor(with: lightTraits).cgColor.components ?? [0, 0, 0, 1]
        let end = UIColor(to).resolvedColor(with: lightTraits).cgColor.components ?? [0, 0, 0, 1]
        let amount = min(max(fraction, 0), 1)
        return Color(red: start[0] + (end[0] - start[0]) * amount,
                     green: start[1] + (end[1] - start[1]) * amount,
                     blue: start[2] + (end[2] - start[2]) * amount)
    }

    private static func tintedForeground(for color: Color, delayed: Bool) -> Color {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let components = UIColor(color).resolvedColor(with: lightTraits).cgColor.components ?? [1, 1, 1, 1]
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(components[0])
            + 0.7152 * linear(components[1])
            + 0.0722 * linear(components[2])
        if delayed {
            return luminance > 0.179
                ? Color(red: 0.55, green: 0.025, blue: 0.025)
                : Color(red: 1, green: 0.82, blue: 0.82)
        }
        return luminance > 0.179
            ? Color(red: 0.015, green: 0.36, blue: 0.10)
            : Color(red: 0.78, green: 1, blue: 0.80)
    }

    private static func routeCamera(for vertices: [GeoCoordinate]) -> MapCameraPosition {
        routeCamera(for: vertices.map(\.clCoordinate))
    }

    private static func routeCamera(for coordinates: [CLLocationCoordinate2D]) -> MapCameraPosition {
        let latitudes = coordinates.map(\.latitude)
        let longitudes = coordinates.map(\.longitude)
        guard let minLatitude = latitudes.min(), let maxLatitude = latitudes.max(),
              let minLongitude = longitudes.min(), let maxLongitude = longitudes.max() else {
            return .automatic
        }
        let center = CLLocationCoordinate2D(latitude: (minLatitude + maxLatitude) / 2,
                                            longitude: (minLongitude + maxLongitude) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max((maxLatitude - minLatitude) * 1.25, 0.006),
                                    longitudeDelta: max((maxLongitude - minLongitude) * 1.25, 0.006))
        return .region(MKCoordinateRegion(center: center, span: span))
    }
}
