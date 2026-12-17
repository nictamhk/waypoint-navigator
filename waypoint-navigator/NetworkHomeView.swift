import CoreLocation
import MapKit
import NavigationCore
import SwiftUI
import UIKit

private let homeHorizontalPadding: CGFloat = 12

struct NetworkHomeView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager
    @State private var network = HomeNetwork(routes: [])
    @State private var matches = HomeNetwork.Matches()
    @State private var camera: MapCameraPosition = .automatic
    @State private var mapDistance: CLLocationDistance?
    @State private var mapRect: MKMapRect?
    @State private var mapSize: CGSize = .zero
    @State private var mapUserLocation: GeoCoordinate?
    @State private var mapPreview = HomeNetwork.Preview()
    @State private var lastDrive: TripHistorySummary?
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .caption2) private var mapChipPointSize: CGFloat = 11
    @AppStorage(DrivePreferences.bilingualNamesKey) private var translatesNames = true
    @AppStorage(DrivePreferences.driverKey) private var driver = DrivePreferences.defaultDriver
    @AppStorage(OnboardingCity.preferenceKey) private var cityID = ""
    @State private var nearbyStops: [StopLibraryEntry] = []
    @State private var showsAllNearbyStops = false
    @State private var showsAllStarts = false
    @State private var routeActionAfterDismissal: (() -> Void)?

    private var userLocation: GeoCoordinate? {
        guard locationManager.isAuthorized, let location = locationManager.userCoordinate else { return nil }
        return GeoCoordinate(location)
    }

    private var blueDotLocation: GeoCoordinate? {
        guard locationManager.isAuthorized else { return nil }
        return mapUserLocation ?? userLocation
    }

    private var nearbyMapLocation: GeoCoordinate? { userLocation ?? blueDotLocation }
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

    var body: some View {
        GeometryReader { viewport in
            let horizontalInset: CGFloat = 16
            let chipWidth = max(1, viewport.size.width - 2 * (horizontalInset + homeHorizontalPadding))

            ViewThatFits(in: .vertical) {
                dashboard(mapHeight: 180, routesLimit: 3, stopsLimit: 2, chipRows: 2, chipWidth: chipWidth, compact: false)
                dashboard(mapHeight: 150, routesLimit: 2, stopsLimit: 2, chipRows: 1, chipWidth: chipWidth, compact: true)
                dashboard(mapHeight: 120, routesLimit: 2, stopsLimit: 1, chipRows: 1, chipWidth: chipWidth, compact: true)
                dashboard(mapHeight: 80, routesLimit: 1, stopsLimit: 1, chipRows: 1, chipWidth: chipWidth, compact: true)
                dashboard(mapHeight: 56, routesLimit: 1, stopsLimit: 0, chipRows: 1, chipWidth: chipWidth, compact: true)
                dashboard(mapHeight: nil, routesLimit: 1, stopsLimit: 0, chipRows: 1, chipWidth: chipWidth, compact: true)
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
        .onChange(of: userLocation) { _, _ in updateLocation() }
        .onChange(of: blueDotLocation) { _, _ in refreshMapPreview() }
        .onChange(of: mapCity?.id) { _, _ in centreNearbyMap() }
        .onChange(of: nearbyMapLocation, initial: true) { _, location in
            if location == nil { mapUserLocation = nil }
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
        .overlay(alignment: .topTrailing) {
            if navigation.isPreparingDrive && navigation.tab == .home {
                ProgressView("Preparing drive…")
                    .font(.caption)
                    .padding(10)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
            }
        }
    }

    private func dashboard(mapHeight: CGFloat?, routesLimit: Int, stopsLimit: Int, chipRows: Int,
                           chipWidth: CGFloat, compact: Bool) -> some View {
        let routes = localRoutes
        let visibleRoutes = routes.prefix(routesLimit)
        let stopRows = nearbyStops.prefix(stopsLimit)
        var represented = Set(visibleRoutes.map { $0.route.routeNumber.lowercased() })
        represented.formUnion(stopRows.flatMap { $0.numberedRoutes.map { $0.routeNumber.lowercased() } })
        if mapHeight != nil { represented.formUnion(visibleMapChips.map { $0.route.routeNumber.lowercased() }) }
        if let lastDrive { represented.insert(lastDrive.number.lowercased()) }
        let recent = navigation.recentRoutes
        let uniqueRecent = recent.filter { !represented.contains($0.routeNumber.lowercased()) }
        let repeatedRecent = recent.filter { represented.contains($0.routeNumber.lowercased()) }
        return VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(greeting)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                AppPageTitle("Where are we going today?")
            }
            if let mapHeight { networkCard(mapHeight: mapHeight) }
            homeActions
            locationBanner(compact: compact)
            if let drive = navigation.activeDrive, drive.session.isDriving {
                activeDriveCard(number: drive.identity.number, name: drive.identity.name, color: drive.identity.color,
                                nextStopLabel: drive.nextStopLabel, interrupted: false, compact: compact)
            } else if let drive = navigation.interruptedDrive {
                activeDriveCard(number: drive.number, name: drive.context.identity.name, color: drive.context.identity.color,
                                nextStopLabel: interruptedDriveLabel(drive), interrupted: true, compact: compact)
            }
            libraryErrorMessage
            localRoutesCard(routes, limit: routesLimit, compact: compact)
            if stopsLimit > 0 { nearbyStopsCard(limit: stopsLimit, chipWidth: chipWidth, compact: compact) }
            routeChips("Recent", routes: uniqueRecent + repeatedRecent, emptyMessage: "No recent routes.",
                       maxRows: chipRows, width: chipWidth, compact: compact, showsHistory: true)
            if let lastDrive, let completedAt = lastDrive.endedAt {
                lastDriveCard(lastDrive, completedAt: completedAt, compact: compact)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reloadLastDrive() {
        lastDrive = try? TripHistoryStore.local.latestCompletedTrip()
    }

    private func lastDriveCard(_ trip: TripHistorySummary, completedAt: Date, compact: Bool) -> some View {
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
                            Text(completedAt.formatted(date: .abbreviated, time: .shortened))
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
        guard let progress = drive.progress else { return "Waiting for route position" }
        let stops = drive.snapshot.stops
        guard let stop = stops.first(where: { $0.id == drive.checkpoint?.activeStopoverID })
            ?? stops.first(where: { $0.chainage > progress + 1 }) ?? stops.last,
            drive.snapshot.waypoints.indices.contains(stop.index) else { return "Waiting for route position" }
        let name = drive.snapshot.waypoints[stop.index].name.historyDisplayName ?? "Stop"
        return "Last known next stop: \(name)"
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

    private var visibleMapChips: [HomeNetwork.RouteMarker] {
        let clearance = mapRect.flatMap { HomeNetwork.MarkerClearance(around: blueDotLocation, in: $0, size: mapSize) }
        return mapPreview.markers.filter { clearance?.allows($0.point) ?? (blueDotLocation == nil) }
    }

    private func networkCard(mapHeight: CGFloat) -> some View {
        let markers = visibleMapChips
        let visibleStops = stopsNotCoveredByRouteChips(markers)
        let routes = mapPreview.routeCount == 1 ? "1 route" : "\(mapPreview.routeCount) routes"
        let stopCount = Set(visibleStops.flatMap { mapPreview.stopIdentitiesByPosition[$0.id] ?? [] }).count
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
            } else {
                nearbyMap(markers: markers, stops: visibleStops)
                    .frame(height: mapHeight)
            }
            Text("\(routes) | \(stops) in view")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .overlay(alignment: .topLeading) {
            Text("Nearby Network")
                .font(.subheadline.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .padding(6)
                .allowsHitTesting(false)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }

    private func nearbyMap(markers: [HomeNetwork.RouteMarker], stops: [NetworkMapStop]) -> some View {
        MapReader { proxy in
            Map(position: $camera, bounds: nearbyMapBounds,
                interactionModes: nearbyMapLocation == nil ? [.pan, .zoom] : .zoom) {
                ForEach(network.lines) { line in
                    MapPolyline(coordinates: line.points.map(\.coordinate))
                        .stroke(line.color.swiftUIColor, lineWidth: 3)
                }
                ForEach(stops) { stop in
                    Annotation("", coordinate: stop.coordinate) {
                        if let id = stop.stopIdentityID, let entry = navigation.stopLibrary.byID[id] {
                            let number = entry.identity.number(stopCount: navigation.stopLibrary.entries.count)
                            let name = entry.displayName(language: locale.language.languageCode?.identifier ?? "en",
                                                         translates: translatesNames)
                            HomeStopMarker(entry: entry, number: number, name: name, navigation: navigation)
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
                UserAnnotation { location in
                    HomeBlueDot()
                        .onChange(of: location.location.map { GeoCoordinate($0.coordinate) }, initial: true) { _, coordinate in
                            mapUserLocation = coordinate
                        }
                }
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
            .onMapCameraChange(frequency: .continuous) { context in
                mapRect = context.rect
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                mapRect = context.rect
                mapDistance = context.camera.distance
                refreshMapPreview()
            }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                mapSize = size
                refreshMapPreview()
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
    
    private var homeActions: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Route Library", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                       action: navigation.openRouteSearch)
                Button("Stop Library", systemImage: "bus", action: navigation.openStopLibrary)
            } label: {
                homeActionLabel("Find a Route", icon: "magnifyingglass", prominent: true)
            }

            Menu {
                Button("Manual", systemImage: "hand.draw") {
                    navigation.openPlanner(mode: .manual)
                }
                Button("Automatic", systemImage: "wand.and.rays") {
                    navigation.openPlanner(mode: .automatic)
                }
            } label: {
                homeActionLabel("Build a Route", icon: "point.topleft.down.to.point.bottomright.curvepath", prominent: false)
            }
            .accessibilityHint("Choose Manual or Automatic route building")
        }
        .buttonStyle(.plain)
    }

    private func homeActionLabel(_ title: LocalizedStringKey, icon: String, prominent: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.title3.weight(.semibold)) // was .subheadline
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .modifier(RouteActionSurface(prominent: prominent))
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
            if navigation.routes.isEmpty && navigation.libraryError == nil {
                emptyRouteMessage("No routes start near your location. Create one now!")
                Button("Build a Route") { navigation.openPlanner(mode: .manual) }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
            } else if routes.isEmpty {
                emptyRouteMessage(nearbyEmptyMessage)
            } else {
                ForEach(visibleRoutes) { route in
                    StartHereRow(match: route, navigation: navigation)
                    if route.id != visibleRoutes.last?.id { Divider() }
                }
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

    private var nearbyStopsEmptyMessage: LocalizedStringKey {
        userLocation == nil ? "Current location unavailable." : "No stops within 200 m."
    }

    private func nearbyStopsCard(limit: Int, chipWidth: CGFloat, compact: Bool) -> some View {
        let visibleStops = nearbyStops.prefix(limit)
        return HomeCard("Nearby Stops", compact: compact, accessory: {
            if nearbyStops.count > limit {
                Button("Show \(nearbyStops.count - limit) more", systemImage: "chevron.right") {
                    showsAllNearbyStops = true
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }) {
            if nearbyStops.isEmpty {
                emptyRouteMessage(nearbyStopsEmptyMessage)
            } else {
                ForEach(visibleStops) { stop in
                    VStack(alignment: .leading, spacing: 2) {
                        nearbyStopName(stop)
                        if !stop.numberedRoutes.isEmpty {
                            HomeRouteChipGrid(title: "Routes serving stop \(stop.identity.number(stopCount: navigation.stopLibrary.entries.count))",
                                              routes: stop.numberedRoutes, navigation: navigation, showsHistory: false,
                                              maxRows: 1, availableWidth: chipWidth, compact: true)
                        }
                    }
                    if stop.id != visibleStops.last?.id { Divider() }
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
        NavigationStack {
            List {
                if nearbyStops.isEmpty { emptyRouteMessage(nearbyStopsEmptyMessage) }
                ForEach(nearbyStops) { stop in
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
        let clearance = HomeNetwork.MarkerClearance(around: blueDotLocation, in: mapRect, size: mapSize)
        mapPreview = network.preview(in: mapRect, clearance: clearance)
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

    private var nearbyEmptyMessage: LocalizedStringKey {
        userLocation == nil ? "Current location unavailable." : "No routes pass within 1 km."
    }

    private func routeChips(_ title: String, routes: [SavedRoute], emptyMessage: LocalizedStringKey,
                            maxRows: Int, width: CGFloat, compact: Bool, showsHistory: Bool = false) -> some View {
        HomeCard(title, compact: compact, accessory: { EmptyView() }) {
            if routes.isEmpty {
                emptyRouteMessage(emptyMessage)
            } else {
                HomeRouteChipGrid(title: title, routes: routes, navigation: navigation,
                                  showsHistory: showsHistory, maxRows: maxRows, availableWidth: width)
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
            RouteFact(value: Text(stats.intermediateStops.formatted()), icon: "mappin.circle", name: "Intermediate stops")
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
    @State private var showsStop = false
    @State private var routeAction: (() -> Void)?

    var body: some View {
        Button {
            showsStop = true
        } label: {
            HomeStopDot(isTerminus: entry.isTerminus, isInterchange: entry.numberedRoutes.count > 1)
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

    var body: some View {
        Capsule()
            .fill(.white)
            .strokeBorder(.black, lineWidth: 1.5)
            .frame(width: isTerminus || isInterchange ? 11 : 6, height: isTerminus ? 11 : 6)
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
    let coordinate: CLLocationCoordinate2D
    let color: SavedRouteColor
    var stopIdentityID: Int64? = nil
    var isTerminus = false

    /// Round to about one metre so shared stops get a single dot.
    var id: GeoCoordinate {
        GeoCoordinate(latitude: (coordinate.latitude * 100_000).rounded() / 100_000,
                      longitude: (coordinate.longitude * 100_000).rounded() / 100_000)
    }
}

struct NetworkStopDot: View {
    let color: SavedRouteColor

    var body: some View {
        Circle()
            .fill(.white)
            .overlay { Circle().strokeBorder(color.swiftUIColor, lineWidth: 1.5) }
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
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

    struct Line: Identifiable {
        let id: String
        let color: SavedRouteColor
        let points: [MKMapPoint]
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
        var stopIdentitiesByPosition: [GeoCoordinate: Set<Int64>] = [:]
        var markers: [RouteMarker] = []
    }

    private let familyMembers: [SavedRoute]
    private let routes: [(route: SavedRoute, directions: [Direction])]
    let lines: [Line]
    var neighborhoodOrigin: CLLocationCoordinate2D? { routes.first(where: { !$0.directions.isEmpty })?.directions.first?.origin }

    init(routes: [SavedRoute]) {
        let indexed = routes.map { (route: $0, directions: Self.directions(for: $0)) }
        familyMembers = Dictionary(grouping: routes, by: \.familyKey).values.filter { $0.count > 1 }.flatMap { $0 }
        self.routes = indexed
        lines = indexed.flatMap { entry in
            entry.directions.filter { $0.points.count >= 2 }.map {
                Line(id: "\(entry.route.id)-\($0.reversed)", color: entry.route.color, points: $0.points)
            }
        }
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
                let coordinate = CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)
                guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
                return NetworkMapStop(coordinate: coordinate, color: route.color, stopIdentityID: stop.stopIdentityID,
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

    func preview(in rect: MKMapRect, clearance: MarkerClearance? = nil) -> Preview {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return Preview() }
        let markerArea = rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.09)
        var result = Preview()
        var stopsByPosition: [GeoCoordinate: Int] = [:]

        for (index, entry) in routes.enumerated() {
            var candidates: [MKMapPoint] = []
            for direction in entry.directions {
                let points = LibraryMapLayout.labelCandidates(direction.points, rect: rect,
                    spacing: rect.width * 0.23, phase: Double(index % 4) * 0.25)
                candidates.append(contentsOf: points)
                for stop in direction.stops where rect.contains(MKMapPoint(stop.coordinate)) {
                    if let id = stop.stopIdentityID {
                        result.stopIdentitiesByPosition[stop.id, default: []].insert(id)
                    }
                    if let index = stopsByPosition[stop.id] {
                        if result.stops[index].stopIdentityID == nil, stop.stopIdentityID != nil {
                            result.stops[index] = stop
                        } else if result.stops[index].stopIdentityID == nil, stop.isTerminus {
                            result.stops[index].isTerminus = true
                        }
                    } else {
                        stopsByPosition[stop.id] = result.stops.count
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
