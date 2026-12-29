import SwiftUI
import MapKit
import NavigationCore
import UIKit

struct RouteLibraryView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager
    @Environment(\.sizeCategory) private var sizeCategory

    @State private var deleteError: String?
    @State private var routePendingDeletion: SavedRoute?
    @State private var isConfirmingDelete = false
    @State private var mapCamera: MapCameraPosition = .automatic
    @State private var selectedMapRouteID: UUID?
    @State private var pendingMapScrollID: UUID?
    @State private var didFrameInitialMap = false
    @State private var didCentreOnLocation = false
    @State private var visibleMapRect: MKMapRect?
    @State private var mapWidth: CGFloat = 0
    @State private var mapHeading = 0.0
    @State private var mapLayout: [LibraryMapLayout.Line] = []
    @State private var mapStops: [NetworkMapStop] = []
    @State private var familyExpansion: [String: Bool] = [:]
    @State private var query = LibraryRouteQuery()
    @State private var showsNumberPad = false
    @State private var travelStatistics: [UUID: RouteTravelStatistics] = [:]
    @State private var travelStatisticsUnavailable = false

    private let chipHorizontalPadding: CGFloat = 7
    private let chipVerticalPadding: CGFloat = 4

    private var matchingRoutes: [SavedRoute] { navigation.routes.filter(query.matches) }
    private var isNumberPadVisible: Bool { query.mode == .number && showsNumberPad }
    private var noSavedRoutes: some View {
        ContentUnavailableView("No saved routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                               description: Text("Routes you save will appear here."))
    }

    private var isLibraryVisible: Bool {
        navigation.tab == .library && !navigation.showsDrive
    }
    private var isMapVisible: Bool {
        isLibraryVisible && navigation.libraryError == nil && !matchingRoutes.isEmpty
    }

    var body: some View {
        VStack(spacing: 8) {
            LibraryHeader(navigation: navigation)

            Group {
                if let loadError = navigation.libraryError {
                    ContentUnavailableView("Library unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
                } else if navigation.routes.isEmpty && !isNumberPadVisible {
                    noSavedRoutes
                } else {
                    VStack(spacing: 0) {
                        LibrarySearch(routes: navigation.routes, query: $query, showsNumberPad: $showsNumberPad)
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                        if navigation.routes.isEmpty {
                            noSavedRoutes
                                .frame(maxHeight: .infinity)
                        } else if matchingRoutes.isEmpty {
                            ContentUnavailableView.search(text: query.mode == .name ? query.name : query.formattedNumber)
                                .frame(maxHeight: .infinity)
                        } else {
                            ScrollViewReader { list in
                                Group {
                                    if isMapVisible {
                                        MapReader { map in
                                                routeMap(using: map, onSelect: { route in
                                                    familyExpansion[route.familyKey] = true
                                                    pendingMapScrollID = route.id
                                                    selectRoute(route)
                                                    withAnimation(.easeInOut(duration: 0.25)) {
                                                        list.scrollTo(route.familyKey, anchor: .top)
                                                    }
                                                }, onMapSettled: {
                                                    let id = pendingMapScrollID
                                                    pendingMapScrollID = nil
                                                    if let id, !mapCamera.positionedByUser, selectedMapRouteID == id {
                                                        // The new camera can change the ordering of the list.
                                                        Task { @MainActor in
                                                            await Task.yield()
                                                            guard selectedMapRouteID == id else { return }
                                                            list.scrollTo(id, anchor: .top)
                                                        }
                                                    }
                                                })
                                            }
                                    } else {
                                        Color.clear
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                routeList
                                    .frame(minHeight: 80, maxHeight: isNumberPadVisible ? 128 : 270)
                            }
                        }
                        if isNumberPadVisible {
                            LibraryNumberPad(routes: navigation.routes, query: $query) {
                                showsNumberPad = false
                            }
                            .padding(.horizontal)
                            .padding(.bottom, 4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .alert("Delete Route", isPresented: $isConfirmingDelete, presenting: routePendingDeletion) { route in
                Button("Delete", role: .destructive) { delete(route) }
                Button("Cancel", role: .cancel) { routePendingDeletion = nil }
            } message: { route in
                Text("Delete route \(route.routeNumber), \(route.name)? This cannot be undone.")
            }
            .onChange(of: navigation.libraryRevision, initial: true) { _, _ in
                updateVisibleRoutes()
                frameInitialMapIfNeeded()
            }
            .onChange(of: navigation.routeSearchRequestID, initial: true) { _, requestID in
                guard requestID != nil else { return }
                query = LibraryRouteQuery(mode: .number)
                showsNumberPad = true
            }
            .onChange(of: query) { _, _ in
                familyExpansion.removeAll()
                updateVisibleRoutes()
            }
            .onChange(of: locationManager.hasFix && locationManager.isAuthorized) { _, _ in
                frameInitialMapIfNeeded()
            }
            .onChange(of: navigation.tab) { _, tab in
                guard tab == .library else { return }
                didFrameInitialMap = false
                didCentreOnLocation = false
                selectedMapRouteID = nil
                visibleMapRect = nil
                mapCamera = .automatic
                frameInitialMapIfNeeded()
            }
            .onChange(of: isMapVisible, initial: true) { _, visible in
                if visible {
                    frameInitialMapIfNeeded()
                } else {
                    pendingMapScrollID = nil
                    mapLayout = []
                    mapStops = []
                }
            }
            .task(id: isLibraryVisible) {
                if isLibraryVisible { loadTravelStatistics() }
            }
            .onChange(of: navigation.activeDrive?.session.lastReliableProgress != nil) { _, _ in
                if isLibraryVisible { loadTravelStatistics() }
            }
            .onChange(of: navigation.activeHistoryTripID) { _, _ in
                if isLibraryVisible { loadTravelStatistics() }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var routeList: some View {
        let inView = Set(mapLayout.map(\.id))
        let matching = matchingRoutes
        let outside = matching.filter { !inView.contains($0.id) }
        let ordered = matching.filter { inView.contains($0.id) } + outside
        let families = Dictionary(grouping: navigation.routes, by: \.familyKey)
        var seen = Set<String>()
        let keys = ordered.map(\.familyKey).filter { seen.insert($0).inserted }
        let firstOutside = visibleMapRect == nil ? nil : keys.first { key in
            !(families[key] ?? []).contains { inView.contains($0.id) }
        }

        return ScrollView {
            LazyVStack(spacing: 8) {
                if let deleteError {
                    Text(deleteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(keys, id: \.self) { key in
                    if key == firstOutside {
                        Text("Not in view")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                    }
                    if let members = families[key], !members.isEmpty {
                        familyCard(key: key, members: members)
                            .id(key)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func familyCard(key: String, members: [SavedRoute]) -> some View {
        let base = members.first { $0.branchSuffix.isEmpty }
        let branchCount = members.count(where: { !$0.branchSuffix.isEmpty })
        let visibleMembers = members.filter(query.matches)
        let isExpanded = familyExpansion[key] ?? (visibleMembers.count < members.count)

        return VStack(alignment: .leading, spacing: 4) {
            if let base, branchCount == 0 {
                row(for: base)
            } else if let heading = base ?? members.first {
                RouteCardHeading(number: key, color: heading.color, title: Text(heading.name))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    Button {
                        familyExpansion[key] = !isExpanded
                    } label: {
                        Label {
                            familyDisclosureTitle(branchCount: branchCount, hasBase: base != nil)
                        } icon: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        }
                        .frame(minHeight: 36)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
                    Spacer(minLength: 0)
                    if let base {
                        CreateBranchButton { navigation.createBranch(of: base) }
                    }
                }
                if isExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(visibleMembers) { route in
                            row(for: route, memberTitle: memberTitle(for: route, base: base, familyName: heading.name))
                            if route.id != visibleMembers.last?.id { Divider() }
                        }
                    }
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color(uiColor: .separator)).frame(width: 1).allowsHitTesting(false)
                    }
                    .padding(.leading, 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func familyDisclosureTitle(branchCount: Int, hasBase: Bool) -> Text {
        if hasBase { return branchCount == 1 ? Text("Base + 1 branch") : Text("Base + \(branchCount) branches") }
        return branchCount == 1 ? Text("1 branch") : Text("\(branchCount) branches")
    }

    private func memberTitle(for route: SavedRoute, base: SavedRoute?, familyName: String) -> Text {
        if route.id == base?.id { return Text("Base route") }
        if let qualifier = route.branchNames?.forward.trimmingCharacters(in: .whitespacesAndNewlines),
           !qualifier.isEmpty {
            return Text(qualifier)
        }
        if route.name == familyName { return Text("Branch") }
        if !familyName.isEmpty, route.name.hasPrefix(familyName + " ") {
            return Text(route.name.dropFirst(familyName.count).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return Text(route.name)
    }

    private func row(for route: SavedRoute, memberTitle: Text? = nil) -> some View {
        SavedRouteCard(route: route, memberTitle: memberTitle, isSelected: selectedMapRouteID == route.id,
                       travelStatistics: travelStatistics[route.id],
                       travelStatisticsUnavailable: travelStatisticsUnavailable,
                       onHistory: { navigation.openTripHistory(for: route) },
                       onSelect: { selectRoute(route) },
                       onEdit: { navigation.edit(route) },
                       onReverse: { navigation.edit(route, reversed: true) },
                       onDrive: { navigation.startDrive(route, reversed: $0) },
                       onBranch: memberTitle == nil && !RouteNumberParts(route.routeNumber).digits.isEmpty
                           ? { navigation.createBranch(of: route) } : nil,
                       onDelete: { routePendingDeletion = route; isConfirmingDelete = true })
            .id(route.id)
    }

    private func routeMap(using map: MapProxy, onSelect: @escaping (SavedRoute) -> Void,
                          onMapSettled: @escaping () -> Void) -> some View {
        GeometryReader { geometry in
            if geometry.size.height > 1 {
                Map(position: $mapCamera, interactionModes: [.pan, .zoom]) {
                    UserAnnotation()
                    if let selectedLine = mapLayout.first(where: { $0.id == selectedMapRouteID }) {
                        ForEach(selectedLine.polylines.indices, id: \.self) { index in
                            MapPolyline(selectedLine.polylines[index]).stroke(.white.opacity(0.9), lineWidth: 7.2)
                        }
                    }
                    ForEach(orderedMapLines) { line in
                        let selected = selectedMapRouteID == line.id
                        let color = line.route.color.swiftUIColor
                        ForEach(line.polylines.indices, id: \.self) { index in
                            let polyline = line.polylines[index]
                            MapPolyline(polyline)
                                .stroke(color.opacity(selectedMapRouteID == nil || selected ? 1 : 0.55),
                                        lineWidth: LibraryMapLayout.libraryStrokeWidth(selected: selected))
                        }
                    }
                    ForEach(mapStops) { stop in
                        Annotation("", coordinate: stop.coordinate, anchor: .center) {
                            NetworkStopSchematic(isTerminus: stop.isTerminus, isInterchange: stop.isInterchange,
                                                 rotation: stop.pillRotation.map { $0 - .degrees(mapHeading) } ?? .zero)
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                    ForEach(orderedMapLines) { line in
                        ForEach(Array(line.labels.enumerated()), id: \.offset) { _, point in
                            Annotation("", coordinate: point.point.coordinate, anchor: .center) {
                                Button {
                                    onSelect(line.route)
                                } label: {
                                    Text(point.number)
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, chipHorizontalPadding)
                                        .padding(.vertical, chipVerticalPadding)
                                        .background(line.route.color.swiftUIColor, in: RoundedRectangle(cornerRadius: 5))
                                        .overlay(RoundedRectangle(cornerRadius: 5)
                                            .stroke(.white, lineWidth: selectedMapRouteID == line.id ? 2 : 1))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Route \(line.route.routeNumber), \(line.route.name)")
                            }
                        }
                    }
                }
                .mapControls { MapUserLocationButton(); MapScaleView() }
                .onTapGesture { location in
                    guard let coordinate = map.convert(location, from: .local) else { return }
                    // Convert a finger-sized hit radius using the current map zoom.
                    let offset: CGFloat = location.x < geometry.size.width / 2 ? 14 : -14
                    let nearby = CGPoint(x: location.x + offset, y: location.y)
                    guard let nearbyCoordinate = map.convert(nearby, from: .local) else { return }
                    let point = MKMapPoint(coordinate)
                    let edge = MKMapPoint(nearbyCoordinate)
                    let radius = hypot(edge.x - point.x, edge.y - point.y)
                    if let route = LibraryMapLayout.route(near: point, within: radius, in: orderedMapLines) {
                        onSelect(route)
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { context in
                    visibleMapRect = context.rect
                    mapHeading = context.camera.heading
                    mapWidth = geometry.size.width
                    rebuildMapLayout()
                    onMapSettled()
                }
                .onAppear {
                    mapWidth = geometry.size.width
                    if visibleMapRect == nil { visibleMapRect = mapCamera.rect }
                    rebuildMapLayout()
                }
                .onChange(of: geometry.size.width) { _, width in
                    mapWidth = width
                    rebuildMapLayout()
                }
                .onChange(of: sizeCategory) { _, _ in updateMapStops() }
                .overlay(alignment: .topLeading) {
                    if let deleteError {
                        Text(deleteError).font(.caption).foregroundStyle(.red)
                            .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var orderedMapLines: [LibraryMapLayout.Line] {
        mapLayout.filter { $0.id != selectedMapRouteID } + mapLayout.filter { $0.id == selectedMapRouteID }
    }

    private func rebuildMapLayout() {
        guard isMapVisible, mapWidth > 0, let visibleMapRect else { return }
        let routes = matchingRoutes
        mapLayout = LibraryMapLayout.make(routes: routes, visibleRect: visibleMapRect,
                                           width: Double(mapWidth), selectedID: selectedMapRouteID, familyRoutes: navigation.routes)
        updateMapStops()
    }

    private func updateMapStops() {
        guard mapWidth > 0, let visibleMapRect, visibleMapRect.width > 0 else { return }
        let lines = orderedMapLines
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(sizeCategory))
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let font = UIFont.boldSystemFont(ofSize: caption.pointSize)
        let mapUnitsPerPoint = visibleMapRect.width / Double(mapWidth)
        let chipBounds = lines.flatMap(\.labels).map { chip in
            let textWidth = ceil((chip.number as NSString).size(withAttributes: [.font: font]).width)
            let halfWidth = Double(textWidth / 2 + chipHorizontalPadding + 1) * mapUnitsPerPoint
            let halfHeight = Double(ceil(font.lineHeight) / 2 + chipVerticalPadding + 1) * mapUnitsPerPoint
            return MKMapRect(x: chip.point.x - halfWidth, y: chip.point.y - halfHeight,
                             width: 2 * halfWidth, height: 2 * halfHeight)
        }
        let stops = LibraryMapLayout.stops(in: visibleMapRect, lines: lines, library: navigation.stopLibrary)
        // MapKit places each annotation independently. Reserve each chip's footprint before adding stops.
        mapStops = stops.filter { stop in
            let center = MKMapPoint(stop.coordinate)
            let radius = (stop.isTerminus || stop.isInterchange ? 8.5 : 4.5) * mapUnitsPerPoint
            return !chipBounds.contains { $0.insetBy(dx: -radius, dy: -radius).contains(center) }
        }
    }

    private func frameInitialMapIfNeeded() {
        guard isMapVisible, selectedMapRouteID == nil, !mapCamera.positionedByUser else { return }
        if !didCentreOnLocation, locationManager.isAuthorized, let location = locationManager.userCoordinate {
            didCentreOnLocation = true
            didFrameInitialMap = true
            mapCamera = .camera(MapCamera(centerCoordinate: location, distance: 6_000))
        } else if !didFrameInitialMap, let rect = LibraryMapLayout.bounds(of: navigation.routes) {
            didFrameInitialMap = true
            mapCamera = .rect(rect)
        }
    }

    private func selectRoute(_ route: SavedRoute) {
        selectedMapRouteID = route.id
        if let rect = LibraryMapLayout.bounds(of: [route]) {
            withAnimation(.easeInOut(duration: 0.25)) { mapCamera = .rect(rect) }
        }
        rebuildMapLayout()
    }

    private func updateVisibleRoutes() {
        if let id = selectedMapRouteID, !matchingRoutes.contains(where: { $0.id == id }) {
            selectedMapRouteID = nil
            pendingMapScrollID = nil
        }
        rebuildMapLayout()
    }

    private func delete(_ route: SavedRoute) {
        do {
            try navigation.delete(route)
            updateVisibleRoutes()
            routePendingDeletion = nil
            deleteError = nil
        } catch {
            deleteError = "Could not delete route: \(error.localizedDescription)"
            routePendingDeletion = nil
        }
    }

    private func loadTravelStatistics() {
        do {
            travelStatistics = try TripHistoryStore.local.routeStatistics()
            travelStatisticsUnavailable = false
        } catch {
            travelStatisticsUnavailable = true
        }
    }
}

/// Display-only schematic layout. Saved coordinates are never modified.
enum LibraryMapLayout {
    struct Shield { let point: MKMapPoint; let number: String }

    struct Line: Identifiable {
        let route: SavedRoute
        let segments: [[MKMapPoint]]
        let polylines: [MKPolyline]
        var labels: [Shield] = []
        var id: UUID { route.id }

        init(route: SavedRoute, segments: [[MKMapPoint]]) {
            self.route = route
            self.segments = segments
            polylines = segments.map { MKPolyline(points: $0, count: $0.count) }
        }
    }

    static func networkLines(for routes: [SavedRoute]) -> [Line] {
        routes.compactMap { route in
            let paths = [route.polyline, route.reverseDirection?.polyline ?? []]
                .map { validPoints($0) }.filter { $0.count >= 2 }
            return paths.isEmpty ? nil : Line(route: route, segments: paths)
        }
    }

    static func stops(in rect: MKMapRect, lines: [Line], library: StopLibrary) -> [NetworkMapStop] {
        var dots: [NetworkMapStop.ID: NetworkMapStop] = [:]
        var order: [NetworkMapStop.ID] = []
        for line in lines.reversed() {
            for waypoints in [line.route.waypoints, line.route.reverseDirection?.waypoints ?? []] {
                for (index, waypoint) in waypoints.enumerated() {
                    let entry = waypoint.stopIdentityID.flatMap { library.byID[$0] }
                    let coordinate = entry?.identity.coordinate.clCoordinate
                        ?? CLLocationCoordinate2D(latitude: waypoint.latitude, longitude: waypoint.longitude)
                    guard CLLocationCoordinate2DIsValid(coordinate), rect.contains(MKMapPoint(coordinate)) else { continue }
                    var dot = NetworkMapStop(coordinate: coordinate, stopIdentityID: waypoint.stopIdentityID,
                                             isTerminus: entry?.isTerminus ?? (index == waypoints.count - 1),
                                             isInterchange: (entry?.numberedRoutes.count ?? 0) > 1)
                    if let existing = dots[dot.id] {
                        dot.isTerminus = dot.isTerminus || existing.isTerminus
                        dot.pillRotation = existing.pillRotation
                    } else {
                        order.append(dot.id)
                    }
                    if dot.isInterchange && !dot.isTerminus && dot.pillRotation == nil {
                        dot.pillRotation = stopPillRotation(at: coordinate, paths: line.segments)
                    }
                    dots[dot.id] = dot
                }
            }
        }
        let ordered = order.compactMap { dots[$0] }
        let linkedPositions = Set(ordered.filter { $0.stopIdentityID != nil }.map(\.roundedPosition))
        return ordered.filter { $0.stopIdentityID != nil || !linkedPositions.contains($0.roundedPosition) }
    }

    static func libraryStrokeWidth(selected: Bool) -> CGFloat { selected ? 4.8 : 3.2 }
    static let nearbyStrokeWidth: CGFloat = 3

    private struct Sample {
        let point: MKMapPoint
        let dx: Double
        let dy: Double
    }

    private struct Cell: Hashable {
        let x: Int
        let y: Int
    }

    private struct Reference {
        let route: Int
        let path: Int
        let sample: Sample
    }

    /// Hit test the lines as drawn, including offsets where routes share a road.
    static func route(near point: MKMapPoint, within radius: Double, in lines: [Line]) -> SavedRoute? {
        guard radius.isFinite, radius > 0 else { return nil }
        var closestRoute: SavedRoute?
        var closestDistance = Double.infinity

        // For coincident segments, select the line drawn on top.
        for line in lines.reversed() {
            let distance = line.segments.compactMap { distanceSquared(from: point, to: $0, within: radius) }.min()
            if let distance, distance < closestDistance {
                closestRoute = line.route
                closestDistance = distance
            }
        }
        return closestRoute
    }

    /// Shortest point-to-segment distance in projected map units, shared by map taps and Home proximity.
    static func distanceSquared(from point: MKMapPoint, to points: [MKMapPoint], within radius: Double) -> Double? {
        nearestSegment(to: point, in: points, within: radius)?.distanceSquared
    }

    static func stopPillRotation(at coordinate: CLLocationCoordinate2D, paths: [[MKMapPoint]]) -> Angle? {
        let point = MKMapPoint(coordinate)
        // A canonical stop can be offset from the physical stop on the route.
        let radius = 100 * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        guard let segment = paths.compactMap({ nearestSegment(to: point, in: $0, within: radius) })
            .min(by: { $0.distanceSquared < $1.distanceSquared }) else { return nil }
        return .radians(atan2(segment.dy, segment.dx) + .pi / 2)
    }

    private static func nearestSegment(to point: MKMapPoint, in points: [MKMapPoint], within radius: Double)
        -> (distanceSquared: Double, dx: Double, dy: Double)? {
        guard radius.isFinite, radius > 0 else { return nil }
        let world = MKMapSize.world.width
        let halfWorld = world / 2
        func wrapped(_ x: Double) -> Double {
            if x > halfWorld { return x - world }
            if x < -halfWorld { return x + world }
            return x
        }
        var best = (distanceSquared: Double.infinity, dx: 0.0, dy: 0.0)
        for (a, b) in zip(points, points.dropFirst()) {
            let y = a.y - point.y
            let endY = b.y - point.y
            guard min(y, endY) <= radius, max(y, endY) >= -radius else { continue }
            let dx = wrapped(b.x - a.x)
            let x = wrapped(a.x - point.x)
            let endX = x + dx
            guard min(x, endX) <= radius, max(x, endX) >= -radius else { continue }
            let dy = endY - y
            let lengthSquared = dx * dx + dy * dy
            guard lengthSquared > 0 else { continue }
            let t = min(1, max(0, -(x * dx + y * dy) / lengthSquared))
            let nearestX = x + t * dx
            let nearestY = y + t * dy
            let distanceSquared = nearestX * nearestX + nearestY * nearestY
            if distanceSquared < best.distanceSquared { best = (distanceSquared, dx, dy) }
        }
        return best.distanceSquared <= radius * radius ? best : nil
    }

    static func bounds(of routes: [SavedRoute]) -> MKMapRect? {
        let points = routes.flatMap { validPoints($0) }
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        let minSpan = 650 * MKMapPointsPerMeterAtLatitude(first.coordinate.latitude)
        let width = max((maxX - minX) * 1.25, minSpan)
        let height = max((maxY - minY) * 1.25, minSpan)
        return MKMapRect(x: (minX + maxX - width) / 2, y: (minY + maxY - height) / 2,
                         width: width, height: height)
    }

    private static func validPoints(_ route: SavedRoute) -> [MKMapPoint] {
        validPoints(route.polyline) + validPoints(route.reverseDirection?.polyline ?? [])
    }

    private static func validPoints(_ polyline: [SavedCoordinate]) -> [MKMapPoint] {
        polyline.compactMap {
            let coordinate = CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            guard CLLocationCoordinate2DIsValid(coordinate),
                  abs(coordinate.latitude) < 85 else { return nil }
            return MKMapPoint(coordinate)
        }
    }

    private static func distance(_ a: MKMapPoint, _ b: MKMapPoint) -> Double {
        hypot(a.x - b.x, a.y - b.y)
    }

    private static func interpolate(_ a: MKMapPoint, _ b: MKMapPoint, _ fraction: Double) -> MKMapPoint {
        MKMapPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
    }

    /// Retain all original vertices and add samples to long straight segments.
    /// Limit extra samples for very long routes; fine-grained matching is best effort.
    private static func samples(_ points: [MKMapPoint], step: Double) -> [Sample] {
        guard points.count >= 2 else { return [] }
        let length = zip(points, points.dropFirst()).reduce(0.0) { $0 + distance($1.0, $1.1) }
        let spacing = max(step, length / 3_000)
        var dense = [points[0]]
        for (a, b) in zip(points, points.dropFirst()) {
            let segmentLength = distance(a, b)
            guard segmentLength > 0 else { continue }
            let count = max(1, Int(ceil(segmentLength / spacing)))
            for i in 1...count { dense.append(interpolate(a, b, Double(i) / Double(count))) }
        }
        guard dense.count >= 2 else { return [] }
        return dense.indices.map { index in
            let previous = dense[max(0, index - 1)]
            let next = dense[min(dense.count - 1, index + 1)]
            let dx = next.x - previous.x, dy = next.y - previous.y
            let length = hypot(dx, dy)
            return Sample(point: dense[index], dx: length > 0 ? dx / length : 0,
                          dy: length > 0 ? dy / length : 0)
        }
    }

    static func make(routes: [SavedRoute], visibleRect rect: MKMapRect, width: Double,
                     selectedID: UUID?, familyRoutes: [SavedRoute]? = nil,
                     nearbyChipRoutes: Set<UUID>? = nil) -> [Line] {
        guard !routes.isEmpty,
              rect.width.isFinite, rect.width > 0, rect.height.isFinite, rect.height > 0,
              width.isFinite, width > 0 else { return [] }
        let isNearby = nearbyChipRoutes != nil
        let orderedRoutes: [SavedRoute]
        if let nearbyChipRoutes {
            orderedRoutes = routes.filter { nearbyChipRoutes.contains($0.id) }
                + routes.filter { !nearbyChipRoutes.contains($0.id) }
        } else {
            orderedRoutes = routes
        }
        let latitude = MKMapPoint(x: rect.midX, y: rect.midY).coordinate.latitude
        let metre = MKMapPointsPerMeterAtLatitude(latitude)
        let unit = rect.width / width
        guard metre.isFinite, metre > 0, unit.isFinite, unit > 0 else { return [] }
        let tolerance = 25 * metre
        let lateralTolerance = 12 * metre
        let cellSize = tolerance
        func cell(_ point: MKMapPoint) -> Cell {
            Cell(x: Int(floor(point.x / cellSize)), y: Int(floor(point.y / cellSize)))
        }

        // Preserve nearby paths for shared-road offsets, then clip the adjusted paths to the viewport.
        let largestStroke = isNearby ? nearbyStrokeWidth : libraryStrokeWidth(selected: true)
        let maxLanes = isNearby ? min(2, routes.count) : routes.count
        let margin = tolerance + Double(largestStroke) * unit * Double(maxLanes - 1) / 2
        let padded = rect.insetBy(dx: -margin, dy: -margin)
        let candidates = orderedRoutes.compactMap { route -> (route: SavedRoute, paths: [[MKMapPoint]])? in
            let paths = [route.polyline, route.reverseDirection?.polyline ?? []].flatMap { clippedSegments(validPoints($0), to: padded) }
            return paths.isEmpty ? nil : (route, paths)
        }
        let all = candidates.map { candidate in
            candidate.paths.map { samples($0, step: 18 * metre) }
        }
        var grid: [Cell: [Reference]] = [:]
        for (index, paths) in all.enumerated() {
            for (path, items) in paths.enumerated() {
                for sample in items {
                    grid[cell(sample.point), default: []].append(Reference(route: index, path: path, sample: sample))
                }
            }
        }

        let families = isNearby ? [:] : Dictionary(grouping: familyRoutes ?? routes, by: \.familyKey)
            .mapValues { Set($0.map(\.branchSuffix)) }
        let selectedFamily = candidates.first { $0.route.id == selectedID }?.route.familyKey
        var shieldCandidates: [UUID: [Shield]] = [:]
        func offsetPaths(_ items: [Sample], for index: Int, path: Int) -> [[MKMapPoint]] {
            var offsets: [(x: Double, y: Double)?] = []
            let route = candidates[index].route
            var runs: [(number: String, points: [MKMapPoint])] = []
            for sample in items {
                let key = cell(sample.point)
                var matches: [Int: Reference] = [index: Reference(route: index, path: path, sample: sample)]
                var coveredByEarlierDirection = false
                for dx in -1...1 {
                    for dy in -1...1 {
                        for other in grid[Cell(x: key.x + dx, y: key.y + dy)] ?? [] {
                            guard other.route != index || (isNearby && other.path < path) else { continue }
                            let x = sample.point.x - other.sample.point.x
                            let y = sample.point.y - other.sample.point.y
                            let d = hypot(x, y)
                            let alignment = abs(sample.dx * other.sample.dx + sample.dy * other.sample.dy)
                            let lateral = abs(x * other.sample.dy - y * other.sample.dx)
                            guard d <= tolerance, lateral <= lateralTolerance, alignment >= 0.93 else { continue }
                            if other.route == index {
                                coveredByEarlierDirection = true
                                continue
                            }
                            if let old = matches[other.route], distance(sample.point, old.sample.point) <= d { continue }
                            matches[other.route] = other
                        }
                    }
                }
                let matched = matches.keys.sorted()
                let same = matched.filter { candidates[$0].route.familyKey == route.familyKey }
                if !isNearby {
                    if same.first == index {
                        let suffixes = Set(same.map { candidates[$0].route.branchSuffix })
                        let number = SavedRoute.segmentNumber(family: route.familyKey, suffixes: suffixes,
                                                              members: families[route.familyKey] ?? suffixes)
                        if runs.last?.number != number { runs.append((number, [])) }
                        runs[runs.count - 1].points.append(sample.point)
                    } else if runs.last?.number != "" { runs.append(("", [])) }
                }
                var seen = Set<String>()
                let familyOrder = matched.filter { seen.insert(candidates[$0].route.familyKey).inserted }
                let order = isNearby ? Array(familyOrder.prefix(2)) : familyOrder
                guard let rank = order.firstIndex(where: { candidates[$0].route.familyKey == route.familyKey }),
                      !isNearby || (!coveredByEarlierDirection && same.first == index) else {
                    offsets.append(nil)
                    continue
                }
                guard order.count > 1, let reference = matches[order[0]] else {
                    offsets.append((0, 0))
                    continue
                }
                let widths = order.map { lane in
                    let family = candidates[lane].route.familyKey
                    let selected = family == selectedFamily && matched.contains { candidates[$0].route.id == selectedID }
                    return Double(isNearby ? nearbyStrokeWidth : libraryStrokeWidth(selected: selected))
                }
                // Align each stroke to the same centerline. Neighboring edges meet even when their widths differ.
                let nx = -reference.sample.dy, ny = reference.sample.dx
                let lateral = (sample.point.x - reference.sample.point.x) * nx
                    + (sample.point.y - reference.sample.point.y) * ny
                let center = widths.prefix(rank).reduce(0, +) + widths[rank] / 2 - widths.reduce(0, +) / 2
                let shift = center * unit - lateral
                offsets.append((nx * shift, ny * shift))
            }
            let phase = (0.5 + Double(index % 4) * 0.25).truncatingRemainder(dividingBy: 1)
            for run in runs where !run.number.isEmpty {
                let points = labelCandidates(run.points, rect: rect, spacing: unit * 185, phase: phase)
                shieldCandidates[route.id, default: []] += points.map { Shield(point: $0, number: run.number) }
            }
            var segments: [[MKMapPoint]] = []
            var current: [MKMapPoint] = []
            for i in items.indices {
                guard offsets[i] != nil else {
                    if current.count >= 2 { segments.append(current) }
                    current = []
                    continue
                }
                // Feather short join/leave transitions instead of drawing sudden jumps.
                let range = max(0, i - 1)...min(items.count - 1, i + 1)
                let neighbors = range.compactMap { offsets[$0] }
                let x = neighbors.reduce(0.0) { $0 + $1.x } / Double(neighbors.count)
                let y = neighbors.reduce(0.0) { $0 + $1.y } / Double(neighbors.count)
                current.append(MKMapPoint(x: items[i].point.x + x, y: items[i].point.y + y))
            }
            if current.count >= 2 { segments.append(current) }
            return segments
        }

        var lines = all.enumerated().compactMap { index, paths -> Line? in
            let visible = paths.enumerated().flatMap { path, samples in
                offsetPaths(samples, for: index, path: path).flatMap { clippedSegments($0, to: rect) }
            }
            return visible.isEmpty ? nil : Line(route: candidates[index].route, segments: visible)
        }
        if isNearby { return lines }

        // Label placement uses the offset lines, current zoom and visible area.
        // Reserve space for selected-route shields first.
        let labelOrder = lines.indices.sorted {
            let a = lines[$0].id == selectedID, b = lines[$1].id == selectedID
            return a != b ? a : $0 < $1
        }
        var occupied: [MKMapPoint] = []
        for index in labelOrder {
            var labels: [Shield] = []
            for shield in shieldCandidates[lines[index].id] ?? [] {
                let point = shield.point
                guard !occupied.contains(where: {
                    abs($0.x - point.x) < 55 * unit && abs($0.y - point.y) < 30 * unit
                }) else { continue }
                labels.append(shield)
                occupied.append(point)
                if labels.count >= 40 { break }
            }
            lines[index].labels = labels
        }
        return lines
    }

    private static func clippedSegments(_ points: [MKMapPoint], to rect: MKMapRect) -> [[MKMapPoint]] {
        var segments: [[MKMapPoint]] = []
        var current: [MKMapPoint] = []
        for (start, end) in zip(points, points.dropFirst()) where start.x != end.x || start.y != end.y {
            guard let interval = visibleInterval(start, end, rect: rect), interval.lowerBound < interval.upperBound else {
                if !current.isEmpty {
                    segments.append(current)
                    current = []
                }
                continue
            }
            let entry = interval.lowerBound == 0 ? start : interpolate(start, end, interval.lowerBound)
            let exit = interval.upperBound == 1 ? end : interpolate(start, end, interval.upperBound)
            if current.last.map({ $0.x == entry.x && $0.y == entry.y }) != true {
                if !current.isEmpty { segments.append(current) }
                current = [entry]
            }
            current.append(exit)
            if interval.upperBound < 1 {
                segments.append(current)
                current = []
            }
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    /// Clip a segment to the current viewport without changing its original line.
    private static func visibleInterval(_ a: MKMapPoint, _ b: MKMapPoint,
                                        rect: MKMapRect) -> ClosedRange<Double>? {
        var lower = 0.0, upper = 1.0
        let dx = b.x - a.x, dy = b.y - a.y
        for (p, q) in [(-dx, a.x - rect.minX), (dx, rect.maxX - a.x),
                       (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)] {
            if p == 0 {
                if q < 0 { return nil }
            } else if p < 0 {
                lower = max(lower, q / p)
            } else {
                upper = min(upper, q / p)
            }
            if lower > upper { return nil }
        }
        return lower...upper
    }

    static func labelCandidates(_ points: [MKMapPoint], rect: MKMapRect,
                                spacing: Double, phase: Double) -> [MKMapPoint] {
        guard spacing > 0 else { return [] }
        var chainage = 0.0
        var labels: [MKMapPoint] = []
        var fallback: (point: MKMapPoint, length: Double)?
        for (a, b) in zip(points, points.dropFirst()) {
            let length = distance(a, b)
            guard length > 0 else { continue }
            defer { chainage += length }
            guard let visible = visibleInterval(a, b, rect: rect) else { continue }
            let visibleLength = length * (visible.upperBound - visible.lowerBound)
            if fallback == nil || visibleLength > fallback!.length {
                fallback = (interpolate(a, b, (visible.lowerBound + visible.upperBound) / 2), visibleLength)
            }
            let start = chainage + visible.lowerBound * length
            let end = chainage + visible.upperBound * length
            var next = (ceil(start / spacing - phase) + phase) * spacing
            while next <= end && labels.count < 120 {
                labels.append(interpolate(a, b, min(1, max(0, (next - chainage) / length))))
                next += spacing
            }
        }
        if labels.isEmpty, let fallback { labels.append(fallback.point) }
        return labels
    }
}

private struct RouteCardHeading: View {
    let number: String
    let color: SavedRouteColor
    let title: Text
    var isMember = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            RouteNumberChip(number: number, color: color, compact: isMember)
                .layoutPriority(1)
            title
                .font(isMember ? .subheadline.weight(.semibold) : .title3.bold())
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CreateBranchButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Create a Branch", systemImage: "arrow.triangle.branch")
                .font(.caption.weight(.semibold))
                .frame(minHeight: 36)
        }
        .buttonStyle(.borderless)
    }
}

private struct SavedRouteCard: View {
    let route: SavedRoute
    let memberTitle: Text?
    var isSelected = false
    let travelStatistics: RouteTravelStatistics?
    let travelStatisticsUnavailable: Bool
    let onHistory: () -> Void
    var onSelect: () -> Void = {}
    let onEdit: () -> Void
    let onReverse: () -> Void
    let onDrive: (Bool) -> Void
    let onBranch: (() -> Void)?
    let onDelete: () -> Void

    @State private var isWaypointListExpanded = false

    private var origin: String { route.waypoints.first?.title ?? "Origin" }
    private var destination: String { route.forwardDirection.destinationName ?? "Destination" }
    private var isOneWay: Bool { route.reverseDirection == nil }

    private var plannedDurationLabel: String {
        route.forwardDirection.plannedDuration.map(formattedDuration) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RouteCardHeading(number: route.routeNumber, color: route.color,
                             title: memberTitle ?? Text(route.name), isMember: memberTitle != nil)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(route.reverseDirection?.destinationName ?? origin)
                Text(isOneWay ? "→" : "↔").foregroundStyle(.secondary)
                    .accessibilityLabel(isOneWay ? "toward" : "to and from")
                Text(destination)
            }
            .font(.subheadline.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)

            if isOneWay {
                Text("One-Way Route").font(.caption).foregroundStyle(.secondary)
            } else if let count = route.reverseDirection?.reviewStopIDs.count, count > 0 {
                Text("\(count) reverse stops need review").font(.caption).foregroundStyle(.orange)
            }

            statisticsRow
            if isWaypointListExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(route.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                            Text(waypoint.title ?? (index == 0 ? "Origin" : "Waypoint \(index + 1)"))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.caption)
            }

            actionRow
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(isSelected ? route.color.swiftUIColor : Color.clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: Text("Show route on map"), onSelect)
    }

    private var statisticsRow: some View {
        let distance = route.drivingLegs.reduce(0) { $0 + $1.distance }
        let count = route.waypoints.count
        return HStack(spacing: 8) {
            RouteFact(value: Text("\(distance / 1_000, specifier: "%.1f") km"), icon: "ruler", name: "Distance")
            RouteFact(value: Text(plannedDurationLabel), icon: "clock", name: "Planned duration")
            Button {
                isWaypointListExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Label("\(count) stops", systemImage: "mappin.circle")
                        .labelStyle(.titleAndIcon)
                    Image(systemName: isWaypointListExpanded ? "chevron.down" : "chevron.right")
                        .fontWeight(.semibold)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isWaypointListExpanded ? "Hide waypoints" : "Show waypoints")
            .accessibilityValue(Text("\(count) stops"))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var actionRow: some View {
        HStack(spacing: 5) {
            directionMenu(drive: true)
            directionMenu(drive: false)
            Button(action: onHistory) {
                HStack(spacing: 6) {
                    actionIcon("clock.arrow.circlepath")
                    historySummary
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Trip History")
            .accessibilityValue(historySummary)
            Spacer(minLength: 0)
            routeActions
        }
    }

    private var historySummary: Text {
        if travelStatisticsUnavailable { return Text("Statistics unavailable") }
        guard let travelStatistics else { return Text("0 trips · Never travelled") }
        let count = travelStatistics.count
        let date = travelStatistics.lastTravelledAt.formatted(.dateTime.day().month(.abbreviated).year())
        return count == 1 ? Text("1 trip · \(date)") : Text("\(count) trips · \(date)")
    }

    private func actionIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.subheadline.weight(.semibold))
            .frame(width: 32, height: 32)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    private func directionMenu(drive: Bool) -> some View {
        Menu {
            Button("→ \(destination)") { if drive { onDrive(false) } else { onEdit() } }
            if let reverse = route.reverseDirection {
                Button("→ \(reverse.destinationName ?? origin)") { if drive { onDrive(true) } else { onReverse() } }
            }
        } label: {
            if drive {
                Image(systemName: "car.fill")
                    .font(.subheadline.weight(.semibold))
                    .modifier(RouteActionSurface(prominent: true))
            } else {
                actionIcon("pencil")
            }
        }
        .accessibilityLabel(drive ? "Drive" : "Edit")
    }

    private var routeActions: some View {
        Menu {
            if let onBranch {
                Button("Create a Branch", systemImage: "arrow.triangle.branch", action: onBranch)
            }
            if isOneWay { Button("Calculate Reverse", action: onReverse) }
            Button("Delete Route", systemImage: "trash", role: .destructive, action: onDelete)
        } label: {
            Image(systemName: "ellipsis")
                .font(.headline)
                .frame(minWidth: 30, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More actions for route \(route.routeNumber)")
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

struct RouteLinePreview: View {
    let coordinates: [SavedCoordinate]
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard coordinates.count > 1 else { return }

            let averageLatitude = coordinates.map(\.latitude).reduce(0, +) / Double(coordinates.count)
            let longitudeScale = max(cos(averageLatitude * .pi / 180), 0.01)
            let xValues = coordinates.map { $0.longitude * longitudeScale }
            let yValues = coordinates.map(\.latitude)
            let minX = xValues.min() ?? 0
            let maxX = xValues.max() ?? 0
            let minY = yValues.min() ?? 0
            let maxY = yValues.max() ?? 0
            let rangeX = max(maxX - minX, 0.000_001)
            let rangeY = max(maxY - minY, 0.000_001)
            let scale = min((size.width - 20) / rangeX, (size.height - 20) / rangeY)
            let drawnWidth = rangeX * scale
            let drawnHeight = rangeY * scale
            let originX = (size.width - drawnWidth) / 2
            let originY = (size.height - drawnHeight) / 2

            var path = Path()
            for index in coordinates.indices {
                let point = CGPoint(
                    x: originX + (xValues[index] - minX) * scale,
                    y: size.height - originY - (yValues[index] - minY) * scale
                )
                if index == coordinates.startIndex {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }
        .background(Color.secondary.opacity(0.08))
    }
}

extension SavedRouteColor {
    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue, opacity: alpha)
    }
}
