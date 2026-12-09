import CoreLocation
import MapKit
import NavigationCore
import SwiftUI

struct NetworkHomeView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager
    @State private var network = HomeNetwork(routes: [])
    @State private var matches = HomeNetwork.Matches()
    @State private var camera: MapCameraPosition = .automatic
    @State private var hasCentredOnUser = false
    @State private var mapRect: MKMapRect?
    @State private var mapSize: CGSize = .zero
    @State private var mapUserLocation: GeoCoordinate?
    @State private var mapPreview = HomeNetwork.Preview()
    @State private var showsAllStarts = false

    private let startsPreviewLimit = 3

    private var userLocation: GeoCoordinate? {
        guard locationManager.isAuthorized, let location = locationManager.userCoordinate else { return nil }
        return GeoCoordinate(location)
    }

    private var blueDotLocation: GeoCoordinate? {
        guard locationManager.isAuthorized else { return nil }
        return mapUserLocation ?? userLocation
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                AppPageTitle("Waypoint Navigator")
                if let drive = navigation.activeDrive, drive.session.isDriving {
                    activeDriveCard(drive)
                }
                networkCard
                homeActions
                if let error = navigation.libraryError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                startsHereCard
                routeChips("Nearby", routes: matches.nearby,
                           emptyMessage: userLocation == nil ? "Current location unavailable." : "No routes pass within 1 km.")
                routeChips("Recent", routes: navigation.recentRoutes, emptyMessage: "No recent routes.", showsHistory: true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onChange(of: navigation.libraryRevision, initial: true) { _, _ in
            network = HomeNetwork(routes: navigation.routes)
            refreshMapPreview()
            updateLocation()
        }
        .onChange(of: userLocation) { _, _ in updateLocation() }
        .onChange(of: blueDotLocation) { _, _ in refreshMapPreview() }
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

    private func activeDriveCard(_ drive: ActiveDrive) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Drive in progress")
                .font(.caption.bold())
                .foregroundStyle(Color.accentColor)
                .textCase(.uppercase)
            HStack(spacing: 8) {
                RouteNumberChip(number: drive.identity.number, color: drive.identity.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(drive.identity.name).font(.headline).lineLimit(2)
                    Text(drive.nextStopLabel).font(.caption).foregroundStyle(.secondary).lineLimit(2)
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
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
    }

    private var networkCard: some View {
        VStack(spacing: 0) {
            let clearance = mapRect.flatMap { HomeNetwork.MarkerClearance(around: blueDotLocation, in: $0, size: mapSize) }
            let markers = mapPreview.markers.filter { clearance?.allows($0.point) ?? (blueDotLocation == nil) }
            let visibleStops = stopsNotCoveredByRouteChips(markers)
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                ForEach(network.lines) { line in
                    MapPolyline(coordinates: line.points.map(\.coordinate))
                        .stroke(line.color.swiftUIColor, lineWidth: 3)
                }
                ForEach(visibleStops) { stop in
                    Annotation("", coordinate: stop.coordinate) {
                        NetworkStopDot(color: stop.color)
                    }
                }
                ForEach(markers) { marker in
                    Annotation("", coordinate: marker.point.coordinate) {
                        HomeRouteChip(route: marker.route, navigation: navigation, compact: true)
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
            .mapControls { MapUserLocationButton() }
            .onMapCameraChange(frequency: .continuous) { context in
                // Keep the exclusion area current during pan and zoom without rebuilding the network.
                mapRect = context.rect
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                mapRect = context.rect
                refreshMapPreview()
            }
            .frame(height: 120)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                mapSize = size
                refreshMapPreview()
            }
            .overlay(alignment: .topLeading) {
                Text("Nearby network")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
            let routes = mapPreview.routeCount == 1 ? "1 route" : "\(mapPreview.routeCount) routes"
            let stops = visibleStops.count == 1 ? "1 stop" : "\(visibleStops.count) stops"
            Text("\(routes) • \(stops) in view")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 15))
    }

    private var homeActions: some View {
        HStack(spacing: 8) {
            Button(action: navigation.openRouteSearch) {
                homeActionLabel("Find a Route", icon: "magnifyingglass", prominent: true)
            }
            .accessibilityHint("Opens route search with the route number pad and prefix and suffix filters")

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
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .modifier(HomeRouteActionSurface(prominent: prominent))
    }

    private var startsHereCard: some View {
        let starts = matches.starts
        let visibleStarts = showsAllStarts ? starts[...] : starts.prefix(startsPreviewLimit)
        return HomeCard("Starts Here", accessory: {
            if starts.count > startsPreviewLimit {
                Button {
                    showsAllStarts.toggle()
                } label: {
                    Label {
                        if showsAllStarts {
                            Text("Show less")
                        } else {
                            Text("Show \(starts.count - startsPreviewLimit) more")
                        }
                    } icon: {
                        Image(systemName: showsAllStarts ? "chevron.up" : "chevron.down")
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }) {
            if navigation.routes.isEmpty && navigation.libraryError == nil {
                emptyRouteMessage("No routes start near your location. Create one now!")
                Button("Build a Route") {
                    navigation.openPlanner(mode: .manual)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            } else if starts.isEmpty {
                emptyRouteMessage(userLocation == nil ? "Current location unavailable." : "No routes start near your location.")
            } else {
                ForEach(visibleStarts) { start in
                    StartHereRow(match: start, navigation: navigation)
                    if start.id != visibleStarts.last?.id { Divider() }
                }
            }
        }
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

    private func routeChips(_ title: String, routes: [SavedRoute], emptyMessage: LocalizedStringKey,
                            showsHistory: Bool = false) -> some View {
        HomeCard(title, accessory: {
            if showsHistory {
                Button { navigation.openTripHistory() } label: {
                    Label("Trip History", systemImage: "clock.arrow.circlepath")
                }
                .font(.subheadline.weight(.semibold))
            }
        }) {
            if routes.isEmpty {
                emptyRouteMessage(emptyMessage)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(routes) { HomeRouteChip(route: $0, navigation: navigation, showsHistory: showsHistory) }
                    }
                }
                .scrollIndicators(.hidden)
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
            return
        }
        matches = network.near(userLocation.clCoordinate)
        if !hasCentredOnUser && !camera.positionedByUser {
            camera = .region(MKCoordinateRegion(center: userLocation.clCoordinate,
                                               latitudinalMeters: 2_000, longitudinalMeters: 2_000))
            hasCentredOnUser = true
        }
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
    let accessory: Accessory
    let content: Content

    init(_ title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                accessory
            }
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
    }
}

private extension HomeCard where Accessory == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, accessory: { EmptyView() }, content: content)
    }
}

private struct HomeRouteActionSurface: ViewModifier {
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

private struct StartHereRow: View {
    let match: HomeNetwork.Start
    let navigation: AppNavigation
    @State private var showsDirections = false

    var body: some View {
        let direction = match.directions[0]
        routeRow(direction)
        .popover(isPresented: $showsDirections) {
            HomeRouteActions(route: match.route, directions: match.directions, navigation: navigation)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func routeRow(_ direction: HomeNetwork.Direction) -> some View {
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
                routeFacts(direction.stats)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actions
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func routeFacts(_ stats: HomeNetwork.RouteStats) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) { factLabels(stats) }
            VStack(alignment: .leading, spacing: 2) { factLabels(stats) }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func factLabels(_ stats: HomeNetwork.RouteStats) -> some View {
        if let distance = stats.distanceText {
            routeFact(distance, icon: "ruler", name: "Distance")
        }
        if let duration = stats.travelTimeText {
            routeFact(duration, icon: "clock", name: "Planned duration")
        }
        let stops = stats.intermediateStops
        routeFact(stops.formatted(), icon: "mappin.circle", name: "Intermediate stops")
    }

    private func routeFact(_ value: String, icon: String, name: LocalizedStringKey) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            Text(value)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(value))
    }

    private var actions: some View {
        HStack(spacing: 4) {
            Button {
                if match.directions.count == 1 {
                    navigation.startDrive(match.route, reversed: match.directions[0].reversed)
                } else {
                    showsDirections = true
                }
            } label: {
                Label("Start", systemImage: "car.fill")
                    .labelStyle(.iconOnly)
                    .modifier(HomeRouteActionSurface(prominent: true))
            }
            .accessibilityLabel("Start Drive")
            .disabled(navigation.isPreparingDrive)
            Button {
                navigation.edit(match.route, reversed: match.directions[0].reversed)
            } label: {
                Label("Edit", systemImage: "pencil")
                    .labelStyle(.iconOnly)
                    .modifier(HomeRouteActionSurface(prominent: false))
            }
            .accessibilityLabel("Edit Route")
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
    }
}

private struct HomeRouteChip: View {
    let route: SavedRoute
    let navigation: AppNavigation
    var compact = false
    var showsHistory = false
    @State private var showsActions = false

    var body: some View {
        Button {
            showsActions = true
        } label: {
            RouteNumberChip(number: route.routeNumber, color: route.color, compact: compact)
                .frame(minHeight: compact ? 26 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Route \(route.routeNumber), \(route.name)")
        .popover(isPresented: $showsActions) {
            HomeRouteActions(route: route, directions: HomeNetwork.directions(for: route), navigation: navigation,
                             showsHistory: showsHistory)
                .presentationCompactAdaptation(.popover)
        }
    }
}

private struct HomeRouteActions: View {
    let route: SavedRoute
    let directions: [HomeNetwork.Direction]
    let navigation: AppNavigation
    var showsHistory = false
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
            let action = selectedAction
            selectedAction = nil
            action?()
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

    private var badgeTextColor: Color {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return luminance > 0.179 ? .black : .white
    }

    var body: some View {
        Text(number.isEmpty ? "—" : number)
            .font((compact ? Font.caption2 : .subheadline).bold().monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, compact ? 5 : 8)
            .frame(minWidth: compact ? 22 : 40, maxWidth: compact ? 60 : 88, minHeight: compact ? 16 : 27)
            .foregroundStyle(badgeTextColor)
            .background(color.swiftUIColor, in: RoundedRectangle(cornerRadius: 5))
            .fixedSize(horizontal: true, vertical: false)
    }
}

struct NetworkMapStop: Identifiable {
    let coordinate: CLLocationCoordinate2D
    let color: SavedRouteColor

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
        let stops: [GeoCoordinate]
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
        var nearby: [SavedRoute] = []
    }

    struct RouteMarker: Identifiable {
        let route: SavedRoute
        let point: MKMapPoint
        var id: UUID { route.id }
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

    private let routes: [(route: SavedRoute, directions: [Direction])]
    let lines: [Line]

    init(routes: [SavedRoute]) {
        let indexed = routes.map { (route: $0, directions: Self.directions(for: $0)) }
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
            let stops = direction.waypoints.compactMap { stop -> GeoCoordinate? in
                let coordinate = CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude)
                return CLLocationCoordinate2DIsValid(coordinate) ? GeoCoordinate(coordinate) : nil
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
        var seenStops = Set<GeoCoordinate>()

        for (index, entry) in routes.enumerated() {
            var candidates: [MKMapPoint] = []
            for direction in entry.directions {
                let points = LibraryMapLayout.labelCandidates(direction.points, rect: rect,
                    spacing: rect.width * 0.23, phase: Double(index % 4) * 0.25)
                guard !points.isEmpty else { continue }
                candidates.append(contentsOf: points)
                for stop in direction.stops where rect.contains(MKMapPoint(stop.clCoordinate)) {
                    let dot = NetworkMapStop(coordinate: stop.clCoordinate, color: entry.route.color)
                    if seenStops.insert(dot.id).inserted { result.stops.append(dot) }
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
        return result
    }

    func near(_ coordinate: CLLocationCoordinate2D) -> Matches {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return .init() }
        let here = MKMapPoint(coordinate)
        let radius = 1_000 * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        var starting: [(entry: Start, distance: Double)] = []
        var passing: [(route: SavedRoute, distance: Double)] = []
        for entry in routes {
            let origins = entry.directions.map { (direction: $0, distance: here.distance(to: MKMapPoint($0.origin))) }
                .filter { $0.distance <= 100 }.sorted { $0.distance < $1.distance }
            if let nearest = origins.first {
                starting.append((Start(route: entry.route, directions: origins.map(\.direction)), nearest.distance))
            }
            let closest = entry.directions.compactMap {
                LibraryMapLayout.distanceSquared(from: here, to: $0.points, within: radius)
            }.min()
            if let closest { passing.append((entry.route, closest)) }
        }
        return Matches(starts: starting.sorted { $0.distance < $1.distance }.map(\.entry),
                       nearby: passing.sorted { $0.distance < $1.distance }.prefix(3).map(\.route))
    }
}
