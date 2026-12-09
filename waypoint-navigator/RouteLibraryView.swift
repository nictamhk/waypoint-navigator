import SwiftUI
import MapKit

struct RouteLibraryView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager

    @State private var deleteError: String?
    @State private var routePendingDeletion: SavedRoute?
    @State private var isConfirmingDelete = false
    @State private var mapCamera: MapCameraPosition = .automatic
    @State private var selectedMapRouteID: UUID?
    @State private var pendingMapScrollID: UUID?
    @State private var didCentreOnLocation = false
    @State private var visibleMapRect: MKMapRect?
    @State private var mapWidth: CGFloat = 0
    @State private var mapLayout: [LibraryMapLayout.Line] = []
    @State private var mapStops: [NetworkMapStop] = []
    @State private var query = LibraryRouteQuery()
    @State private var showsNumberPad = false
    @State private var travelStatistics: [UUID: RouteTravelStatistics] = [:]
    @State private var travelStatisticsUnavailable = false

    private var matchingRoutes: [SavedRoute] { navigation.routes.filter(query.matches) }
    private var isLibraryVisible: Bool {
        navigation.tab == .library && navigation.tripHistoryRequest == nil && !navigation.showsDrive
    }
    private var isMapVisible: Bool {
        isLibraryVisible && navigation.libraryError == nil && !matchingRoutes.isEmpty
    }

    var body: some View {
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                AppPageTitle("Route Library")
                Button { navigation.openTripHistory() } label: {
                    Label("Trip History", systemImage: "clock.arrow.circlepath")
                        .frame(minHeight: 36)
                }
                .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Group {
                if let loadError = navigation.libraryError {
                    ContentUnavailableView("Library unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
                } else if navigation.routes.isEmpty {
                    ContentUnavailableView("No saved routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath", description: Text("Routes you save will appear here."))
                } else {
                    VStack(spacing: 0) {
                        LibrarySearch(routes: navigation.routes, query: $query, showsNumberPad: $showsNumberPad)
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                        if matchingRoutes.isEmpty {
                            ContentUnavailableView.search(text: query.mode == .name ? query.name : query.formattedNumber)
                                .frame(maxHeight: .infinity)
                        } else {
                            ScrollViewReader { list in
                                Group {
                                    if isMapVisible {
                                        MapReader { map in
                                            routeMap(using: map, onSelect: { route in
                                                pendingMapScrollID = route.id
                                                selectRoute(route)
                                                withAnimation(.easeInOut(duration: 0.25)) {
                                                    list.scrollTo(route.id, anchor: .top)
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
                                    .frame(minHeight: 80, maxHeight: showsNumberPad && query.mode == .number ? 128 : 270)
                            }
                        }
                        if query.mode == .number, showsNumberPad {
                            LibraryNumberPad(routes: navigation.routes, query: $query)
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
                if isMapVisible && selectedMapRouteID == nil && !mapCamera.positionedByUser && !didCentreOnLocation {
                    frameInitialMap()
                }
            }
            .onChange(of: navigation.routeSearchRequestID, initial: true) { _, requestID in
                guard requestID != nil else { return }
                query = LibraryRouteQuery(mode: .number)
                showsNumberPad = true
            }
            .onChange(of: query) { _, _ in
                updateVisibleRoutes()
            }
            .onChange(of: locationManager.hasFix) { _, hasFix in
                if isMapVisible && hasFix && !didCentreOnLocation && selectedMapRouteID == nil && !mapCamera.positionedByUser {
                    frameInitialMap()
                }
            }
            .onChange(of: isMapVisible, initial: true) { _, visible in
                if visible {
                    if visibleMapRect == nil && selectedMapRouteID == nil && !mapCamera.positionedByUser && !didCentreOnLocation {
                        frameInitialMap()
                    }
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
        let inView = Set(mapLayout.filter(\.isInView).map(\.id))
        let matching = matchingRoutes
        let outside = matching.filter { !inView.contains($0.id) }
        let ordered = matching.filter { inView.contains($0.id) } + outside
        let firstOutside = visibleMapRect == nil ? nil : outside.first?.id

        return ScrollView {
            LazyVStack(spacing: 12) {
                if let deleteError {
                    Text(deleteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(ordered) { route in
                    if route.id == firstOutside {
                        Text("Not in view")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                    }
                    SavedRouteCard(route: route, isSelected: selectedMapRouteID == route.id,
                                   travelStatistics: travelStatistics[route.id],
                                   travelStatisticsUnavailable: travelStatisticsUnavailable,
                                   onHistory: { navigation.openTripHistory(for: route) },
                                   onSelect: { selectRoute(route) },
                                   onLoad: {
                        navigation.edit(route)
                    }, onReverse: {
                        navigation.edit(route, reversed: true)
                    }, onDelete: {
                        routePendingDeletion = route
                        isConfirmingDelete = true
                    })
                    .id(route.id)
                }
            }
            .padding()
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func routeMap(using map: MapProxy, onSelect: @escaping (SavedRoute) -> Void,
                          onMapSettled: @escaping () -> Void) -> some View {
        GeometryReader { geometry in
            if geometry.size.height > 1 {
                Map(position: $mapCamera, interactionModes: [.pan, .zoom]) {
                    UserAnnotation()
                    ForEach(orderedMapLines) { line in
                        let selected = selectedMapRouteID == line.id
                        let color = line.route.color.swiftUIColor
                        if selected {
                            MapPolyline(coordinates: line.points.map(\.coordinate))
                                .stroke(.white.opacity(0.9), lineWidth: 9)
                        }
                        MapPolyline(coordinates: line.points.map(\.coordinate))
                            .stroke(color.opacity(selectedMapRouteID == nil || selected ? 1 : 0.55),
                                    lineWidth: selected ? 6 : 4)
                    }
                    ForEach(mapStops) { stop in
                        Annotation("", coordinate: stop.coordinate, anchor: .center) {
                            NetworkStopDot(color: stop.color)
                        }
                    }
                    ForEach(orderedMapLines) { line in
                        ForEach(Array(line.labels.enumerated()), id: \.offset) { _, point in
                            Annotation("", coordinate: point.coordinate, anchor: .center) {
                                Button {
                                    onSelect(line.route)
                                } label: {
                                    Text(line.route.routeNumber.isEmpty ? "—" : line.route.routeNumber)
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 4)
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
        let visible = mapLayout.filter(\.isInView)
        return visible.filter { $0.id != selectedMapRouteID } + visible.filter { $0.id == selectedMapRouteID }
    }

    private func rebuildMapLayout() {
        guard isMapVisible, mapWidth > 0, let visibleMapRect else { return }
        let routes = matchingRoutes
        mapLayout = LibraryMapLayout.make(routes: routes, visibleRect: visibleMapRect,
                                           width: Double(mapWidth), selectedID: selectedMapRouteID)
        mapStops = LibraryMapLayout.stops(in: visibleMapRect, lines: orderedMapLines)
    }

    private func frameInitialMap() {
        if let location = locationManager.userCoordinate {
            didCentreOnLocation = true
            mapCamera = .region(MKCoordinateRegion(center: location, latitudinalMeters: 12_000,
                                                   longitudinalMeters: 12_000))
        } else if let rect = LibraryMapLayout.bounds(of: navigation.routes) {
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
    struct Line: Identifiable {
        let route: SavedRoute
        let points: [MKMapPoint]
        var labels: [MKMapPoint] = []
        var isInView = false
        var id: UUID { route.id }
    }

    static func stops(in rect: MKMapRect?, lines: [Line]) -> [NetworkMapStop] {
        guard let rect else { return [] }
        var seen = Set<NetworkMapStop.ID>()
        var dots: [NetworkMapStop] = []
        // The selected route is drawn last and supplies the colour at shared stops.
        for line in lines.reversed() where line.isInView {
            for waypoint in line.route.waypoints {
                let coordinate = CLLocationCoordinate2D(latitude: waypoint.latitude, longitude: waypoint.longitude)
                guard CLLocationCoordinate2DIsValid(coordinate), rect.contains(MKMapPoint(coordinate)) else { continue }
                let dot = NetworkMapStop(coordinate: coordinate, color: line.route.color)
                if seen.insert(dot.id).inserted { dots.append(dot) }
            }
        }
        return dots
    }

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
        let sample: Sample
    }

    /// Hit test the lines as drawn, including offsets where routes share a road.
    static func route(near point: MKMapPoint, within radius: Double, in lines: [Line]) -> SavedRoute? {
        guard radius.isFinite, radius > 0 else { return nil }
        var closestRoute: SavedRoute?
        var closestDistance = Double.infinity

        // For coincident segments, select the line drawn on top.
        for line in lines.reversed() {
            if let distance = distanceSquared(from: point, to: line.points, within: radius),
               distance < closestDistance {
                closestRoute = line.route
                closestDistance = distance
            }
        }
        return closestRoute
    }

    /// Shortest point-to-segment distance in projected map units, shared by map taps and Home proximity.
    static func distanceSquared(from point: MKMapPoint, to points: [MKMapPoint], within radius: Double) -> Double? {
        guard radius.isFinite, radius > 0 else { return nil }
        let world = MKMapSize.world.width
        let halfWorld = world / 2
        func wrapped(_ x: Double) -> Double {
            if x > halfWorld { return x - world }
            if x < -halfWorld { return x + world }
            return x
        }
        var best = Double.infinity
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
            best = min(best, nearestX * nearestX + nearestY * nearestY)
        }
        return best <= radius * radius ? best : nil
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
        route.polyline.compactMap {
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

    static func make(routes: [SavedRoute], visibleRect: MKMapRect?, width: Double,
                     selectedID: UUID?) -> [Line] {
        let valid = routes.compactMap { route -> Line? in
            let points = validPoints(route)
            return points.count >= 2 ? Line(route: route, points: points) : nil
        }
        guard !valid.isEmpty, let rect = visibleRect ?? bounds(of: routes),
              rect.width.isFinite, rect.width > 0, rect.height.isFinite, rect.height > 0 else { return valid }
        let latitude = MKMapPoint(x: rect.midX, y: rect.midY).coordinate.latitude
        let metre = MKMapPointsPerMeterAtLatitude(latitude)
        let unit = rect.width / max(width, 320)
        guard metre.isFinite, metre > 0, unit.isFinite, unit > 0 else { return valid }
        let tolerance = 25 * metre
        let gap = min(7 * unit, 120 * metre)
        let cellSize = tolerance
        func cell(_ point: MKMapPoint) -> Cell {
            Cell(x: Int(floor(point.x / cellSize)), y: Int(floor(point.y / cellSize)))
        }

        let margin = tolerance + gap * Double(valid.count) / 2
        let padded = rect.insetBy(dx: -margin, dy: -margin)
        let candidates = valid.filter { line in
            zip(line.points, line.points.dropFirst()).contains { visibleInterval($0, $1, rect: padded) != nil }
        }
        let all = candidates.map { samples($0.points, step: 18 * metre) }
        var grid: [Cell: [Reference]] = [:]
        for (index, items) in all.enumerated() {
            for sample in items {
                grid[cell(sample.point), default: []].append(Reference(route: index, sample: sample))
            }
        }

        var lines = candidates
        for (index, items) in all.enumerated() where !items.isEmpty {
            var offsets: [(Double, Double)] = []
            for sample in items {
                let key = cell(sample.point)
                var matches: [Int: Reference] = [index: Reference(route: index, sample: sample)]
                for dx in -1...1 {
                    for dy in -1...1 {
                        for other in grid[Cell(x: key.x + dx, y: key.y + dy)] ?? [] where other.route != index {
                            let d = distance(sample.point, other.sample.point)
                            let alignment = abs(sample.dx * other.sample.dx + sample.dy * other.sample.dy)
                            guard d <= tolerance, alignment >= 0.866 else { continue }
                            if let old = matches[other.route], distance(sample.point, old.sample.point) <= d { continue }
                            matches[other.route] = other
                        }
                    }
                }
                let order = matches.keys.sorted()
                guard order.count > 1, let rank = order.firstIndex(of: index),
                      let reference = matches[order[0]] else {
                    offsets.append((0, 0))
                    continue
                }
                // The earliest route defines the common normal, even when another
                // route traverses the shared road in the opposite direction.
                let dot = sample.dx * reference.sample.dx + sample.dy * reference.sample.dy
                let sign = dot < 0 ? -1.0 : 1.0
                let shift = (Double(rank) - Double(order.count - 1) / 2) * gap
                offsets.append((-sample.dy * sign * shift, sample.dx * sign * shift))
            }
            let adjusted = items.indices.map { i -> MKMapPoint in
                // Feather short join/leave transitions instead of drawing sudden jumps.
                let range = max(0, i - 1)...min(items.count - 1, i + 1)
                let x = range.reduce(0.0) { $0 + offsets[$1].0 } / Double(range.count)
                let y = range.reduce(0.0) { $0 + offsets[$1].1 } / Double(range.count)
                return MKMapPoint(x: items[i].point.x + x, y: items[i].point.y + y)
            }
            lines[index] = Line(route: candidates[index].route, points: adjusted)
        }

        // Label placement uses the offset lines, current zoom and visible area.
        // Reserve space for selected-route shields first.
        let labelOrder = lines.indices.sorted {
            let a = lines[$0].id == selectedID, b = lines[$1].id == selectedID
            return a != b ? a : $0 < $1
        }
        var occupied: [MKMapPoint] = []
        for index in labelOrder {
            // Stagger shield positions on coincident routes, so one route does not
            // claim every candidate position along a shared corridor.
            let phase = (0.5 + Double(index % 4) * 0.25).truncatingRemainder(dividingBy: 1)
            let candidates = labelCandidates(lines[index].points, rect: rect, spacing: unit * 185, phase: phase)
            lines[index].isInView = !candidates.isEmpty
            var labels: [MKMapPoint] = []
            for point in candidates {
                guard !occupied.contains(where: {
                    abs($0.x - point.x) < 55 * unit && abs($0.y - point.y) < 30 * unit
                }) else { continue }
                labels.append(point)
                occupied.append(point)
                if labels.count >= 40 { break }
            }
            lines[index].labels = labels
        }
        return lines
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

struct SavedRouteCard: View {
    let route: SavedRoute
    var isSelected = false
    let travelStatistics: RouteTravelStatistics?
    let travelStatisticsUnavailable: Bool
    let onHistory: () -> Void
    var onSelect: () -> Void = {}
    let onLoad: () -> Void
    let onReverse: () -> Void
    let onDelete: () -> Void

    @State private var isWaypointListExpanded = false

    private var plannedDurationLabel: String {
        route.forwardDirection.plannedDuration.map(formattedDuration) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(route.routeNumber.isEmpty ? "—" : route.routeNumber)
                    .font(.headline.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(route.color.swiftUIColor, lineWidth: 2)
                    }
                Text(route.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete route \(route.routeNumber)")
            }

            HStack(spacing: 6) {
                Text(route.waypoints.first?.title ?? "Origin")
                    .lineLimit(1)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                Text(route.waypoints.last?.title ?? "Destination")
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.medium))

            if let reverse = route.reverseDirection {
                Text(reverse.reviewStopIDs.isEmpty
                     ? "Both directions saved"
                     : "Both directions saved · \(reverse.reviewStopIDs.count) reverse stops need review")
                    .font(.caption)
                    .foregroundStyle(reverse.reviewStopIDs.isEmpty ? Color.secondary : Color.orange)
            } else {
                Text(route.reverseFailure == nil ? "Reverse direction not saved" : "Reverse direction unavailable")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            DisclosureGroup("Waypoints (\(route.waypoints.count))", isExpanded: $isWaypointListExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(route.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(index + 1).")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Text(waypoint.title ?? (index == 0 ? "Origin" : "Waypoint \(index + 1)"))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.caption)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium))

            Text("\(route.waypoints.count) waypoints · \(plannedDurationLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button(action: onHistory) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        if travelStatisticsUnavailable {
                            Text("Trip history")
                            Text("Travel statistics unavailable").foregroundStyle(.secondary)
                        } else if let travelStatistics {
                            Text(travelStatistics.count == 1 ? "1 trip" : "\(travelStatistics.count) trips")
                            Text("Last travelled \(travelStatistics.lastTravelledAt, format: .dateTime.day().month(.abbreviated).year())")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("0 trips")
                            Text("Never travelled").foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .frame(minHeight: 44)
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.borderless)
            .accessibilityHint("Opens trip history for this route")

            ViewThatFits(in: .horizontal) {
                HStack {
                    directionButtons
                }
                VStack(alignment: .leading, spacing: 6) {
                    directionButtons
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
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

    @ViewBuilder
    private var directionButtons: some View {
        Button("Direction \(route.waypoints.last?.title ?? "Destination")", action: onLoad)
            .buttonStyle(.borderedProminent)
        Button(route.reverseDirection == nil ? "Calculate Reverse" :
               "Direction \(route.waypoints.first?.title ?? "Origin")", action: onReverse)
            .buttonStyle(.bordered)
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
