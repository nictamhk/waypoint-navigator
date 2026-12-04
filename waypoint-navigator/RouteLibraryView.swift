import SwiftUI
import MapKit

struct RouteLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    let locationManager: LocationManager
    let onLoad: (SavedRoute, Bool) -> Void

    @State private var routes: [SavedRoute] = []
    @State private var loadError: String?
    @State private var deleteError: String?
    @State private var routePendingDeletion: SavedRoute?
    @State private var isConfirmingDelete = false
    @State private var libraryDisplay: LibraryDisplay = .map
    @State private var mapCamera: MapCameraPosition = .automatic
    @State private var selectedMapRouteID: UUID?
    @State private var didCentreOnLocation = false
    @State private var visibleMapRect: MKMapRect?
    @State private var mapWidth: CGFloat = 0
    @State private var mapLayout: [LibraryMapLayout.Line] = []

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    ContentUnavailableView("Library unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
                } else if routes.isEmpty {
                    ContentUnavailableView("No saved routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath", description: Text("Routes you save will appear here."))
                } else {
                    VStack(spacing: 0) {
                        Picker("Library display", selection: $libraryDisplay) {
                            Text("List").tag(LibraryDisplay.list)
                            Text("Map").tag(LibraryDisplay.map)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        if libraryDisplay == .map {
                            routeMap
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            routeList
                                .frame(height: 300)
                        } else {
                            routeList
                        }
                    }
                }
            }
            .navigationTitle("Route Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Delete Route", isPresented: $isConfirmingDelete, presenting: routePendingDeletion) { route in
                Button("Delete", role: .destructive) { delete(route) }
                Button("Cancel", role: .cancel) { routePendingDeletion = nil }
            } message: { route in
                Text("Delete route \(route.routeNumber), \(route.name)? This cannot be undone.")
            }
            .task {
                reloadRoutes()
                frameInitialMap()
            }
            .onChange(of: locationManager.hasFix) { _, hasFix in
                if hasFix && !didCentreOnLocation && selectedMapRouteID == nil && !mapCamera.positionedByUser {
                    frameInitialMap()
                }
            }
        }
    }

    private var routeList: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if let deleteError {
                    Text(deleteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(routes) { route in
                    SavedRouteCard(route: route, isSelected: selectedMapRouteID == route.id,
                                   onSelect: { selectRoute(route) },
                                   onLoad: {
                        onLoad(route, false)
                        dismiss()
                    }, onReverse: {
                        onLoad(route, true)
                        dismiss()
                    }, onDelete: {
                        routePendingDeletion = route
                        isConfirmingDelete = true
                    })
                }
            }
            .padding()
        }
    }

    private var routeMap: some View {
        GeometryReader { geometry in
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
                ForEach(mapLayout) { line in
                    ForEach(Array(line.labels.enumerated()), id: \.offset) { _, point in
                        Annotation("", coordinate: point.coordinate, anchor: .center) {
                            Button {
                                selectRoute(line.route)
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
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleMapRect = context.rect
                mapWidth = geometry.size.width
                rebuildMapLayout()
            }
            .onAppear {
                mapWidth = geometry.size.width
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var orderedMapLines: [LibraryMapLayout.Line] {
        mapLayout.filter { $0.id != selectedMapRouteID } + mapLayout.filter { $0.id == selectedMapRouteID }
    }

    private func rebuildMapLayout() {
        mapLayout = LibraryMapLayout.make(routes: routes, visibleRect: visibleMapRect,
                                           width: Double(mapWidth), selectedID: selectedMapRouteID)
    }

    private func frameInitialMap() {
        if let location = locationManager.userCoordinate {
            didCentreOnLocation = true
            mapCamera = .region(MKCoordinateRegion(center: location, latitudinalMeters: 12_000,
                                                   longitudinalMeters: 12_000))
        } else if let rect = LibraryMapLayout.bounds(of: routes) {
            mapCamera = .rect(rect)
        }
    }

    private func selectRoute(_ route: SavedRoute) {
        selectedMapRouteID = route.id
        libraryDisplay = .map
        if let rect = LibraryMapLayout.bounds(of: [route]) {
            withAnimation(.easeInOut(duration: 0.25)) { mapCamera = .rect(rect) }
        }
        rebuildMapLayout()
    }

    private func reloadRoutes() {
        do {
            routes = SavedRouteStore.sortedByRouteNumber(try SavedRouteStore.loadAll())
            rebuildMapLayout()
        } catch {
            loadError = "Could not read saved routes: \(error.localizedDescription)"
        }
    }

    private func delete(_ route: SavedRoute) {
        do {
            try SavedRouteStore.delete(id: route.id)
            routes.removeAll { $0.id == route.id }
            if selectedMapRouteID == route.id { selectedMapRouteID = nil }
            rebuildMapLayout()
            routePendingDeletion = nil
            deleteError = nil
        } catch {
            deleteError = "Could not delete route: \(error.localizedDescription)"
            routePendingDeletion = nil
        }
    }

}

private enum LibraryDisplay { case list, map }

struct SavedRouteCard: View {
    let route: SavedRoute
    var isSelected = false
    var onSelect: () -> Void = {}
    let onLoad: () -> Void
    let onReverse: () -> Void
    let onDelete: () -> Void

    @State private var isWaypointListExpanded = false

    private var totalTravelTime: TimeInterval {
        route.waypoints.compactMap(\.travelTimeFromPrevious).reduce(0, +)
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

            Text("\(route.waypoints.count) waypoints · \(formattedDuration(totalTravelTime))")
                .font(.caption)
                .foregroundStyle(.secondary)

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
