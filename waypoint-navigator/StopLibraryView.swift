import CoreLocation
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
    private enum SortOrder: Hashable { case distance, number, name }

    @Environment(\.locale) private var locale
    @AppStorage(DrivePreferences.bilingualNamesKey) private var translatesNames = true
    @State private var field = SearchField.name
    @State private var search = ""
    @State private var stopNumber = ""
    @State private var routeQuery = LibraryRouteQuery(mode: .number)
    @State private var showsRouteNumberPad = false
    @State private var sortOrder = SortOrder.distance
    @FocusState private var searchFocused: Bool
    @ScaledMetric(relativeTo: .caption2) private var mapLabelPointSize: CGFloat = 11
    @State private var selectedID: Int64?
    @State private var editing: StopLibraryEntry?
    @State private var stopCardRouteAction: (() -> Void)?
    @State private var camera: MapCameraPosition = .automatic
    @State private var mapHeading = 0.0
    @State private var viewport: MKMapRect?
    @State private var lines: [LibraryMapLayout.Line] = []
    @State private var pillRotations: [Int64: Angle] = [:]
    @State private var pendingScroll: Int64?
    @State private var centeredOnUser = false

    private var library: StopLibrary { navigation.stopLibrary }
    private var selected: StopLibraryEntry? { selectedID.flatMap { library.byID[$0] } }

    private var matching: [StopLibraryEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.entries.filter { stop in
            switch field {
            case .name:
                return query.isEmpty || displayName(stop).localizedStandardContains(query) || stop.identity.names.contains {
                    !StreetNameNormalizer.isMetadata($0.key) && $0.value.localizedStandardContains(query)
                }
            case .stopNumber:
                return stopNumber.isEmpty || Int64(stopNumber) == stop.id ||
                    String(stop.id).hasPrefix(stopNumber) || number(stop).hasPrefix(stopNumber)
            case .routeNumber:
                return routeQuery.formattedNumber.isEmpty || stop.numberedRoutes.contains(where: routeQuery.matches)
            }
        }
    }

    private var searchText: String {
        switch field {
        case .name: search
        case .stopNumber: stopNumber
        case .routeNumber: routeQuery.formattedNumber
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
                            sortMenu
                            stopList(stops)
                                .frame(height: min(250, viewport.size.height * 0.42))
                        }
                    }
                }
                if field == .routeNumber, showsRouteNumberPad {
                    LibraryNumberPad(routes: navigation.routes, query: $routeQuery) { showsRouteNumberPad = false }
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(uiColor: .systemGroupedBackground))
        .onChange(of: locationManager.hasFix && locationManager.isAuthorized, initial: true) { _, _ in centerInitially() }
        .onChange(of: navigation.libraryRevision, initial: true) { _, _ in
            if selected == nil { deselect() }
            centerInitially()
            let networkLines = LibraryMapLayout.networkLines(for: navigation.routes)
            lines = networkLines
            let paths = Dictionary(uniqueKeysWithValues: networkLines.map { ($0.id, $0.segments) })
            pillRotations = Dictionary(uniqueKeysWithValues: library.entries.compactMap { stop in
                guard !stop.isTerminus, stop.numberedRoutes.count > 1,
                      let rotation = LibraryMapLayout.stopPillRotation(
                        at: stop.identity.coordinate.clCoordinate,
                        paths: stop.routes.flatMap({ paths[$0.id] ?? [] })
                      ) else { return nil }
                return (stop.id, rotation)
            })
        }
        .onChange(of: searchText) { _, _ in clearHiddenSelection() }
        .onChange(of: field) { _, field in
            searchFocused = field == .stopNumber
            showsRouteNumberPad = field == .routeNumber
            clearHiddenSelection()
        }
        .sheet(item: $editing, onDismiss: completeStopCardRouteAction) { stop in
            WaypointNameEditor(stop: stop, number: number(stop), navigation: navigation, onRouteAction: { action in
                stopCardRouteAction = action
                editing = nil
            }) { title, names in
                try navigation.renameStop(stop.id, title: title, translations: names)
            }
            .routeGenerationFooter(navigation)
        }
    }

    private func completeStopCardRouteAction() {
        let action = stopCardRouteAction
        stopCardRouteAction = nil
        action?()
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Picker("Search stops by", selection: $field) {
                Text("Stop name").tag(SearchField.name)
                Text("Stop number").tag(SearchField.stopNumber)
                Text("Route number").tag(SearchField.routeNumber)
            }
            .pickerStyle(.menu)
            if field == .routeNumber {
                LibraryRouteNumberField(routes: navigation.routes, query: $routeQuery, showsNumberPad: $showsRouteNumberPad)
            } else {
                TextField(field == .name ? "Search stop names" : "Search stop numbers", text: searchBinding)
                    .id(field)
                    .focused($searchFocused)
                    .keyboardType(field == .stopNumber ? .numberPad : .default)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled(field != .name)
                    .submitLabel(.search)
                if !searchText.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { searchBinding.wrappedValue = "" }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .padding(.horizontal)
    }

    private var searchBinding: Binding<String> {
        if field == .name { return $search }
        return Binding(get: { stopNumber }, set: { input in
            stopNumber = input.compactMap(\.wholeNumberValue).filter { (0...9).contains($0) }.map(String.init).joined()
        })
    }

    private var sortMenu: some View {
        HStack {
            Spacer()
            Picker("Sort stops by", selection: $sortOrder) {
                Text("Distance").tag(SortOrder.distance)
                Text("Stop number").tag(SortOrder.number)
                Text("Alphabetical").tag(SortOrder.name)
            }
            .pickerStyle(.menu)
        }
        .padding(.horizontal)
    }

    private func sortedStops(_ stops: [StopLibraryEntry]) -> [StopLibraryEntry] {
        switch sortOrder {
        case .number:
            return stops.sorted { $0.id < $1.id }
        case .name:
            return stops.map { ($0, displayName($0)) }.sorted {
                let order = $0.1.localizedStandardCompare($1.1)
                return order == .orderedSame ? $0.0.id < $1.0.id : order == .orderedAscending
            }.map(\.0)
        case .distance:
            guard locationManager.isAuthorized, let location = locationManager.latestFix else {
                return stops.sorted { $0.id < $1.id }
            }
            let distances: [(stop: StopLibraryEntry, metres: CLLocationDistance)] = stops.map { stop in
                let point = stop.identity.coordinate
                let stopLocation = CLLocation(latitude: point.latitude, longitude: point.longitude)
                return (stop, location.distance(from: stopLocation))
            }
            return distances.sorted {
                $0.metres == $1.metres ? $0.stop.id < $1.stop.id : $0.metres < $1.metres
            }.map(\.stop)
        }
    }

    private func stopList(_ stops: [StopLibraryEntry]) -> some View {
        let ordered = sortedStops(stops)
        let visible = ordered.filter(isInView)
        let outside = ordered.filter { !isInView($0) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if stops.isEmpty {
                    ContentUnavailableView.search(text: searchText)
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
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: deselect)
        }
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
            .accessibilityLabel("Open stop card")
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
            let visibleMarkers = markers(stops, size: geometry.size)
            let highlightedRoutes = Set(selected?.routes.map(\.id) ?? [])
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                UserAnnotation()
                ForEach(lines) { line in
                    ForEach(line.polylines.indices, id: \.self) { index in
                        let highlighted = highlightedRoutes.contains(line.id)
                        MapPolyline(line.polylines[index])
                            .stroke(line.route.color.swiftUIColor.opacity(highlighted ? 0.9 : 0.5),
                                    lineWidth: highlighted ? 2.5 : 1.25)
                    }
                }
                ForEach(visibleMarkers) { marker in
                    Annotation("", coordinate: marker.stop.identity.coordinate.clCoordinate, anchor: .center) {
                        mapMarker(marker, onSelect: onMapSettled)
                    }
                }
            }
            .onTapGesture { point in
                // Annotation buttons handle their own taps.
                if visibleMarkers.contains(where: { $0.dot.contains(point) }) { return }
                if let marker = visibleMarkers.first(where: { $0.numberLabel?.bounds.contains(point) == true || $0.nameLabel?.bounds.contains(point) == true }) {
                    select(marker.stop)
                    onMapSettled(marker.id)
                } else {
                    deselect()
                }
            }
            .mapControls { MapUserLocationButton(); MapScaleView() }
            .onMapCameraChange(frequency: .onEnd) { context in
                mapHeading = context.camera.heading
                viewport = context.rect
                if let pendingScroll {
                    self.pendingScroll = nil
                    onMapSettled(pendingScroll)
                }
            }
        }
    }

    private struct MarkerLabel {
        let text: String
        let bounds: CGRect
        let pointSize: CGFloat
    }

    private struct Marker: Identifiable {
        let stop: StopLibraryEntry
        let dot: CGRect
        var numberLabel: MarkerLabel?
        var nameLabel: MarkerLabel?
        var id: Int64 { stop.id }
    }

    private func markers(_ stops: [StopLibraryEntry], size: CGSize) -> [Marker] {
        guard let rect = viewport, rect.width > 0, rect.height > 0 else {
            return selected.map { [Marker(stop: $0, dot: .zero)] } ?? []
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
        guard size.width > 0, size.height > 0 else { return markers }
        let mapBounds = CGRect(origin: .zero, size: size)
        let titles = markers.map { "#\(number($0.stop))" }
        let font = UIFont.monospacedDigitSystemFont(ofSize: mapLabelPointSize, weight: .semibold)
        let sizes = titles.map { title in
            CGSize(width: ceil((title as NSString).size(withAttributes: [.font: font]).width) + 10,
                   height: ceil(font.lineHeight) + 6)
        }
        let dots = markers.map { $0.dot.insetBy(dx: 3, dy: 3) }
        var numberBounds: [CGRect] = []
        for index in markers.indices {
            guard let position = numberPosition(size: sizes[index], near: markers[index].dot, in: mapBounds,
                                                dots: dots, numbers: numberBounds) else {
                // A crowded viewport can require rearranging numbers already positioned.
                packNumbers(titles, sizes: sizes, markers: &markers, in: mapBounds)
                numberBounds = markers.compactMap { $0.numberLabel?.bounds }
                break
            }
            markers[index].numberLabel = MarkerLabel(text: titles[index], bounds: position, pointSize: mapLabelPointSize)
            numberBounds.append(position)
        }

        // The marker order already gives stops with more service first choice of name space.
        var occupied = dots + numberBounds
        for index in markers.indices {
            let marker = markers[index]
            guard marker.stop.numberedRoutes.count > 1 || marker.id == selectedID else { continue }
            guard let number = marker.numberLabel?.bounds else { continue }
            let width = min(114, 2 * min(number.midX, size.width - number.midX))
            guard width >= 48 else { continue }
            let bounds = CGRect(x: number.midX - width / 2, y: number.maxY + 1, width: width, height: number.height)
            guard mapBounds.contains(bounds), !occupied.contains(where: { $0.intersects(bounds) }) else { continue }
            markers[index].nameLabel = MarkerLabel(text: displayName(marker.stop), bounds: bounds, pointSize: mapLabelPointSize)
            occupied.append(bounds)
        }
        return markers
    }

    private func numberPosition(size: CGSize, near dot: CGRect, in map: CGRect,
                                dots: [CGRect], numbers: [CGRect]) -> CGRect? {
        guard size.width <= map.width, size.height <= map.height else { return nil }
        func frame(x: CGFloat, y: CGFloat) -> CGRect {
            CGRect(x: max(map.minX, min(x, map.maxX - size.width)),
                   y: max(map.minY, min(y, map.maxY - size.height)), width: size.width, height: size.height)
        }
        let centeredX = dot.midX - size.width / 2
        let centeredY = dot.midY - size.height / 2
        let nearby = [
            frame(x: centeredX, y: dot.maxY),
            frame(x: centeredX, y: dot.minY - size.height),
            frame(x: dot.maxX, y: centeredY),
            frame(x: dot.minX - size.width, y: centeredY)
        ]
        let clearNumbers = nearby.filter { candidate in !numbers.contains { $0.intersects(candidate) } }
        if let clear = clearNumbers.first(where: { candidate in !dots.contains { $0.intersects(candidate) } }) {
            return clear
        }
        if let clear = clearNumbers.first { return clear }

        // Look for the closest open position when another marker occupies each side.
        var closest: CGRect?
        var bestDistance = CGFloat.infinity
        let stepX = max(1, size.width / 2)
        let stepY = max(1, size.height / 2)
        for y in stride(from: map.minY, through: map.maxY, by: stepY) {
            for x in stride(from: map.minX, through: map.maxX, by: stepX) {
                let candidate = frame(x: x, y: y)
                let distance = hypot(candidate.midX - dot.midX, candidate.midY - dot.midY)
                guard distance < bestDistance, !numbers.contains(where: { $0.intersects(candidate) }) else { continue }
                closest = candidate
                bestDistance = distance
            }
        }
        return closest
    }

    private func packNumbers(_ titles: [String], sizes: [CGSize], markers: inout [Marker], in map: CGRect) {
        let count = markers.count
        guard count > 0, let width = sizes.map(\.width).max(), let height = sizes.first?.height else { return }
        let best = (1...count).map { columns in
            let rows = (count + columns - 1) / columns
            let cell = CGSize(width: map.width / CGFloat(columns), height: map.height / CGFloat(rows))
            return (columns: columns, cell: cell, scale: min((cell.width - 1) / width, (cell.height - 1) / height))
        }.max { $0.scale < $1.scale }
        guard let best else { return }
        let scale = min(1, max(0.01, best.scale))
        var slots = (0..<count).map { index in
            CGPoint(x: map.minX + (CGFloat(index % best.columns) + 0.5) * best.cell.width,
                    y: map.minY + (CGFloat(index / best.columns) + 0.5) * best.cell.height)
        }
        for index in markers.indices {
            let dot = markers[index].dot
            guard let slot = slots.indices.min(by: {
                hypot(slots[$0].x - dot.midX, slots[$0].y - dot.midY) <
                    hypot(slots[$1].x - dot.midX, slots[$1].y - dot.midY)
            }) else { break }
            let center = slots.remove(at: slot)
            let width = sizes[index].width * scale
            let height = sizes[index].height * scale
            let bounds = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
            markers[index].numberLabel = MarkerLabel(text: titles[index], bounds: bounds, pointSize: mapLabelPointSize * scale)
        }
    }

    private func mapMarker(_ marker: Marker, onSelect: @escaping (Int64) -> Void) -> some View {
        let stop = marker.stop
        let selected = selectedID == stop.id
        let multiRoute = stop.numberedRoutes.count > 1
        let isTerminus = stop.isTerminus
        let width: CGFloat = isTerminus ? 17 : (multiRoute ? 17 : 9)
        let height: CGFloat = isTerminus ? 17 : 9
        let rotation = pillRotations[stop.id].map { $0 - .degrees(mapHeading) } ?? .zero
        return Button {
            select(stop)
            onSelect(stop.id)
        } label: {
            Capsule()
                .fill(.white)
                .strokeBorder(.black, lineWidth: 1.5)
                .frame(width: width, height: height)
                .background {
                    if selected {
                        Capsule().strokeBorder(Color.accentColor, lineWidth: 2).padding(-2)
                    }
                }
                .rotationEffect(rotation)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
                .overlay {
                    if let label = marker.numberLabel {
                        let dx = label.bounds.midX - marker.dot.midX
                        let dy = label.bounds.midY - marker.dot.midY
                        if hypot(dx, dy) > max(label.bounds.width, label.bounds.height) + 14 {
                            Path { path in
                                path.move(to: CGPoint(x: 10, y: 10))
                                path.addLine(to: CGPoint(x: 10 + dx, y: 10 + dy))
                            }
                            .stroke(.secondary.opacity(0.55), lineWidth: 1)
                            .allowsHitTesting(false)
                        }
                        Text(verbatim: label.text)
                            .font(.system(size: label.pointSize, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                            .frame(width: label.bounds.width, height: label.bounds.height)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                            .offset(x: label.bounds.midX - marker.dot.midX, y: label.bounds.midY - marker.dot.midY)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    if let label = marker.nameLabel {
                        Text(verbatim: label.text)
                            .font(.system(size: label.pointSize, weight: .semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .frame(width: label.bounds.width, height: label.bounds.height)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                            .offset(x: label.bounds.midX - marker.dot.midX, y: label.bounds.midY - marker.dot.midY)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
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
        withAnimation(.easeInOut(duration: 0.25)) {
            camera = .camera(MapCamera(centerCoordinate: stop.identity.coordinate.clCoordinate, distance: 1_700))
        }
    }

    private func clearHiddenSelection() {
        if let selectedID, !matching.contains(where: { $0.id == selectedID }) {
            deselect()
        }
    }

    private func deselect() {
        selectedID = nil
        pendingScroll = nil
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
        return stop.displayName(language: language, translates: translatesNames)
    }
}

struct StopRouteChips: View {
    let routes: [SavedRoute]
    var centered = false

    var body: some View {
        RouteChipRows(centered: centered) {
            ForEach(routes) { route in
                RouteNumberChip(number: route.routeNumber, color: route.color, compact: true)
                    .accessibilityLabel("Route \(route.routeNumber)")
            }
        }
    }
}

struct RouteChipRows: Layout {
    var centered = false
    private let spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let positions = frames(for: subviews, width: bounds.width)
        let rowWidths = centered ? Dictionary(grouping: positions, by: \.minY).mapValues {
            $0.map(\.maxX).max() ?? 0
        } : [:]
        for (chip, frame) in zip(subviews, positions) {
            let offset = rowWidths[frame.minY].map { max(0, bounds.width - $0) / 2 } ?? 0
            chip.place(at: CGPoint(x: bounds.minX + frame.minX + offset, y: bounds.minY + frame.minY),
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
