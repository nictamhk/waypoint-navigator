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
    let locationManager: LocationManager
    let onHome: () -> Void
    let onEnd: () -> Void
    private let routeCoordinates: [CLLocationCoordinate2D]

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sizeCategory) private var sizeCategory
    @State private var session: DriveSessionModel
    @State private var screenAwakeID = UUID()
    @State private var showsPassengers = false
    @State private var passengerLanguageIndex = 0
    private var passengerLanguage: String {
        let languages = session.presentationLanguages()
        return languages.isEmpty ? "en" : languages[passengerLanguageIndex % languages.count]
    }
    private var passengerFrench: Bool { passengerLanguage == "fr" }
    @AppStorage(DrivePreferences.driverKey) private var storedDriverName = DrivePreferences.defaultDriver
    @AppStorage("driverMapNorthUp") private var northUp = false
    @AppStorage("driverViewSwitchTipDismissed") private var viewSwitchTipDismissed = false
    @State private var cameraPosition: MapCameraPosition
    @State private var mapViewport = DriverMapViewport()
    @State private var displayedMapHeading: CLLocationDirection = 0
    @State private var stopLabelOffsets: [UUID: CGSize] = [:]
    @State private var followingCamera: MapCamera?
    @State private var travelHeading = 0.0
    @State private var holdsRouteOverview = false
    @State private var overviewAnchor: GeoCoordinate?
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
         navigation: AppNavigation, locationManager: LocationManager,
         onHome: @escaping () -> Void, onEnd: @escaping () -> Void) {
        self.snapshot = snapshot
        self.routeNumber = routeNumber
        self.routeName = routeName
        self.routeColor = routeColor
        self.navigation = navigation
        self.locationManager = locationManager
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
    private var offRoute: Bool { session.isDriving && session.isOffRoute }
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

    private var shouldUseCompass: Bool {
        session.isDriving && !showsPassengers && scenePhase == .active
    }

    private var nextTarget: (name: String, chainage: Double, baselineArrival: Date)? {
        guard let stop = session.displayNextStop else { return nil }
        let waypoint = snapshot.waypoints[stop.index]
        let fallback = waypoint.source == .destination ? "Destination" : "Stop"
        let name = session.displayName(waypoint) ?? fallback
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

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsPassengers {
                PassengerPanel(snapshot: snapshot, session: session, progress: metricProgress,
                               deviation: scheduleDeviation,
                               referenceTime: metricObservation?.fix.timestamp,
                               language: passengerLanguage,
                               isOffRoute: offRoute,
                               hasProvisionalNextStop: provisionalProgress != nil, interchange: session.interchange)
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
                    viewSwitchTipDismissed = true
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
            .overlay(alignment: .topTrailing) {
                if !showsPassengers && !viewSwitchTipDismissed { viewSwitchTip }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .onChange(of: session.rawFix?.timestamp) { _, _ in updateCameraForLatestFix() }
        .onChange(of: showsPassengers) { _, showing in
            mapViewport.correction?.cancel()
            stationaryCameraTask?.cancel()
            stationaryCameraTask = nil
            stationarySince = nil
            if !showing { showRouteOverview(hold: true) }
        }
        .onChange(of: northUp) { _, _ in
            guard let camera = followingCamera else { return }
            followCamera(center: camera.centerCoordinate, distance: camera.distance)
        }
        .onChange(of: hasArrived) { _, arrived in
            if arrived { stationaryCameraTask?.cancel() }
        }
        .task(id: showsPassengers) {
            passengerLanguageIndex = 0
            guard showsPassengers else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                passengerLanguageIndex += 1
            }
        }
        .onAppear { ScreenAwake.acquire(screenAwakeID) }
        .onChange(of: shouldUseCompass, initial: true) { _, active in
            locationManager.setCompassActive(active)
        }
        .onDisappear {
            ScreenAwake.release(screenAwakeID)
            stationaryCameraTask?.cancel()
            mapViewport.correction?.cancel()
            locationManager.setCompassActive(false)
        }
        .interactiveDismissDisabled()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(showsPassengers && !hasArrived
                         ? (passengerFrench ? "Bienvenue à bord" : "Welcome aboard")
                         : (showsPassengers ? "Passenger’s View" : "Driver’s View"))
                        .font(.title2.weight(.bold))
                    Text(hasArrived ? String(localized: "Drive completed") : showsPassengers
                         ? (passengerFrench ? "Circuit" : "On Route")
                         : (offRoute ? String(localized: "Off route") : (reliableProgress == nil ? stateTitle : String(localized: "On route"))))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(!showsPassengers && offRoute ? Color.orange : Color.secondary)
                }
                Spacer()
                if !showsPassengers || !session.isDriving {
                    Button("Home", systemImage: "house", action: onHome)
                        .font(.caption)
                        .frame(minHeight: 44, alignment: .topTrailing)
                        .accessibilityHint(session.isDriving ? "Keep the current drive running" : "Return to the Home tab")
                }
            }
            HStack(spacing: 8) {
                Text(hasArrived ? "NA" : routeNumber)
                    .font(.system(size: 30, weight: .heavy, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 58, minHeight: 50)
                    .padding(.horizontal, 4)
                    .background(badgeColor, in: RoundedRectangle(cornerRadius: 5))
                Text(hasArrived ? String(localized: "Out of Service") : routeName)
                    .font(showsPassengers ? .title2.weight(.bold) : .title3.weight(.bold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, showsPassengers ? 10 : 4)
    }

    private var viewSwitchTip: some View {
        VStack(alignment: .trailing, spacing: -4) {
            HStack(spacing: 8) {
                Text("Tap here to switch between Driver’s View and Passenger’s View.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    viewSwitchTipDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss tip")
            }
            .padding(.leading, 12)
            .frame(maxWidth: 280)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            Image(systemName: "triangle.fill")
                .font(.system(size: 14))
                .rotationEffect(.degrees(180))
                .foregroundStyle(Color(uiColor: .secondarySystemGroupedBackground))
                .padding(.trailing, 8)
                .accessibilityHidden(true)
        }
        .shadow(radius: 4, y: 2)
        .padding(.trailing, 12)
        .padding(.leading, 12)
        .padding(.bottom, 4)
        .alignmentGuide(.top) { $0[.bottom] }
    }

    private var nextStopHeading: String {
        if session.activeStopover != nil && !offRoute { return String(localized: "PLANNED STOPOVER") }
        guard offRoute else { return String(localized: "NEXT STOP") }
        if provisionalProgress != nil { return String(localized: "NEXT IF REJOINING HERE") }
        return session.lastReliableProgress == nil ? String(localized: "NEXT STOP") : String(localized: "LAST CONFIRMED NEXT STOP")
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
            if let departure = session.stopoverDeparture {
                HStack {
                    Text("Departs in")
                    StopoverCountdown(departure: departure)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.title3.weight(.semibold))
                .accessibilityElement(children: .combine)
            } else if let stopover = session.activeStopover, !offRoute {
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
        .padding(.top, 5)
        .padding(.bottom, 12)
    }

    private var routeMap: some View {
        let stops = driverMapStops
        let positions = [
            DriverPositionMarker(coordinate: session.rawFix?.coordinate, clearance: DriverMapFraming.gpsDiameter + 8),
            DriverPositionMarker(coordinate: displayedMatch?.snapped, clearance: 23)
        ]
        return MapReader { proxy in
            GeometryReader { viewport in
                driverMap(stops: stops)
                    .onMapCameraChange(frequency: .continuous) { context in
                        mapViewport.camera = context.camera
                        if cameraPosition.positionedByUser { mapViewport.isUserPositioned = true }
                        if abs(displayedMapHeading - context.camera.heading) >= 0.5 {
                            displayedMapHeading = context.camera.heading
                        }
                        keepGPSVisible(using: proxy, size: viewport.size)
                        updateStopLabels(stops, positions: positions, using: proxy, size: viewport.size)
                    }
                    .onMapCameraChange(frequency: .onEnd) { context in
                        mapViewport.camera = context.camera
                        mapViewport.overviewFitDeadline = nil
                        displayedMapHeading = context.camera.heading
                        keepGPSVisible(using: proxy, size: viewport.size)
                    }
                    .onChange(of: stops, initial: true) { _, stops in
                        updateStopLabels(stops, positions: positions, using: proxy, size: viewport.size)
                    }
                    .onChange(of: positions) { _, positions in
                        keepGPSVisible(using: proxy, size: viewport.size)
                        updateStopLabels(stops, positions: positions, using: proxy, size: viewport.size)
                    }
                    .onChange(of: viewport.size) { _, size in
                        keepGPSVisible(using: proxy, size: size)
                        updateStopLabels(stops, positions: positions, using: proxy, size: size)
                    }
                    .onChange(of: sizeCategory) { _, _ in
                        updateStopLabels(stops, positions: positions, using: proxy, size: viewport.size)
                    }
            }
        }
    }

    private func keepGPSVisible(using map: MapProxy, size: CGSize) {
        guard (!mapViewport.isFittingOverview || cameraPosition.positionedByUser),
              mapViewport.correction == nil, let fix = session.rawFix else { return }
        let point = map.convert(fix.coordinate.clCoordinate, to: .local)
        guard DriverMapFraming.correctionTarget(for: point, in: size) != nil else { return }

        // A camera change triggers the map's projection callback again. Apply the
        // correction after that callback and recheck against the latest projection.
        mapViewport.correction = Task { @MainActor in
            defer { mapViewport.correction = nil }
            guard !Task.isCancelled, !showsPassengers,
                  (!mapViewport.isFittingOverview || cameraPosition.positionedByUser),
                  let camera = mapViewport.camera, let fix = session.rawFix else { return }
            let gps = fix.coordinate.clCoordinate
            let point = map.convert(gps, to: .local)
            guard let target = DriverMapFraming.correctionTarget(for: point, in: size) else { return }
            let center = map.convert(target, from: .local).map {
                DriverMapFraming.shiftedCenter(camera.centerCoordinate, from: $0, to: gps)
            } ?? gps
            let follow = mapViewport.isUserPositioned || cameraPosition.positionedByUser ? nil : followingCamera
            let corrected = MapCamera(centerCoordinate: center, distance: follow?.distance ?? camera.distance,
                                      heading: follow?.heading ?? camera.heading, pitch: camera.pitch)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { cameraPosition = .camera(corrected) }
        }
    }

    private var driverMapStops: [DriverMapStop] {
        let nextStopID = session.displayNextStop?.waypointID
        let confirmedProgress = reliableProgress ?? session.lastReliableProgress
        let stopChainages = Dictionary(snapshot.stops.map { ($0.waypointID, $0.chainage) },
                                       uniquingKeysWith: min)
        return snapshot.waypoints.enumerated().map { index, waypoint in
            let skipped = session.skippedStopIDs.contains(waypoint.id)
            let name = session.displayName(waypoint) ?? "Stop \(index + 1)"
            let isNext = waypoint.id == nextStopID && !skipped
            let isPassed = hasArrived || (!isNext && (confirmedProgress.map {
                (stopChainages[waypoint.id] ?? .infinity) < $0 - 1
            } ?? false))
            return DriverMapStop(id: waypoint.id, coordinate: waypoint.coordinate,
                                 label: skipped ? String(localized: "\(name) · Skipped") : name,
                                 isNext: isNext, isTerminus: index == snapshot.waypoints.count - 1,
                                 isSkipped: skipped, isPassed: isPassed)
        }
    }

    private func updateStopLabels(_ stops: [DriverMapStop], positions: [DriverPositionMarker],
                                  using map: MapProxy, size: CGSize) {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(sizeCategory))
        let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits)
        let labelFont = UIFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        let viewport = CGRect(origin: .zero, size: size)
        let projected = stops.compactMap { stop -> (stop: DriverMapStop, center: CGPoint)? in
            guard let center = map.convert(stop.coordinate.clCoordinate, to: .local),
                  viewport.insetBy(dx: -12, dy: -12).contains(center) else { return nil }
            return (stop, center)
        }
        func markerBounds(center: CGPoint, diameter: CGFloat) -> CGRect {
            CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
        }
        let markers = projected.map { markerBounds(center: $0.center, diameter: $0.stop.diameter) }
        let locationMarkers = positions.compactMap { position -> CGRect? in
            guard let coordinate = position.coordinate,
                  let center = map.convert(coordinate.clCoordinate, to: .local) else { return nil }
            return markerBounds(center: center, diameter: position.clearance)
        }
        let controls = DriverMapFraming.controlBounds(in: size)
        var occupied = markers + locationMarkers + [controls]
        let prioritized = projected.filter { $0.stop.isNext }
            + projected.filter { $0.stop.isTerminus && !$0.stop.isNext }
            + projected.filter { !$0.stop.isNext && !$0.stop.isTerminus }
        var offsets: [UUID: CGSize] = [:]
        for (stop, point) in prioritized where viewport.contains(point) {
            let width = ceil((stop.label as NSString).size(withAttributes: [.font: labelFont]).width)
            let height = ceil(labelFont.lineHeight)
            let side = stop.diameter / 2 + width / 2 + 4
            let vertical = stop.diameter / 2 + height / 2 + 4
            let candidates: [CGSize] = [.init(width: 0, height: vertical), .init(width: 0, height: -vertical),
                                        .init(width: side, height: 0), .init(width: -side, height: 0)]
            for offset in candidates {
                let label = CGRect(x: point.x + offset.width - width / 2, y: point.y + offset.height - height / 2,
                                   width: width, height: height).insetBy(dx: -3, dy: -2)
                guard viewport.contains(label), !occupied.contains(where: { $0.intersects(label) }) else { continue }
                occupied.append(label)
                offsets[stop.id] = offset
                break
            }
        }
        if offsets != stopLabelOffsets { stopLabelOffsets = offsets }
    }

    private var routeSegments: (travelled: [CLLocationCoordinate2D], remaining: [CLLocationCoordinate2D]) {
        let geometry = snapshot.geometry
        let progress = hasArrived ? geometry.totalLength : (reliableProgress ?? session.lastReliableProgress ?? 0)
        guard progress > 0 else { return ([], routeCoordinates) }
        guard let end = geometry.cumulativeDistance.firstIndex(where: { $0 > progress }) else {
            return (routeCoordinates, [])
        }
        let boundary = geometry.coordinate(atChainage: progress).clCoordinate
        return (Array(routeCoordinates[..<end]) + [boundary], [boundary] + Array(routeCoordinates[end...]))
    }

    private func driverMap(stops: [DriverMapStop]) -> some View {
        let segments = routeSegments
        return Map(position: $cameraPosition, interactionModes: [.pan, .zoom]) {
            if segments.travelled.count > 1 {
                MapPolyline(coordinates: segments.travelled)
                    .stroke(routeColor.opacity(0.38), lineWidth: 6)
            }
            if segments.remaining.count > 1 {
                MapPolyline(coordinates: segments.remaining)
                    .stroke(routeColor, lineWidth: 6)
            }

            ForEach(stops) { stop in
                Annotation(stop.label, coordinate: stop.coordinate.clCoordinate, anchor: .center) {
                    DriverStopMarker(stop: stop, labelOffset: stopLabelOffsets[stop.id])
                }
                .annotationTitles(.hidden)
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

            if let fix = session.rawFix {
                let bearing = Self.reliableCourse(fix) ?? locationManager.compassHeading ?? travelHeading
                Annotation(gpsPositionIsCurrent ? "GPS position" : "Last GPS fix",
                           coordinate: fix.coordinate.clCoordinate) {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 12, weight: .bold))
                        .rotationEffect(.degrees(bearing - displayedMapHeading))
                        .foregroundStyle(gpsPositionIsCurrent ? .blue : .gray)
                        .frame(width: DriverMapFraming.gpsDiameter, height: DriverMapFraming.gpsDiameter)
                        .background(.white, in: Circle())
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                        .shadow(radius: 2)
                }
            }
        }
        .mapControls { MapScaleView() }
        .overlay(alignment: .topTrailing) {
            VStack(spacing: DriverMapFraming.controlSpacing) {
                mapButton("Show full route", icon: "arrow.up.left.and.arrow.down.right") {
                    showRouteOverview(hold: true)
                }
                mapButton("Focus on current location", icon: "location.fill", action: focusOnCurrentLocation)
                    .disabled(session.rawFix == nil)
                mapButton("North Up", icon: northUp ? "location.north.circle.fill" : "location.north.circle") {
                    northUp.toggle()
                }
                .accessibilityValue(northUp ? Text("On") : Text("Off"))
                .accessibilityAddTraits(northUp ? .isSelected : [])
            }
            .padding(DriverMapFraming.controlInset)
        }
    }

    private func mapButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .frame(width: DriverMapFraming.controlSize, height: DriverMapFraming.controlSize)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .accessibilityLabel(title)
    }

    private var navigationMetricsPanel: some View {
        let delay = ScheduleDeviationStyle(seconds: scheduleDeviation)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                if let progress = metricProgress {
                    ProgressView(value: progress / max(snapshot.geometry.totalLength, 1))
                        .tint(.blue)
                } else {
                    Capsule()
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 4)
                }
                let suffix = Text("to dest.").font(.caption).fontWeight(.regular)
                Text("\(progressText) | \(remainingDestinationText) \(suffix)")
                    .font(.title3.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
            }

            HStack(spacing: 8) {
                metricBox(title: "Accumulated Delay", value: delay.label,
                          foreground: delay.foreground, background: delay.background)
                if let arrivedAt = session.arrivedAt {
                    metricBox(title: "Arrived at", value: DestinationETATime.format(arrivedAt, in: session.destinationTimeZone))
                } else {
                    metricBox(title: "Destination ETA", value: plannedETA)
                }
            }

            if !hasArrived {
                Button(role: .destructive, action: onEnd) {
                    Label("End Drive", systemImage: "stop.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.red)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(Color.red.opacity(0.12), in: Capsule())
                        .padding(.horizontal, 4)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }

            if let metricsFootnote {
                Text(metricsFootnote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private var gpsStatusFooter: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text("GPS STATUS · \(stateTitle) · \(signalTitle)")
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

    private func metricBox(title: LocalizedStringKey, value: String, foreground: Color = .primary,
                           background: Color = Color(uiColor: .tertiarySystemGroupedBackground)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(value)
                .font(.title2.bold().monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(background, in: RoundedRectangle(cornerRadius: 12))
    }

    private var stateTitle: String {
        switch session.state {
        case .idle: String(localized: "Ready to drive")
        case .acquiringGPS: String(localized: "Acquiring GPS")
        case .driving: String(localized: "Driving")
        case .locationPermissionDenied: String(localized: "Location permission needed")
        case .locationUnavailable: String(localized: "Location unavailable")
        case .signalLost: String(localized: "GPS signal lost")
        case .arrived: String(localized: "Destination reached")
        case .finished: String(localized: "Drive ended")
        }
    }

    private var statusMessage: String {
        switch session.state {
        case .idle: String(localized: "Start a drive to begin route guidance.")
        case .acquiringGPS: String(localized: "Searching for a GPS location. Navigation distances will appear when a reliable route match is available.")
        case .locationPermissionDenied(.restricted):
            String(localized: "Location access is restricted on this device. Check Screen Time or device management settings.")
        case .locationPermissionDenied:
            String(localized: "Allow location access while using the app in Settings to follow this route.")
        case .locationUnavailable:
            String(localized: "No GPS fix arrived in time. Move to an open area and try again.")
        case .signalLost:
            String(localized: "GPS signal lost. Next stop uses the last confirmed route position; live progress is paused.")
        case .finished: String(localized: "This drive has ended.")
        case .arrived: String(localized: "This drive is complete.")
        case .driving where session.signal != .good:
            String(localized: "GPS signal is weak. Next stop uses the last confirmed position; live progress is paused.")
        case .driving where offRoute:
            String(localized: "Off route. Stop progression is paused until a rejoin is confirmed.")
        case .driving where reliableProgress == nil:
            String(localized: "Waiting for a reliable match to the planned route.")
        case .driving:
            String(localized: "Following the planned route.")
        }
    }

    private var signalTitle: String {
        switch session.signal {
        case .acquiring: String(localized: "Acquiring")
        case .good: String(localized: "Good")
        case .degraded: String(localized: "Degraded")
        case .lost: String(localized: "Lost")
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
        if provisionalProgress != nil { return String(localized: "No stop ahead of projected position") }
        if let progress = progressForNextStop,
           snapshot.geometry.totalLength - progress <= 1 {
            return reliableProgress == nil ? String(localized: "Destination (last confirmed)") : String(localized: "Destination reached")
        }
        return reliableProgress == nil ? String(localized: "Waiting for reliable location") : String(localized: "Destination reached")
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

    private var metricsFootnote: LocalizedStringKey? {
        if hasArrived { return "Final trip metrics" }
        if provisionalProgress != nil { return "Metrics projected from nearest route point" }
        return nil
    }

    private func formattedDistance(_ meters: Double) -> String {
        guard meters.isFinite else { return "—" }
        if meters > 1_000 { return String(localized: "\(meters / 1_000, specifier: "%.1f") km") }
        return String(localized: "\(Int(meters.rounded())) m")
    }

    private func formattedMinutes(_ interval: TimeInterval?) -> String {
        guard let interval, interval.isFinite else { return "—" }
        return String(localized: "\(Int((interval / 60).rounded())) min")
    }

    private func updateCameraForLatestFix() {
        guard session.isDriving, !showsPassengers else { return }
        if holdsRouteOverview {
            guard gpsPositionIsCurrent, let position = session.rawFix?.coordinate else { return }
            guard let overviewAnchor else {
                self.overviewAnchor = position
                return
            }
            // Let the full-route view remain visible until the vehicle has actually moved.
            guard position.distance(to: overviewAnchor) >= 80 else { return }
            holdsRouteOverview = false
            self.overviewAnchor = nil
        }
        if offRoute {
            stationaryCameraTask?.cancel()
            stationarySince = nil
            if let fix = session.rawFix, session.signal == .good,
               Date().timeIntervalSince(lastCameraUpdate) >= 3 {
                var points = [fix.coordinate.clCoordinate]
                if let provisionalProgress {
                    points.append(snapshot.geometry.coordinate(atChainage: provisionalProgress).clCoordinate)
                }
                updateTravelHeading(from: fix)
                followMap(framing: points)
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
            updateTravelHeading(from: observation.fix, routeProgress: progress)
            followMap(framing: visiblePoints)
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
            showRouteOverview(hold: false)
            stationaryCameraTask = nil
        }
    }

    private func showRouteOverview(hold: Bool) {
        if hold {
            stationaryCameraTask?.cancel()
            stationaryCameraTask = nil
            stationarySince = nil
        }
        holdsRouteOverview = hold
        overviewAnchor = hold && gpsPositionIsCurrent ? session.rawFix?.coordinate : nil
        followingCamera = nil
        mapViewport.isUserPositioned = false
        mapViewport.overviewFitDeadline = .now + .milliseconds(500)
        let extent = routeCoordinates + (session.rawFix.map { [$0.coordinate.clCoordinate] } ?? [])
        withAnimation(.easeInOut(duration: 0.45)) {
            cameraPosition = Self.routeCamera(for: extent)
        }
    }

    private func focusOnCurrentLocation() {
        guard let fix = session.rawFix else { return }
        stationaryCameraTask?.cancel()
        stationaryCameraTask = nil
        stationarySince = .now
        holdsRouteOverview = false
        overviewAnchor = nil
        if gpsPositionIsCurrent {
            updateTravelHeading(from: fix, routeProgress: reliableProgress)
        }
        followCamera(center: fix.coordinate.clCoordinate, distance: followingCamera?.distance ?? 800)
        lastCameraProgress = reliableProgress
        lastCameraUpdate = .now
    }

    private func updateTravelHeading(from fix: LocationFix, routeProgress: Double? = nil) {
        if let course = Self.reliableCourse(fix) {
            travelHeading = course
        } else if let routeProgress {
            travelHeading = snapshot.geometry.bearing(atChainage: routeProgress)
        }
    }

    private static func reliableCourse(_ fix: LocationFix) -> CLLocationDirection? {
        guard (fix.speed ?? 0) >= 2, let course = fix.course, (0..<360).contains(course),
              fix.courseAccuracy.map({ (0...35).contains($0) }) ?? true else { return nil }
        return course
    }

    private func followMap(framing coordinates: [CLLocationCoordinate2D]) {
        guard let region = Self.routeRegion(for: coordinates) else { return }
        let center = MKMapPoint(region.center)
        // Fit the points around the center with room for the viewport to rotate.
        let radius = coordinates.map { MKMapPoint($0).distance(to: center) }.max() ?? 0
        followCamera(center: region.center, distance: max(800, radius * 3))
    }

    private func followCamera(center: CLLocationCoordinate2D, distance: Double) {
        let camera = MapCamera(centerCoordinate: center, distance: distance, heading: northUp ? 0 : travelHeading)
        followingCamera = camera
        mapViewport.isUserPositioned = false
        mapViewport.overviewFitDeadline = nil
        withAnimation(.easeInOut(duration: 0.35)) { cameraPosition = .camera(camera) }
    }

    private static func routeCamera(for vertices: [GeoCoordinate]) -> MapCameraPosition {
        routeCamera(for: vertices.map(\.clCoordinate))
    }

    private static func routeCamera(for coordinates: [CLLocationCoordinate2D]) -> MapCameraPosition {
        routeRegion(for: coordinates).map(MapCameraPosition.region) ?? .automatic
    }

    private static func routeRegion(for coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion? {
        let latitudes = coordinates.map(\.latitude)
        let longitudes = coordinates.map(\.longitude)
        guard let minLatitude = latitudes.min(), let maxLatitude = latitudes.max(),
              let minLongitude = longitudes.min(), let maxLongitude = longitudes.max() else {
            return nil
        }
        let center = CLLocationCoordinate2D(latitude: (minLatitude + maxLatitude) / 2,
                                            longitude: (minLongitude + maxLongitude) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max((maxLatitude - minLatitude) * 1.25, 0.006),
                                    longitudeDelta: max((maxLongitude - minLongitude) * 1.25, 0.006))
        return MKCoordinateRegion(center: center, span: span)
    }
}

private final class DriverMapViewport {
    var camera: MapCamera?
    var correction: Task<Void, Never>?
    var isUserPositioned = false
    var overviewFitDeadline: ContinuousClock.Instant?

    var isFittingOverview: Bool {
        overviewFitDeadline.map { .now < $0 } ?? false
    }
}

enum DriverMapFraming {
    static let gpsDiameter: CGFloat = 24
    static let controlSize: CGFloat = 44
    static let controlInset: CGFloat = 12
    static let controlSpacing: CGFloat = 4

    static func controlBounds(in size: CGSize) -> CGRect {
        CGRect(x: size.width - controlInset - controlSize, y: controlInset, width: controlSize,
               height: 3 * controlSize + 2 * controlSpacing)
    }

    /// Returns the nearest clear center when the GPS marker falls outside the usable map.
    static func correctionTarget(for projected: CGPoint?, in size: CGSize) -> CGPoint? {
        let shortEdge = min(size.width, size.height)
        let padding = shortEdge * 0.1 + gpsDiameter / 2 + 3
        guard shortEdge > 2 * (padding + 2) else { return nil }

        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: padding, dy: padding)
        let controls = controlBounds(in: size).insetBy(dx: -padding, dy: -padding)
        if let projected, bounds.contains(projected), !controls.contains(projected) { return nil }

        let point = projected ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let inner = bounds.insetBy(dx: 2, dy: 2)
        let clamped = CGPoint(x: min(max(inner.minX, point.x), inner.maxX),
                              y: min(max(inner.minY, point.y), inner.maxY))
        guard controls.contains(clamped) else { return clamped }

        let alternatives = [
            CGPoint(x: controls.minX - 2, y: clamped.y),
            CGPoint(x: clamped.x, y: controls.maxY + 2)
        ]
        return alternatives.filter { inner.contains($0) }.min {
            hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y)
        }
    }

    static func shiftedCenter(_ center: CLLocationCoordinate2D, from target: CLLocationCoordinate2D,
                              to gps: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let center = MKMapPoint(center), target = MKMapPoint(target), gps = MKMapPoint(gps)
        let world = MKMapRect.world
        var dx = gps.x - target.x
        if dx > world.width / 2 { dx -= world.width }
        if dx < -world.width / 2 { dx += world.width }
        let x = (center.x + dx + world.width).truncatingRemainder(dividingBy: world.width)
        let y = min(max(0, center.y + gps.y - target.y), world.height)
        return MKMapPoint(x: x, y: y).coordinate
    }
}

private struct DriverMapStop: Identifiable, Equatable {
    let id: UUID
    let coordinate: GeoCoordinate
    let label: String
    let isNext: Bool
    let isTerminus: Bool
    let isSkipped: Bool
    let isPassed: Bool

    var diameter: CGFloat { isTerminus ? 24 : (isNext ? 22 : (isPassed ? 10 : 12)) }
}

private struct DriverPositionMarker: Equatable {
    let coordinate: GeoCoordinate?
    let clearance: CGFloat
}

private struct DriverStopMarker: View {
    let stop: DriverMapStop
    let labelOffset: CGSize?

    @Environment(\.colorScheme) private var colorScheme
    private var fill: Color { stop.isSkipped ? .red : (stop.isPassed ? .gray : .green) }

    var body: some View {
        Group {
            if stop.isTerminus {
                Circle().fill(.white)
                    .strokeBorder(.black, lineWidth: 1.5)
                    .overlay {
                        Circle().fill(fill)
                            .strokeBorder(.black, lineWidth: 1.5)
                            .padding(4.5)
                    }
            } else {
                Circle().fill(fill)
                    .strokeBorder(stop.isNext ? .white : .black, lineWidth: stop.isNext ? 3 : 2)
                    .overlay {
                        if stop.isNext { Circle().strokeBorder(.black, lineWidth: 0.5) }
                    }
            }
        }
        .frame(width: stop.diameter, height: stop.diameter)
        .opacity(stop.isSkipped || stop.isPassed ? 0.55 : 1)
        .overlay {
            if let labelOffset {
                Text(stop.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize()
                    .shadow(color: colorScheme == .dark ? .black.opacity(0.7) : .white.opacity(0.85),
                            radius: 1.5, y: 1)
                    .offset(labelOffset)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stop.label)
    }
}
