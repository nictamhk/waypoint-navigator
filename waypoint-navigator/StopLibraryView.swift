import MapKit
import NavigationCore
import SwiftUI

struct LibraryHeader: View {
    @Bindable var navigation: AppNavigation

    var body: some View {
        VStack(spacing: 6) {
            AppPageTitle(navigation.librarySection == .routes ? "Route Library" : "Stop Library")
            Picker("Library", selection: $navigation.librarySection) {
                Text("Routes").tag(LibrarySection.routes)
                Text("Stops").tag(LibrarySection.stops)
            }
            .pickerStyle(.segmented)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }
}

struct StopLibraryView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager

    private enum SearchField: Hashable { case name, stopNumber, routeNumber }

    @Environment(\.locale) private var locale
    @AppStorage(DrivePreferences.bilingualNamesKey) private var translatesNames = true
    @State private var field = SearchField.name
    @State private var search = ""
    @State private var selectedID: Int64?
    @State private var editing: StopLibraryEntry?
    @State private var camera: MapCameraPosition = .automatic
    @State private var viewport: MKMapRect?
    @State private var mapWidth: CGFloat = 0
    @State private var lines: [LibraryMapLayout.Line] = []
    @State private var pendingScroll: Int64?
    @State private var centeredOnUser = false

    private var library: StopLibrary { navigation.stopLibrary }
    private var selected: StopLibraryEntry? { selectedID.flatMap { library.byID[$0] } }

    private var matching: [StopLibraryEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return library.entries }
        return library.entries.filter { stop in
            switch field {
            case .name:
                return displayName(stop).localizedStandardContains(query) || stop.identity.names.contains {
                    !StreetNameNormalizer.isMetadata($0.key) && $0.value.localizedStandardContains(query)
                }
            case .stopNumber:
                let digits = String(query.drop(while: { $0 == "#" || $0 == " " }))
                guard !digits.isEmpty else { return query == "#" }
                return Int64(digits) == stop.id || String(stop.id).hasPrefix(digits) || number(stop).hasPrefix(digits)
            case .routeNumber:
                return stop.numberedRoutes.contains { $0.routeNumber.localizedStandardContains(query) }
            }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            LibraryHeader(navigation: navigation)
            if let error = navigation.libraryError {
                ContentUnavailableView("Library unavailable", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if library.entries.isEmpty {
                ContentUnavailableView("No saved stops", systemImage: "bus",
                                       description: Text("Stops from shared routes will appear here."))
            } else {
                searchBar
                GeometryReader { viewport in
                    ScrollViewReader { list in
                        let stops = matching
                        VStack(spacing: 0) {
                            stopMap(stops: stops) { id in
                                Task { @MainActor in
                                    await Task.yield()
                                    guard selectedID == id else { return }
                                    list.scrollTo(id, anchor: .top)
                                }
                            }
                            .frame(maxHeight: .infinity)
                            stopList(stops)
                                .frame(height: min(270, viewport.size.height * 0.45))
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(uiColor: .systemGroupedBackground))
        .onChange(of: locationManager.hasFix && locationManager.isAuthorized, initial: true) { _, _ in centerInitially() }
        .onChange(of: navigation.libraryRevision) { _, _ in
            if selected == nil { selectedID = nil }
            centerInitially()
            rebuildLines()
        }
        .onChange(of: search) { _, _ in clearHiddenSelection() }
        .onChange(of: field) { _, _ in clearHiddenSelection() }
        .sheet(item: $editing) { stop in
            WaypointNameEditor(stop: stop) { title, names in
                try navigation.renameStop(stop.id, title: title, translations: names)
            }
            .routeGenerationFooter(navigation)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Picker("Search stops by", selection: $field) {
                Text("Stop name").tag(SearchField.name)
                Text("Stop number").tag(SearchField.stopNumber)
                Text("Route number").tag(SearchField.routeNumber)
            }
            .pickerStyle(.menu)
            TextField(searchPrompt, text: $search)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(field != .name)
                .submitLabel(.search)
            if !search.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly)
            }
        }
        .padding(.horizontal)
    }

    private var searchPrompt: LocalizedStringKey {
        switch field {
        case .name: "Search stop names"
        case .stopNumber: "Search stop numbers"
        case .routeNumber: "Search route numbers"
        }
    }

    private func stopList(_ stops: [StopLibraryEntry]) -> some View {
        let visible = stops.filter(isInView)
        let outside = stops.filter { !isInView($0) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if stops.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
                ForEach(visible) { card($0) }
                if !outside.isEmpty, viewport != nil {
                    Text("Not in view")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(outside) { card($0) }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func card(_ stop: StopLibraryEntry) -> some View {
        let selected = selectedID == stop.id
        return HStack(alignment: .top, spacing: 8) {
            Button {
                select(stop)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text("🚏 #\(number(stop)) - \(displayName(stop))")
                        .font(.headline)
                        .multilineTextAlignment(.leading)
                    StopRouteChips(routes: stop.numberedRoutes)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button {
                editing = stop
            } label: {
                Image(systemName: "pencil")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Edit stop names")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 15).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .id(stop.id)
    }

    private func stopMap(stops: [StopLibraryEntry], onMapSettled: @escaping (Int64) -> Void) -> some View {
        GeometryReader { geometry in
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                UserAnnotation()
                ForEach(lines) { line in
                    ForEach(line.polylines.indices, id: \.self) { index in
                        MapPolyline(line.polylines[index]).stroke(.white.opacity(0.9), lineWidth: 8)
                        MapPolyline(line.polylines[index]).stroke(line.route.color.swiftUIColor, lineWidth: 5)
                    }
                }
                ForEach(markers(stops, size: geometry.size)) { marker in
                    Annotation("", coordinate: marker.stop.identity.coordinate.clCoordinate, anchor: .center) {
                        mapMarker(marker, onSelect: onMapSettled)
                    }
                }
            }
            .mapControls { MapUserLocationButton(); MapScaleView() }
            .onMapCameraChange(frequency: .onEnd) { context in
                viewport = context.rect
                mapWidth = geometry.size.width
                rebuildLines()
                if let pendingScroll {
                    self.pendingScroll = nil
                    onMapSettled(pendingScroll)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                mapWidth = width
                rebuildLines()
            }
        }
    }

    private struct Marker: Identifiable {
        let stop: StopLibraryEntry
        let dot: CGRect
        var showsName = false
        var id: Int64 { stop.id }
    }

    private func markers(_ stops: [StopLibraryEntry], size: CGSize) -> [Marker] {
        guard let rect = viewport, rect.width > 0, rect.height > 0 else {
            return selected.map { [Marker(stop: $0, dot: .zero, showsName: true)] } ?? []
        }
        let priority = stops.filter(isInView).sorted {
            if ($0.id == selectedID) != ($1.id == selectedID) { return $0.id == selectedID }
            if $0.numberedRoutes.count != $1.numberedRoutes.count {
                return $0.numberedRoutes.count > $1.numberedRoutes.count
            }
            return $0.id < $1.id
        }
        var markers: [Marker] = []
        for stop in priority {
            let point = MKMapPoint(stop.identity.coordinate.clCoordinate)
            let x = (wrappedX(point.x, in: rect) - rect.minX) / rect.width * size.width
            let y = (point.y - rect.minY) / rect.height * size.height
            let dot = CGRect(x: x - 10, y: y - 10, width: 20, height: 20)
            guard !markers.contains(where: { $0.dot.intersects(dot) }) else { continue }
            markers.append(Marker(stop: stop, dot: dot))
            if markers.count == 100 { break }
        }
        var occupied = markers.map(\.dot)
        for index in markers.indices {
            let dot = markers[index].dot
            let label = CGRect(x: dot.midX - 59, y: dot.maxY, width: 118, height: 21)
            guard markers[index].id == selectedID ||
                    (CGRect(origin: .zero, size: size).contains(label)
                        && !occupied.contains(where: { $0.intersects(label) && $0 != dot })) else { continue }
            markers[index].showsName = true
            occupied.append(label)
        }
        return markers
    }

    private func mapMarker(_ marker: Marker, onSelect: @escaping (Int64) -> Void) -> some View {
        let stop = marker.stop
        let selected = selectedID == stop.id
        let diameter = min(14, 6 + 2 * sqrt(Double(stop.numberedRoutes.count)))
        return Button {
            select(stop)
            onSelect(stop.id)
        } label: {
            Circle()
                .fill(selected ? Color.accentColor : Color.primary)
                .strokeBorder(.background, lineWidth: 1.5)
                .frame(width: diameter, height: diameter)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    if marker.showsName {
                        Text(displayName(stop))
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .frame(maxWidth: 118)
                            .fixedSize(horizontal: true, vertical: true)
                            .background(.regularMaterial, in: Capsule())
                            .alignmentGuide(.bottom) { $0[.top] }
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop \(number(stop)), \(displayName(stop))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select(_ stop: StopLibraryEntry) {
        selectedID = stop.id
        pendingScroll = stop.id
        rebuildLines()
        withAnimation(.easeInOut(duration: 0.25)) {
            camera = .camera(MapCamera(centerCoordinate: stop.identity.coordinate.clCoordinate, distance: 1_700))
        }
    }

    private func clearHiddenSelection() {
        if let selectedID, !matching.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
            pendingScroll = nil
            lines = []
        }
    }

    private func rebuildLines() {
        guard let viewport, let selected else {
            lines = []
            return
        }
        lines = LibraryMapLayout.make(routes: selected.routes, visibleRect: viewport, width: mapWidth, selectedID: nil)
    }

    private func centerInitially() {
        guard !centeredOnUser, selectedID == nil, !camera.positionedByUser else { return }
        if locationManager.isAuthorized, let coordinate = locationManager.userCoordinate {
            centeredOnUser = true
            camera = .camera(MapCamera(centerCoordinate: coordinate, distance: 6_000))
        } else if let first = library.entries.first {
            camera = .camera(MapCamera(centerCoordinate: first.identity.coordinate.clCoordinate, distance: 6_000))
        }
    }

    private func isInView(_ stop: StopLibraryEntry) -> Bool {
        guard let viewport else { return true }
        let point = MKMapPoint(stop.identity.coordinate.clCoordinate)
        return viewport.contains(MKMapPoint(x: wrappedX(point.x, in: viewport), y: point.y))
    }

    private func wrappedX(_ x: Double, in rect: MKMapRect) -> Double {
        let world = MKMapRect.world.width
        return x + ((rect.midX - x) / world).rounded() * world
    }

    private func number(_ stop: StopLibraryEntry) -> String {
        stop.identity.number(stopCount: library.entries.count)
    }

    private func displayName(_ stop: StopLibraryEntry) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        let names = StopLink(identity: stop.identity).displayNames(original: [:], title: nil)
        return StreetNameNormalizer.displayName(LocalizedText(names), language: language, translates: translatesNames)
            ?? String(localized: "Unnamed stop")
    }
}

struct StopRouteChips: View {
    let routes: [SavedRoute]

    var body: some View {
        RouteChipRows {
            ForEach(routes) { route in
                RouteNumberChip(number: route.routeNumber, color: route.color, compact: true)
                    .accessibilityLabel("Route \(route.routeNumber)")
            }
        }
    }
}

private struct RouteChipRows: Layout {
    private let spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (chip, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            chip.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        return subviews.map { chip in
            let ideal = chip.sizeThatFits(.unspecified)
            let size = ideal.width > width ? chip.sizeThatFits(ProposedViewSize(width: width, height: nil)) : ideal
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}
