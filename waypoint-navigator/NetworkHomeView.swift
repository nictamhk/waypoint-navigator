import CoreLocation
import MapKit
import NavigationCore
import SwiftUI
import UIKit

private let homeHorizontalPadding: CGFloat = 12

// Keep each ViewThatFits candidate closure-sized. Building all the card trees inline
// overflowed the main thread stack in Home's GeometryReader on iPhone.
private struct DashboardCandidate<Content: View>: View {
    let content: () -> Content

    var body: some View { content() }
}

private struct NearbyMapFrameKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

private nonisolated struct NearbyLineViewport: Equatable {
    let rect: MKMapRect
    let width: CGFloat
    let libraryRevision: Int
    let chipRoutes: Set<UUID>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rect.minX == rhs.rect.minX && lhs.rect.minY == rhs.rect.minY
            && lhs.rect.width == rhs.rect.width && lhs.rect.height == rhs.rect.height
            && lhs.width == rhs.width && lhs.libraryRevision == rhs.libraryRevision
            && lhs.chipRoutes == rhs.chipRoutes
    }
}

struct NetworkHomeView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager
    @State private var network = HomeNetwork(routes: [])
    @State private var matches = HomeNetwork.Matches()
    @State private var camera: MapCameraPosition = .automatic
    @State private var mapHeading = 0.0
    @State private var mapDistance: CLLocationDistance?
    @State private var mapRect: MKMapRect?
    @State private var mapSize: CGSize = .zero
    @State private var mapPreview = HomeNetwork.Preview()
    @State private var nearbyMapLines: [LibraryMapLayout.Line] = []
    @State private var nearbyLineViewport: NearbyLineViewport?
    @State private var lastDrive: TripHistorySummary?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .caption2) private var mapChipPointSize: CGFloat = 11
    @AppStorage(DrivePreferences.bilingualNamesKey) private var translatesNames = true
    @AppStorage(DrivePreferences.driverKey) private var driver = DrivePreferences.defaultDriver
    @AppStorage(OnboardingCity.preferenceKey) private var cityID = ""
    @State private var nearbyStops: [StopLibraryEntry] = []
    @State private var showsAllNearbyStops = false
    @State private var showsAllStarts = false
    @State private var showsSearchResults = false
    @State private var routeActionAfterDismissal: (() -> Void)?

    private var userLocation: GeoCoordinate? {
        guard locationManager.isAuthorized, let location = locationManager.userCoordinate else { return nil }
        return GeoCoordinate(location)
    }

    private var nearbyMapLocation: GeoCoordinate? { userLocation }
    private var mapCity: OnboardingCity? { locationManager.isAuthorized ? nil : OnboardingCity.selected(cityID) }

    private var nearbyMapBounds: MapCameraBounds {
        if let location = nearbyMapLocation {
            return MapCameraBounds(centerCoordinateBounds: MKCoordinateRegion(
                center: location.clCoordinate, latitudinalMeters: 1, longitudinalMeters: 1
            ), minimumDistance: 250, maximumDistance: 6_000)
        }
        return MapCameraBounds(minimumDistance: 250, maximumDistance: 6_000)
    }

    private var localRouteTitle: String {
        matches.starts.isEmpty ? String(localized: "Nearby Routes") : String(localized: "Routes Starting Here")
    }

    private var localRoutes: [HomeNetwork.Start] {
        guard !matches.starts.isEmpty else { return matches.nearby }
        let recent = Dictionary(uniqueKeysWithValues: navigation.recentRouteIDs.enumerated().map { ($0.element, $0.offset) })
        return matches.starts.sorted { first, second in
            let a = recent[first.id] ?? Int.max
            let b = recent[second.id] ?? Int.max
            if a != b { return a < b }
            if first.route.savedAt != second.route.savedAt { return first.route.savedAt > second.route.savedAt }
            return first.id.uuidString < second.id.uuidString
        }
    }

    private var emptyDashboardCards: [EmptyDashboardCard] {
        var cards: [EmptyDashboardCard] = []
        if matches.starts.isEmpty && matches.nearby.isEmpty { cards.append(.startingRoutes) }
        if nearbyStops.isEmpty { cards.append(.nearbyStops) }
        if navigation.recentRoutes.isEmpty { cards.append(.recentLines) }
        return cards
    }

    var body: some View {
        GeometryReader { viewport in
            let horizontalInset: CGFloat = 16
            let chipWidth = max(1, viewport.size.width - 2 * (horizontalInset + homeHorizontalPadding))

            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(greeting)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    AppPageTitle("Where are we going today?", minimumScaleFactor: 0.35)
                }
                HomeNetworkSearch(navigation: navigation,
                                  searchCenter: nearbyMapLocation ?? mapCity?.coordinate,
                                  translatesNames: translatesNames, isSearching: $showsSearchResults)
                if !showsSearchResults {
                    let emptyCards = emptyDashboardCards
                    ViewThatFits(in: .vertical) {
                        if !emptyCards.isEmpty {
                            dashboard(mapHeight: 180, routesLimit: 3, chipRows: 2, chipWidth: chipWidth,
                                      compact: false, emptyCards: emptyCards)
                            dashboard(mapHeight: 150, routesLimit: 2, chipRows: 1, chipWidth: chipWidth,
                                      compact: true, emptyCards: emptyCards)
                        }
                        if emptyCards.count > 2 {
                            dashboard(mapHeight: 150, routesLimit: 2, chipRows: 1, chipWidth: chipWidth,
                                      compact: true, emptyCards: Array(emptyCards.prefix(2)))
                        }
                        if emptyCards.count > 1 {
                            dashboard(mapHeight: 150, routesLimit: 2, chipRows: 1, chipWidth: chipWidth,
                                      compact: true, emptyCards: Array(emptyCards.prefix(1)))
                        }
                        dashboard(mapHeight: 180, routesLimit: 3, chipRows: 2, chipWidth: chipWidth, compact: false)
                        dashboard(mapHeight: 150, routesLimit: 2, chipRows: 1, chipWidth: chipWidth, compact: true)
                        dashboard(mapHeight: 120, routesLimit: 2, chipRows: 1, chipWidth: chipWidth, compact: true)
                        dashboard(mapHeight: 80, routesLimit: 1, chipRows: 1, chipWidth: chipWidth, compact: true)
                        dashboard(mapHeight: 56, routesLimit: 1, chipRows: 1, chipWidth: chipWidth, compact: true)
                        // The smallest layout may still overflow at large Dynamic Type sizes.
                        ScrollView {
                            dashboard(mapHeight: 56, routesLimit: 1, chipRows: 1, chipWidth: chipWidth, compact: true)
                        }
                        .clipped()
                    }
                    .overlayPreferenceValue(NearbyMapFrameKey.self) { anchor in
                        if let anchor {
                            GeometryReader { proxy in
                                let frame = proxy[anchor]
                                if frame.width > 0 && frame.height > 0 {
                                    nearbyMap(markers: mapPreview.markers,
                                              stops: stopsNotCoveredByRouteChips(mapPreview.markers))
                                        .overlay(alignment: .topLeading) { nearbyMapTitle }
                                        .frame(width: frame.width, height: frame.height)
                                        .clipShape(.rect(topLeadingRadius: 15, topTrailingRadius: 15))
                                        .position(x: frame.midX, y: frame.midY)
                                }
                            }
                        }
                    }
                    .clipped()
                }
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onChange(of: navigation.libraryRevision, initial: true) { _, _ in
            network = HomeNetwork(routes: navigation.routes)
            if nearbyMapLocation == nil { centreNearbyMap() }
            refreshMapPreview()
            updateLocation()
            reloadLastDrive()
        }
        .onChange(of: userLocation) { _, _ in
            updateLocation()
            refreshMapPreview()
        }
        .onChange(of: mapCity?.id) { _, _ in centreNearbyMap() }
        .onChange(of: nearbyMapLocation, initial: true) { _, _ in
            centreNearbyMap()
        }
        .onChange(of: navigation.tab) { _, tab in
            if tab == .home {
                centreNearbyMap()
                reloadLastDrive()
            }
        }
        .onChange(of: navigation.activeHistoryTripID) { _, _ in reloadLastDrive() }
        .sheet(isPresented: $showsAllStarts, onDismiss: completeRouteAction) { allStartsSheet }
        .sheet(isPresented: $showsAllNearbyStops, onDismiss: completeRouteAction) { allNearbyStopsSheet }
    }

    private func dashboard(mapHeight: CGFloat, routesLimit: Int, chipRows: Int,
                           chipWidth: CGFloat, compact: Bool, emptyCards: [EmptyDashboardCard] = []) -> some View {
        DashboardCandidate {
            dashboardContent(mapHeight: mapHeight, routesLimit: routesLimit, chipRows: chipRows,
                             chipWidth: chipWidth, compact: compact, emptyCards: emptyCards)
        }
    }

    private func dashboardContent(mapHeight: CGFloat, routesLimit: Int, chipRows: Int,
                                  chipWidth: CGFloat, compact: Bool, emptyCards: [EmptyDashboardCard]) -> some View {
        let routes = localRoutes
        let visibleRoutes = routes.prefix(routesLimit)
        var represented = Set(visibleRoutes.map { $0.route.routeNumber.lowercased() })
        if let stop = nearbyStops.first { represented.formUnion(stop.numberedRoutes.map { $0.routeNumber.lowercased() }) }
        represented.formUnion(mapPreview.markers.map { $0.route.routeNumber.lowercased() })
        if let lastDrive { represented.insert(lastDrive.number.lowercased()) }
        let recent = navigation.recentRoutes
        let uniqueRecent = recent.filter { !represented.contains($0.routeNumber.lowercased()) }
        let repeatedRecent = recent.filter { represented.contains($0.routeNumber.lowercased()) }
        let recordedAt = lastDrive?.endedAt ?? lastDrive?.lastConfirmedAt
        let showsFirstRoute = routes.isEmpty && nearbyStops.isEmpty && recent.isEmpty && recordedAt == nil
        let tabBarIsAboveContent = horizontalSizeClass == .regular

        return VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            if showsFirstRoute && tabBarIsAboveContent {
                firstRoutePrompt(compact: compact, pointsUp: true)
            }
            dashboardCards(mapHeight: mapHeight, routes: routes, routesLimit: routesLimit,
                           recent: uniqueRecent + repeatedRecent, recordedAt: recordedAt,
                           chipRows: chipRows, chipWidth: chipWidth, compact: compact, emptyCards: emptyCards)
                .fixedSize(horizontal: false, vertical: true)
            if showsFirstRoute && !tabBarIsAboveContent {
                Spacer(minLength: compact ? 4 : 12)
                firstRoutePrompt(compact: compact, pointsUp: false)
            }
        }
    }

    private func dashboardCards(mapHeight: CGFloat, routes: [HomeNetwork.Start], routesLimit: Int,
                                recent: [SavedRoute], recordedAt: Date?, chipRows: Int,
                                chipWidth: CGFloat, compact: Bool, emptyCards: [EmptyDashboardCard]) -> some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            networkCard(mapHeight: mapHeight)
            locationBanner(compact: compact)
            if let drive = navigation.activeDrive, drive.session.isDriving {
                activeDriveCard(number: drive.identity.number, name: drive.identity.name, color: drive.identity.color,
                                nextStopLabel: drive.nextStopLabel, interrupted: false, compact: compact)
            } else if let drive = navigation.interruptedDrive {
                activeDriveCard(number: drive.number, name: drive.context.identity.name, color: drive.context.identity.color,
                                nextStopLabel: interruptedDriveLabel(drive), interrupted: true, compact: compact)
            }
            libraryErrorMessage
            if !routes.isEmpty {
                localRoutesCard(routes, limit: routesLimit, compact: compact)
            } else if emptyCards.contains(.startingRoutes) {
                emptyDashboardCard(String(localized: "Routes Starting Here"), compact: compact) {
                    if navigation.routes.isEmpty && navigation.libraryError == nil {
                        emptyRouteMessage("No saved routes")
                    } else if userLocation == nil {
                        emptyRouteMessage("Current location unavailable.")
                    } else {
                        emptyRouteMessage("No routes start nearby.")
                    }
                }
            }
            if let stop = nearbyStops.first {
                nearbyStopsCard(stop, chipWidth: chipWidth, compact: compact)
            } else if emptyCards.contains(.nearbyStops) {
                emptyDashboardCard(String(localized: "Nearby Stops"), compact: compact) {
                    emptyRouteMessage(userLocation == nil ? "Current location unavailable." : "No stops within 200 m.")
                }
            }
            if !recent.isEmpty || emptyCards.contains(.recentLines) {
                let title = String(localized: "Recent Lines")
                HomeCard(title, compact: compact, accessory: { EmptyView() }) {
                    if recent.isEmpty {
                        emptyRouteMessage("No recent routes.")
                    } else {
                        HomeRouteChipGrid(title: title, routes: recent, navigation: navigation,
                                          showsHistory: true, maxRows: chipRows, availableWidth: chipWidth, compact: compact)
                    }
                }
            }
            if let lastDrive, let recordedAt {
                lastDriveCard(lastDrive, recordedAt: recordedAt, compact: compact)
            }
        }
    }

    private func emptyDashboardCard<Content: View>(_ title: String, compact: Bool,
                                                   @ViewBuilder content: () -> Content) -> some View {
        HomeCard(title, compact: compact, accessory: { EmptyView() }, content: content)
    }

    private func firstRoutePrompt(compact: Bool, pointsUp: Bool) -> some View {
        Button {
            navigation.selectTab(.planner)
        } label: {
            VStack(spacing: 4) {
                if pointsUp { firstRouteArrow(compact: compact, pointsUp: true) }
                Text("Create your first route")
                    .font(.custom("Noteworthy-Bold", size: 23, relativeTo: .title3))
                    .foregroundStyle(Color.blue)
                    .multilineTextAlignment(.center)
                if !pointsUp { firstRouteArrow(compact: compact, pointsUp: false) }
            }
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.bottom, pointsUp ? 0 : 4)
    }

    private func firstRouteArrow(compact: Bool, pointsUp: Bool) -> some View {
        let bounce: CGFloat = 8
        let arrow = PlannerBrushArrow()
            .fill(Color.blue)
            .frame(width: compact ? 94 : 134, height: compact ? 66 : 100)
            .scaleEffect(x: 1, y: pointsUp ? -1 : 1)

        return Group {
            if reduceMotion || navigation.tab != .home {
                arrow
            } else {
                arrow.phaseAnimator([false, true]) { arrow, towardPlanner in
                    arrow.offset(y: towardPlanner ? (pointsUp ? -bounce : bounce) : 0)
                } animation: { _ in
                    .easeInOut(duration: 1.3)
                }
            }
        }
        .padding(pointsUp ? .top : .bottom, bounce)
        .accessibilityHidden(true)
    }

    private func reloadLastDrive() {
        lastDrive = try? TripHistoryStore.local.latestRecordedDrive(activeTripID: navigation.activeHistoryTripID)
    }

    private func lastDriveCard(_ trip: TripHistorySummary, recordedAt: Date, compact: Bool) -> some View {
        let outcome = ScheduleDeviationStyle(seconds: trip.lastStopDelay)
        return Button {
            navigation.openTripHistory(tripID: trip.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: compact ? 3 : 5) {
                    HomeCardTitle("Last Drive", compact: compact)
                    HStack(spacing: 8) {
                        if !trip.number.isEmpty {
                            RouteNumberChip(number: trip.number, color: trip.color, compact: compact)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(trip.name.isEmpty ? String(localized: "Drive") : trip.name)
                                .font(.subheadline.weight(.semibold))
                            if let destination = trip.destination {
                                Text("Towards \(destination)").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Destination unavailable").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(recordedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(outcome.tripOutcomeLabel)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(outcome.foreground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(outcome.background, in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .modifier(HomeCardSurface(compact: compact))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this drive in the Trip Journal")
    }

    @ViewBuilder private var libraryErrorMessage: some View {
        if let error = navigation.libraryError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .lineLimit(2)
                .foregroundStyle(.secondary)
        }
    }

    private func interruptedDriveLabel(_ drive: InterruptedDrive) -> String {
        guard let progress = drive.progress else { return String(localized: "Waiting for route position") }
        let stops = drive.snapshot.stops
        guard let stop = stops.first(where: { $0.id == drive.checkpoint?.activeStopoverID })
            ?? stops.first(where: { $0.chainage > progress + 1 }) ?? stops.last,
            drive.snapshot.waypoints.indices.contains(stop.index) else { return String(localized: "Waiting for route position") }
        let name = drive.snapshot.waypoints[stop.index].name.historyDisplayName ?? String(localized: "Stop")
        return String(localized: "Last known next stop: \(name)")
    }

    private func activeDriveCard(number: String, name: String, color: SavedRouteColor, nextStopLabel: String,
                                 interrupted: Bool, compact: Bool) -> some View {
        let title: LocalizedStringKey = interrupted ? "Interrupted drive" : "Drive in progress"
        return VStack(alignment: .leading, spacing: compact ? 3 : 7) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(Color.accentColor)
                .textCase(.uppercase)
            HStack(spacing: 8) {
                RouteNumberChip(number: number, color: color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline).lineLimit(compact ? 1 : 2)
                    Text(nextStopLabel).font(.caption).foregroundStyle(.secondary).lineLimit(compact ? 1 : 2)
                }
                Spacer(minLength: 0)
                Button("Resume", action: navigation.resumeDrive)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                Button("End", systemImage: "stop.fill", role: .destructive) {
                    navigation.endDrive()
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
            }
        }
        .padding(compact ? 6 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
    }

    private func networkCard(mapHeight: CGFloat) -> some View {
        let visibleStops = stopsNotCoveredByRouteChips(mapPreview.markers)
        let routes = mapPreview.routeCount == 1 ? "1 route" : "\(mapPreview.routeCount) routes"
        let stopCount = visibleStops.count(where: { $0.stopIdentityID != nil })
        let stops = stopCount == 1 ? "1 stop" : "\(stopCount) stops"
        return VStack(spacing: 0) {
            if nearbyMapLocation == nil && mapCity == nil && network.neighborhoodOrigin == nil {
                Button(action: navigation.openRouteLibrary) {
                    Label("Location unavailable", systemImage: "location.slash")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the Route Library")
                .frame(height: mapHeight)
                .overlay(alignment: .topLeading) { nearbyMapTitle }
            } else {
                // Measure the card without creating a Map inside each ViewThatFits candidate.
                Color.clear
                    .frame(height: mapHeight)
                    .anchorPreference(key: NearbyMapFrameKey.self, value: .bounds) { $0 }
            }
            Text("\(routes) | \(stops) in view")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }

    private var nearbyMapTitle: some View {
        Text("Nearby Network")
            .font(.subheadline.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .padding(6)
            .allowsHitTesting(false)
    }

    private func nearbyMap(markers: [HomeNetwork.RouteMarker], stops: [NetworkMapStop]) -> some View {
        MapReader { proxy in
            Map(position: $camera, bounds: nearbyMapBounds,
                interactionModes: nearbyMapLocation == nil ? [.pan, .zoom] : .zoom) {
                ForEach(nearbyMapLines) { line in
                    ForEach(line.polylines.indices, id: \.self) { index in
                        MapPolyline(line.polylines[index])
                            .stroke(line.route.color.swiftUIColor, lineWidth: LibraryMapLayout.nearbyStrokeWidth)
                    }
                }
                ForEach(stops) { stop in
                    Annotation("", coordinate: stop.coordinate) {
                        if let id = stop.stopIdentityID, let entry = navigation.stopLibrary.byID[id] {
                            let number = entry.identity.number(stopCount: navigation.stopLibrary.entries.count)
                            let name = entry.displayName(language: locale.language.languageCode?.identifier ?? "en",
                                                         translates: translatesNames)
                            let rotation = stop.pillRotation.map { $0 - .degrees(mapHeading) } ?? .zero
                            HomeStopMarker(entry: entry, number: number, name: name, navigation: navigation,
                                           pillRotation: rotation)
                        } else {
                            HomeStopDot(isTerminus: stop.isTerminus)
                        }
                    }
                }
                ForEach(markers) { marker in
                    Annotation("", coordinate: marker.point.coordinate) {
                        HomeRouteChip(route: marker.route, navigation: navigation, compact: true, mapNumber: marker.number)
                            .dynamicTypeSize(...DynamicTypeSize.large)
                    }
                }
                UserAnnotation { _ in HomeBlueDot() }
            }
            .onTapGesture { point in
                func hits(_ coordinate: CLLocationCoordinate2D, horizontal: CGFloat, vertical: CGFloat) -> Bool {
                    guard let marker = proxy.convert(coordinate, to: .local) else { return false }
                    return abs(marker.x - point.x) <= horizontal && abs(marker.y - point.y) <= vertical
                }
                let hitsRoute = markers.contains { marker in
                    let number = marker.number ?? marker.route.routeNumber
                    let width = RouteNumberChip.preferredWidth(for: number, pointSize: min(mapChipPointSize, 11), compact: true)
                    return hits(marker.point.coordinate, horizontal: max(22, width) / 2, vertical: 13)
                }
                guard !hitsRoute,
                      !stops.contains(where: { $0.stopIdentityID != nil && hits($0.coordinate, horizontal: 14, vertical: 14) })
                else { return }
                navigation.openRouteLibrary()
            }
            .mapControls { MapUserLocationButton() }
            .onMapCameraChange(frequency: .onEnd) { context in
                Task { @MainActor in
                    await Task.yield()
                    if let mapRect,
                       mapRect.minX == context.rect.minX, mapRect.minY == context.rect.minY,
                       mapRect.width == context.rect.width, mapRect.height == context.rect.height,
                       mapHeading == context.camera.heading { return }
                    mapRect = context.rect
                    mapHeading = context.camera.heading
                    mapDistance = context.camera.distance
                    refreshMapPreview()
                }
            }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                Task { @MainActor in
                    await Task.yield()
                    guard mapSize != size else { return }
                    mapSize = size
                    refreshMapPreview()
                }
            }
        }
    }

    private var greeting: LocalizedStringKey {
        let name = driver.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Hello" : "Hello, \(name)"
    }

    @ViewBuilder private func locationBanner(compact: Bool) -> some View {
        let approximate = locationManager.isAuthorized && locationManager.accuracyAuthorization == .reducedAccuracy
        if !locationManager.isAuthorized || approximate {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: approximate ? "location.circle" : "location.slash")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if approximate {
                        Text("Approximate location is enough for maps. Drives need Precise Location for reliable announcements and route matching.")
                    } else {
                        Text("Nearby routes and automatic stop announcements need location access.")
                    }
                    if locationManager.authorizationStatus == .notDetermined {
                        Button("Allow Location", action: locationManager.requestWhenInUseAuthorization)
                            .fontWeight(.semibold)
                    } else {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .fontWeight(.semibold)
                    }
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(compact ? 6 : 10)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
    }
    
    private func localRoutesCard(_ routes: [HomeNetwork.Start], limit: Int, compact: Bool) -> some View {
        let visibleRoutes = routes.prefix(limit)
        return HomeCard(localRouteTitle, compact: compact, accessory: {
            if routes.count > limit {
                Button("Show \(routes.count - limit) more", systemImage: "chevron.right") {
                    showsAllStarts = true
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }) {
            ForEach(visibleRoutes) { route in
                StartHereRow(match: route, navigation: navigation)
                if route.id != visibleRoutes.last?.id { Divider() }
            }
        }
    }

    private var allStartsSheet: some View {
        NavigationStack {
            List(localRoutes) { start in
                StartHereRow(match: start, navigation: navigation) { action in
                    routeActionAfterDismissal = action
                    showsAllStarts = false
                }
            }
            .navigationTitle(localRouteTitle)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showsAllStarts = false } }
            }
        }
        .routeGenerationFooter(navigation) { showsAllStarts = false }
    }

    private func nearbyStopsCard(_ stop: StopLibraryEntry, chipWidth: CGFloat, compact: Bool) -> some View {
        HomeCard("Nearby Stops", compact: compact, accessory: {
            if nearbyStops.count > 1 {
                Button("Show \(nearbyStops.count - 1) more", systemImage: "chevron.right") {
                    showsAllNearbyStops = true
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }) {
            VStack(alignment: .leading, spacing: 2) {
                nearbyStopName(stop)
                if !stop.numberedRoutes.isEmpty {
                    HomeRouteChipGrid(title: "Routes serving stop \(stop.identity.number(stopCount: navigation.stopLibrary.entries.count))",
                                      routes: stop.numberedRoutes, navigation: navigation, showsHistory: false,
                                      maxRows: 1, availableWidth: chipWidth, compact: true)
                }
            }
        }
    }

    private func nearbyStopName(_ stop: StopLibraryEntry) -> some View {
        let number = stop.identity.number(stopCount: navigation.stopLibrary.entries.count)
        let name = stop.displayName(language: locale.language.languageCode?.identifier ?? "en",
                                    translates: translatesNames)
        return Text("🚏 #\(number) - \(name)")
            .font(.subheadline.bold())
            .fixedSize(horizontal: false, vertical: true)
    }

    private var allNearbyStopsSheet: some View {
        let otherStops = nearbyStops.dropFirst()
        return NavigationStack {
            List {
                if otherStops.isEmpty { emptyRouteMessage("No other nearby stops.") }
                ForEach(otherStops) { stop in
                    VStack(alignment: .leading, spacing: 4) {
                        nearbyStopName(stop)
                        RouteChipRows {
                            ForEach(stop.numberedRoutes) { route in
                                HomeRouteChip(route: route, navigation: navigation, compact: true, minimumHeight: 44) { action in
                                    routeActionAfterDismissal = action
                                    showsAllNearbyStops = false
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Nearby Stops")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showsAllNearbyStops = false } }
            }
        }
        .routeGenerationFooter(navigation) { showsAllNearbyStops = false }
    }

    private func completeRouteAction() {
        let action = routeActionAfterDismissal
        routeActionAfterDismissal = nil
        action?()
    }

    private func refreshMapPreview() {
        guard let mapRect else { return }
        let clearance = HomeNetwork.MarkerClearance(around: userLocation, in: mapRect, size: mapSize)
        let stopLibrary = navigation.stopLibrary
        let preview = network.preview(in: mapRect, clearance: clearance) { id in
            guard let stop = stopLibrary.byID[id] else { return false }
            return !stop.isTerminus && stop.numberedRoutes.count > 1
        }
        mapPreview = preview
        let viewport = NearbyLineViewport(rect: mapRect, width: mapSize.width,
                                          libraryRevision: navigation.libraryRevision,
                                          chipRoutes: Set(preview.markers.map(\.route.id)))
        guard viewport != nearbyLineViewport else { return }
        nearbyLineViewport = viewport
        // Keep some linework outside the current frame so small camera changes do not expose blank edges.
        let padded = mapRect.insetBy(dx: -mapRect.width * 0.2, dy: -mapRect.height * 0.2)
        nearbyMapLines = network.nearbyLines(in: padded, width: viewport.width * 1.4,
                                           chipRoutes: viewport.chipRoutes)
    }

    private func stopsNotCoveredByRouteChips(_ markers: [HomeNetwork.RouteMarker]) -> [NetworkMapStop] {
        guard let mapRect, mapSize.width > 0, mapSize.height > 0 else { return mapPreview.stops }
        return mapPreview.stops.filter { stop in
            let stopPoint = MKMapPoint(stop.coordinate)
            return !markers.contains { marker in
                let horizontalDistance = abs(marker.point.x - stopPoint.x) / mapRect.width * mapSize.width
                let verticalDistance = abs(marker.point.y - stopPoint.y) / mapRect.height * mapSize.height
                return horizontalDistance < 36 && verticalDistance < 18
            }
        }
    }

    private func emptyRouteMessage(_ message: LocalizedStringKey) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func updateLocation() {
        guard let userLocation else {
            matches = .init()
            nearbyStops = []
            return
        }
        matches = network.near(userLocation.clCoordinate)
        nearbyStops = navigation.stopLibrary.nearbyStops(from: userLocation)
    }

    private func centreNearbyMap() {
        guard let coordinate = nearbyMapLocation?.clCoordinate ?? mapCity?.coordinate.clCoordinate ?? network.neighborhoodOrigin else { return }
        camera = .camera(MapCamera(centerCoordinate: coordinate, distance: mapDistance ?? 2_200))
    }
}

private enum EmptyDashboardCard {
    case startingRoutes, nearbyStops, recentLines
}

private struct PlannerBrushArrow: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }

        // A tapered curve and an uneven arrowhead give the arrow a painted edge.
        var path = Path()
        path.move(to: point(0.08, 0.06))
        path.addCurve(to: point(0.57, 0.71), control1: point(0.52, 0.05), control2: point(0.63, 0.29))
        path.addQuadCurve(to: point(0.77, 0.54), control: point(0.69, 0.56))
        path.addQuadCurve(to: point(0.80, 0.62), control: point(0.85, 0.53))
        path.addQuadCurve(to: point(0.52, 0.96), control: point(0.66, 0.77))
        path.addQuadCurve(to: point(0.45, 0.94), control: point(0.48, 1.01))
        path.addQuadCurve(to: point(0.29, 0.61), control: point(0.36, 0.77))
        path.addQuadCurve(to: point(0.35, 0.57), control: point(0.26, 0.54))
        path.addQuadCurve(to: point(0.44, 0.72), control: point(0.40, 0.62))
        path.addCurve(to: point(0.08, 0.11), control1: point(0.51, 0.33), control2: point(0.41, 0.17))
        path.addQuadCurve(to: point(0.08, 0.06), control: point(0.02, 0.08))
        path.closeSubpath()
        return path
    }
}

private struct HomeBlueDot: View {
    var body: some View {
        Circle()
            .fill(Color.blue.opacity(0.2))
            .frame(width: 26, height: 26)
            .overlay {
                Circle()
                    .fill(.blue)
                    .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                    .frame(width: 16, height: 16)
            }
            .accessibilityLabel("Current location")
            .allowsHitTesting(false)
    }
}

private struct HomeCard<Accessory: View, Content: View>: View {
    let title: String
    let compact: Bool
    let accessory: Accessory
    let content: Content

    init(_ title: String, compact: Bool, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.compact = compact
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            HStack {
                HomeCardTitle(title, compact: compact)
                Spacer(minLength: 4)
                accessory
            }
            content
        }
        .modifier(HomeCardSurface(compact: compact))
    }
}

private struct HomeCardTitle: View {
    let title: String
    let compact: Bool

    init(_ title: String, compact: Bool) {
        self.title = title
        self.compact = compact
    }

    var body: some View {
        Text(title)
            .font((compact ? Font.title3 : .title).bold())
            .accessibilityAddTraits(.isHeader)
    }
}

private struct HomeCardSurface: ViewModifier {
    let compact: Bool

    func body(content: Content) -> some View {
        content
        .padding(.horizontal, homeHorizontalPadding)
        .padding(.vertical, compact ? 5 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
    }
}

struct RouteActionSurface: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 44, minHeight: 44)
            .background(prominent ? Color.accentColor : Color.accentColor.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .contentShape(Rectangle())
    }
}

struct RouteFact: View {
    let value: Text
    let icon: String
    let name: LocalizedStringKey

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            value
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityValue(value)
    }
}

private struct StartHereRow: View {
    let match: HomeNetwork.Start
    let navigation: AppNavigation
    var onAction: ((@escaping () -> Void) -> Void)?
    @State private var showsDirections = false

    var body: some View {
        let direction = match.directions[0]
        routeRow(direction)
        .popover(isPresented: $showsDirections) {
            HomeRouteActions(route: match.route, directions: match.directions, navigation: navigation, onAction: onAction)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func routeRow(_ direction: HomeNetwork.Direction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                RouteNumberChip(number: match.route.routeNumber, color: match.route.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(match.route.name)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    Text("\(Text("→ ").bold()) \(direction.destination)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                actions
                    .fixedSize(horizontal: true, vertical: false)
            }
            routeFacts(direction.stats)
        }
    }

    private func routeFacts(_ stats: HomeNetwork.RouteStats) -> some View {
        HStack(spacing: 8) {
            if let distance = stats.distanceText {
                RouteFact(value: Text(distance), icon: "ruler", name: "Distance")
            }
            if let duration = stats.travelTimeText {
                RouteFact(value: Text(duration), icon: "clock", name: "Planned duration")
            }
            RouteFact(value: Text("\(stats.intermediateStops) stops"), icon: "mappin.circle", name: "Intermediate stops")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private var actions: some View {
        HStack(spacing: 4) {
            Button {
                if match.directions.count == 1 {
                    perform { navigation.startDrive(match.route, reversed: match.directions[0].reversed) }
                } else {
                    showsDirections = true
                }
            } label: {
                Label("Start", systemImage: "car.fill")
                    .labelStyle(.iconOnly)
                    .modifier(RouteActionSurface(prominent: true))
            }
            .accessibilityLabel("Start Drive")
            .disabled(navigation.isPreparingDrive)
            Button {
                perform { navigation.edit(match.route, reversed: match.directions[0].reversed) }
            } label: {
                Label("Edit", systemImage: "pencil")
                    .labelStyle(.iconOnly)
                    .modifier(RouteActionSurface(prominent: false))
            }
            .accessibilityLabel("Edit Route")
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
    }

    private func perform(_ action: @escaping () -> Void) {
        if let onAction { onAction(action) }
        else { action() }
    }
}

private struct HomeRouteChipGrid: View {
    let title: String
    let routes: [SavedRoute]
    let navigation: AppNavigation
    let showsHistory: Bool
    let maxRows: Int
    let availableWidth: CGFloat
    var compact = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var preferredChipWidth: CGFloat = 48
    @ScaledMetric(relativeTo: .subheadline) private var pointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .caption2) private var compactPointSize: CGFloat = 11
    @State private var overflowRoutes: [SavedRoute] = []
    @State private var showsOverflow = false
    @State private var actionAfterDismissal: (() -> Void)?

    private var columnSpacing: CGFloat { compact ? 3 : 6 }
    private var rowHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 44 : (compact ? 28 : 34) }

    private struct Chip: Identifiable {
        let route: SavedRoute
        let width: CGFloat
        var id: UUID { route.id }
    }

    var body: some View {
        let width = availableWidth
        let (rows, overflowCount) = chipRows(fitting: width)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: columnSpacing) {
                    ForEach(rows[index]) { chip in
                        HomeRouteChip(route: chip.route, navigation: navigation, compact: compact, showsHistory: showsHistory,
                                      chipWidth: chip.width, minimumHeight: rowHeight)
                    }
                    if index == rows.count - 1, overflowCount > 0 {
                        overflowButton(count: overflowCount, width: chipWidth(for: "+\(overflowCount)", fitting: width))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showsOverflow, onDismiss: completeOverflowAction) {
            NavigationStack {
                List(overflowRoutes) { route in
                    HomeRouteChip(route: route, navigation: navigation, showsHistory: showsHistory, showsName: true) { action in
                        actionAfterDismissal = action
                        showsOverflow = false
                    }
                }
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showsOverflow = false } }
                }
            }
            .routeGenerationFooter(navigation) { showsOverflow = false }
        }
    }

    private func chipRows(fitting width: CGFloat) -> (rows: [[Chip]], overflowCount: Int) {
        var rows: [[Chip]] = [[]]
        var rowWidth: CGFloat = 0
        var visibleCount = 0
        for route in routes {
            let chip = Chip(route: route, width: chipWidth(for: route.routeNumber, fitting: width))
            let gap = rowWidth == 0 ? 0 : columnSpacing
            if rowWidth + gap + chip.width > width {
                guard rows.count < maxRows else { break }
                rows.append([chip])
                rowWidth = chip.width
            } else {
                rows[rows.count - 1].append(chip)
                rowWidth += gap + chip.width
            }
            visibleCount += 1
        }

        // Make room for the overflow button in the last row while preserving the route order.
        var overflowCount = routes.count - visibleCount
        let lastRow = rows.count - 1
        while overflowCount > 0,
              rowWidth + (rowWidth == 0 ? 0 : columnSpacing) + chipWidth(for: "+\(overflowCount)", fitting: width) > width,
              let removed = rows[lastRow].popLast() {
            rowWidth = rows[lastRow].isEmpty ? 0 : rowWidth - removed.width - columnSpacing
            overflowCount += 1
        }
        return (rows, overflowCount)
    }

    private func chipWidth(for number: String, fitting width: CGFloat) -> CGFloat {
        let fontSize = compact ? compactPointSize : pointSize
        let minimum = compact ? (dynamicTypeSize.isAccessibilitySize ? 44 : 22) : preferredChipWidth
        return min(width, max(minimum, RouteNumberChip.preferredWidth(for: number, pointSize: fontSize, compact: compact)))
    }

    private func overflowButton(count: Int, width: CGFloat) -> some View {
        Button {
            overflowRoutes = Array(routes.suffix(count))
            showsOverflow = true
        } label: {
            Text("+\(count)")
                .font(Font(RouteNumberChip.font(at: compact ? compactPointSize : pointSize)))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width)
                .frame(minHeight: compact ? 16 : 27)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                .frame(minHeight: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityLabel("Show \(count) more routes")
    }

    private func completeOverflowAction() {
        let action = actionAfterDismissal
        actionAfterDismissal = nil
        action?()
    }
}

struct HomeRouteChip: View {
    let route: SavedRoute
    let navigation: AppNavigation
    var compact = false
    var mapNumber: String?
    var showsHistory = false
    var chipWidth: CGFloat?
    var minimumHeight: CGFloat?
    var showsName = false
    var onAction: ((@escaping () -> Void) -> Void)?
    @State private var showsActions = false

    var body: some View {
        Button {
            showsActions = true
        } label: {
            HStack(spacing: 8) {
                RouteNumberChip(number: mapNumber ?? route.routeNumber, color: route.color, compact: compact)
                if showsName {
                    Text(route.name).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
            }
            .frame(width: chipWidth)
            .frame(minHeight: minimumHeight ?? (compact ? 26 : 44))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Route \(route.routeNumber), \(route.name)")
        .popover(isPresented: $showsActions) {
            HomeRouteActions(route: route, directions: HomeNetwork.directions(for: route), navigation: navigation,
                             showsHistory: showsHistory, onAction: onAction)
                .presentationCompactAdaptation(.popover)
        }
    }
}

private struct HomeStopMarker: View {
    let entry: StopLibraryEntry
    let number: String
    let name: String
    let navigation: AppNavigation
    let pillRotation: Angle
    @State private var showsStop = false
    @State private var routeAction: (() -> Void)?

    var body: some View {
        Button {
            showsStop = true
        } label: {
            HomeStopDot(isTerminus: entry.isTerminus, isInterchange: entry.numberedRoutes.count > 1,
                        pillRotation: pillRotation)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop \(number), \(name)")
        .popover(isPresented: $showsStop) {
            VStack(alignment: .leading, spacing: 8) {
                Text("🚏 #\(number) - \(name)").font(.headline)
                if !entry.numberedRoutes.isEmpty {
                    ViewThatFits(in: .vertical) {
                        chips
                        ScrollView { chips }.frame(height: 160)
                    }
                    .frame(maxHeight: 180, alignment: .topLeading)
                }
            }
            .padding(14)
            .frame(idealWidth: 260, maxWidth: 310, alignment: .leading)
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                let action = routeAction
                routeAction = nil
                action?()
            }
        }
    }

    private var chips: some View {
        RouteChipRows {
            ForEach(entry.numberedRoutes) { route in
                HomeRouteChip(route: route, navigation: navigation, compact: true) { action in
                    routeAction = action
                    showsStop = false
                }
            }
        }
    }
}

private struct HomeStopDot: View {
    let isTerminus: Bool
    var isInterchange = false
    var pillRotation = Angle.zero

    var body: some View {
        Capsule()
            .fill(.white)
            .strokeBorder(.black, lineWidth: 1.5)
            .frame(width: isTerminus || isInterchange ? 11 : 6, height: isTerminus ? 11 : 6)
            .rotationEffect(pillRotation)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

private struct HomeRouteActions: View {
    let route: SavedRoute
    let directions: [HomeNetwork.Direction]
    let navigation: AppNavigation
    var showsHistory = false
    var onAction: ((@escaping () -> Void) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var selectedAction: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                RouteNumberChip(number: route.routeNumber, color: route.color)
                Text(route.name).font(.headline)
            }
            .padding(.bottom, 9)
            ForEach(directions) { direction in
                Divider()
                Button {
                    selectedAction = { navigation.startDrive(route, reversed: direction.reversed) }
                    dismiss()
                } label: {
                    action("Start Drive to \(direction.destination)", icon: "car.fill")
                }
                .disabled(navigation.isPreparingDrive)
            }
            Divider()
            Button {
                selectedAction = { navigation.edit(route, reversed: directions.first?.reversed == true) }
                dismiss()
            } label: {
                action("Edit Route", icon: "pencil")
            }
            if showsHistory {
                Divider()
                Button {
                    selectedAction = { navigation.openTripHistory(for: route) }
                    dismiss()
                } label: {
                    action("Trip History", icon: "clock.arrow.circlepath")
                }
            }
        }
        .buttonStyle(.plain)
        .padding(14)
        .frame(idealWidth: 260, maxWidth: 310)
        .onDisappear {
            guard let action = selectedAction else { return }
            selectedAction = nil
            if let onAction { onAction(action) }
            else { action() }
        }
    }

    private func action(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 20)
            Text(title).font(.subheadline.weight(.medium))
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct RouteNumberChip: View {
    let number: String
    let color: SavedRouteColor
    var compact = false
    @ScaledMetric(relativeTo: .subheadline) private var pointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .caption2) private var compactPointSize: CGFloat = 11

    private static let horizontalPadding: CGFloat = 8

    static func font(at pointSize: CGFloat) -> UIFont {
        .monospacedDigitSystemFont(ofSize: pointSize, weight: .bold)
    }

    static func preferredWidth(for number: String, pointSize: CGFloat, compact: Bool = false) -> CGFloat {
        let text = (number.isEmpty ? "—" : number) as NSString
        return ceil(text.size(withAttributes: [.font: font(at: pointSize)]).width) + 2 * (compact ? 5 : horizontalPadding)
    }

    private var badgeTextColor: Color {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return luminance > 0.179 ? .black : .white
    }

    var body: some View {
        Text(verbatim: number.isEmpty ? "—" : number)
            .font(Font(Self.font(at: compact ? compactPointSize : pointSize)))
            .lineLimit(nil)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, compact ? 5 : Self.horizontalPadding)
            .frame(minWidth: compact ? 22 : 40, minHeight: compact ? 16 : 27)
            .foregroundStyle(badgeTextColor)
            .background(color.swiftUIColor, in: RoundedRectangle(cornerRadius: 5))
            .layoutPriority(1)
    }
}

struct NetworkMapStop: Identifiable {
    enum ID: Hashable {
        case identity(Int64)
        case position(GeoCoordinate)
    }

    let coordinate: CLLocationCoordinate2D
    var stopIdentityID: Int64? = nil
    var isTerminus = false
    var isInterchange = false
    var pillRotation: Angle?

    var id: ID { stopIdentityID.map(ID.identity) ?? .position(roundedPosition) }

    /// Keep deduplicating same-position stops that have no shared identity.
    var roundedPosition: GeoCoordinate {
        GeoCoordinate(latitude: (coordinate.latitude * 100_000).rounded() / 100_000,
                      longitude: (coordinate.longitude * 100_000).rounded() / 100_000)
    }
}

struct NetworkStopSchematic: View {
    let isTerminus: Bool
    let isInterchange: Bool
    var rotation = Angle.zero
    var isSelected = false

    var body: some View {
        Capsule()
            .fill(.white)
            .strokeBorder(.black, lineWidth: 1.5)
            .frame(width: isTerminus || isInterchange ? 17 : 9, height: isTerminus ? 17 : 9)
            .background {
                if isSelected {
                    Capsule().strokeBorder(Color.accentColor, lineWidth: 2).padding(-2)
                }
            }
            .rotationEffect(rotation)
    }
}

struct HomeNetwork {
    struct RouteStats {
        let distance: Double
        let travelTime: TimeInterval?
        let intermediateStops: Int

        var distanceText: String? {
            guard distance.isFinite, distance > 0 else { return nil }
            return distance < 1_000 ? "\(Int(distance.rounded())) m"
                : "\((distance / 1_000).formatted(.number.precision(.fractionLength(1)))) km"
        }

        var travelTimeText: String? {
            guard let travelTime, travelTime > 0,
                  let roundedMinutes = Int(exactly: (travelTime / 60).rounded()) else { return nil }
            let minutes = max(1, roundedMinutes)
            return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
        }
    }

    struct Direction: Identifiable {
        let reversed: Bool
        let destination: String
        let origin: CLLocationCoordinate2D
        let points: [MKMapPoint]
        let stops: [NetworkMapStop]
        let stats: RouteStats
        var id: Bool { reversed }
    }

    struct Start: Identifiable {
        let route: SavedRoute
        let directions: [Direction]
        var id: UUID { route.id }
    }

    struct Matches {
        var starts: [Start] = []
        var nearby: [Start] = []
    }

    struct RouteMarker: Identifiable {
        let route: SavedRoute
        let point: MKMapPoint
        var number: String?
        var id: String { "\(route.id)-\(point.x)-\(point.y)" }
    }

    struct MarkerClearance {
        private let location: MKMapPoint
        private let horizontal: Double
        private let vertical: Double

        init?(around coordinate: GeoCoordinate?, in rect: MKMapRect, size: CGSize) {
            guard let coordinate, CLLocationCoordinate2DIsValid(coordinate.clCoordinate),
                  rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0,
                  size.width > 0, size.height > 0 else { return nil }
            location = MKMapPoint(coordinate.clCoordinate)
            // Keep a 60-point-wide badge and its tap area clear of the 26-point dot.
            horizontal = rect.width / Double(size.width) * 50
            vertical = rect.height / Double(size.height) * 32
        }

        func allows(_ point: MKMapPoint) -> Bool {
            let dx = abs(point.x - location.x)
            let wrappedX = min(dx, abs(MKMapRect.world.width - dx))
            return wrappedX >= horizontal || abs(point.y - location.y) >= vertical
        }
    }

    struct Preview {
        var routeCount = 0
        var stops: [NetworkMapStop] = []
        var markers: [RouteMarker] = []
    }

    private let familyMembers: [SavedRoute]
    private let routes: [(route: SavedRoute, directions: [Direction])]
    var neighborhoodOrigin: CLLocationCoordinate2D? { routes.first(where: { !$0.directions.isEmpty })?.directions.first?.origin }

    init(routes: [SavedRoute]) {
        let indexed = routes.map { (route: $0, directions: Self.directions(for: $0)) }
        familyMembers = Dictionary(grouping: routes, by: \.familyKey).values.filter { $0.count > 1 }.flatMap { $0 }
        self.routes = indexed
    }

    func nearbyLines(in rect: MKMapRect, width: CGFloat, chipRoutes: Set<UUID>) -> [LibraryMapLayout.Line] {
        LibraryMapLayout.make(routes: routes.map(\.route), visibleRect: rect, width: Double(width),
                              selectedID: nil, nearbyChipRoutes: chipRoutes)
    }

    static func directions(for route: SavedRoute) -> [Direction] {
        func make(_ direction: SavedRouteDirection, reversed: Bool) -> Direction? {
            guard direction.waypoints.count >= 2, let first = direction.waypoints.first else { return nil }
            let origin = CLLocationCoordinate2D(latitude: first.latitude, longitude: first.longitude)
            guard CLLocationCoordinate2DIsValid(origin) else { return nil }
            let points = direction.polyline.compactMap { point -> MKMapPoint? in
                let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                return CLLocationCoordinate2DIsValid(coordinate) ? MKMapPoint(coordinate) : nil
            }
            let stops = direction.waypoints.enumerated().compactMap { index, stop -> NetworkMapStop? in
                let coordinate = stop.stopLink.identity?.coordinate.clCoordinate
                    ?? CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)
                guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
                return NetworkMapStop(coordinate: coordinate, stopIdentityID: stop.stopIdentityID,
                                      isTerminus: index == direction.waypoints.count - 1)
            }
            let legCount = direction.waypoints.count - 1
            let savedDistance = Self.completeTotal(direction.drivingLegs.map(\.distance), expected: legCount)
            let distance = savedDistance ?? zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
            let stats = RouteStats(distance: distance, travelTime: direction.plannedDuration, intermediateStops: max(0, legCount - 1))
            return Direction(reversed: reversed, destination: direction.waypoints.last?.title ?? "Destination",
                             origin: origin, points: points, stops: stops, stats: stats)
        }
        return [make(route.forwardDirection, reversed: false),
                route.reverseDirection.flatMap { make($0, reversed: true) }].compactMap { $0 }
    }

    private static func completeTotal(_ values: [Double], expected: Int) -> Double? {
        guard values.count == expected, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let total = values.reduce(0, +)
        return total.isFinite && total > 0 ? total : nil
    }

    func preview(in rect: MKMapRect, clearance: MarkerClearance? = nil,
                 isInterchange: (Int64) -> Bool = { _ in false }) -> Preview {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return Preview() }
        let markerArea = rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.09)
        var result = Preview()
        var stopIndices: [NetworkMapStop.ID: Int] = [:]

        for (index, entry) in routes.enumerated() {
            var candidates: [MKMapPoint] = []
            for direction in entry.directions {
                let points = LibraryMapLayout.labelCandidates(direction.points, rect: rect,
                    spacing: rect.width * 0.23, phase: Double(index % 4) * 0.25)
                candidates.append(contentsOf: points)
                for var stop in direction.stops where rect.contains(MKMapPoint(stop.coordinate)) {
                    let existing = stopIndices[stop.id]
                    if let id = stop.stopIdentityID, isInterchange(id),
                       existing.flatMap({ result.stops[$0].pillRotation }) == nil {
                        stop.pillRotation = LibraryMapLayout.stopPillRotation(at: stop.coordinate, paths: [direction.points])
                    }
                    if let index = existing {
                        if stop.isTerminus { result.stops[index].isTerminus = true }
                        if let rotation = stop.pillRotation { result.stops[index].pillRotation = rotation }
                    } else {
                        stopIndices[stop.id] = result.stops.count
                        result.stops.append(stop)
                    }
                }
            }
            guard !candidates.isEmpty else { continue }
            result.routeCount += 1
            // Keep one compact label per visible route where there is room for it.
            if let point = candidates.first(where: { point in
                markerArea.contains(point) &&
                    (clearance?.allows(point) ?? true) &&
                    !(point.x < rect.minX + rect.width * 0.38 && point.y < rect.minY + rect.height * 0.24) &&
                    !result.markers.contains(where: {
                        abs($0.point.x - point.x) < rect.width * 0.16 &&
                            abs($0.point.y - point.y) < rect.height * 0.24
                    })
            }) {
                result.markers.append(RouteMarker(route: entry.route, point: point))
            }
        }
        if !familyMembers.isEmpty {
            let ids = Set(familyMembers.map(\.id))
            result.markers.removeAll { ids.contains($0.route.id) }
            let layout = LibraryMapLayout.make(routes: familyMembers, visibleRect: rect, width: 400, selectedID: nil)
            for line in layout {
                for shield in line.labels where markerArea.contains(shield.point) && clearance?.allows(shield.point) != false {
                    let point = shield.point
                    guard !(point.x < rect.minX + rect.width * 0.38 && point.y < rect.minY + rect.height * 0.24),
                          !result.markers.contains(where: {
                              abs($0.point.x - point.x) < rect.width * 0.16 &&
                              abs($0.point.y - point.y) < rect.height * 0.24
                          }) else { continue }
                    result.markers.append(RouteMarker(route: line.route, point: point, number: shield.number))
                }
            }
        }
        let linkedPositions = Set(result.stops.filter { $0.stopIdentityID != nil }.map(\.roundedPosition))
        result.stops.removeAll { $0.stopIdentityID == nil && linkedPositions.contains($0.roundedPosition) }
        return result
    }

    func near(_ coordinate: CLLocationCoordinate2D) -> Matches {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return .init() }
        let here = MKMapPoint(coordinate)
        let radius = 1_000 * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        var starting: [(entry: Start, distance: Double)] = []
        var passing: [(entry: Start, distance: Double)] = []
        for entry in routes {
            let origins = entry.directions.map { (direction: $0, distance: here.distance(to: MKMapPoint($0.origin))) }
                .filter { $0.distance <= 100 }.sorted { $0.distance < $1.distance }
            if let nearest = origins.first {
                starting.append((Start(route: entry.route, directions: origins.map(\.direction)), nearest.distance))
            }
            let directions = entry.directions.compactMap { direction -> (direction: Direction, distance: Double)? in
                let distance = LibraryMapLayout.distanceSquared(from: here, to: direction.points, within: radius)
                return distance.map { (direction, $0) }
            }.sorted { $0.distance < $1.distance }
            if let nearest = directions.first {
                passing.append((Start(route: entry.route, directions: directions.map(\.direction)), nearest.distance))
            }
        }
        return Matches(starts: starting.sorted { $0.distance < $1.distance }.map(\.entry),
                       nearby: passing.sorted { $0.distance < $1.distance }.map(\.entry))
    }
}
