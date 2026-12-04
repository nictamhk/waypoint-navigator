import SwiftUI
import MapKit
import UIKit
import NavigationCore

@MainActor
private struct PlannerFullScreenPresentation: Identifiable {
    enum Content {
        case driver(RouteSnapshot, DriveSessionModel, routeNumber: String, routeName: String, routeColor: Color)
        case routeLibrary
    }

    let id = UUID()
    let content: Content
}

struct WaypointMapView: View {
    @State private var locationManager = LocationManager()
    @State private var routeViewModel = RouteViewModel()
    @State private var cameraPosition: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    @State private var hasCentredOnUser = false
    @State private var isEditingWaypoints = false
    private struct WaypointDrag {
        let id: UUID
        let translation: CGSize
    }
    @GestureState private var waypointDrag: WaypointDrag?
    private let waypointMapCoordinateSpace = "waypointEditorMap"
    @State private var isShowingSaveForm = false
    @State private var isGeneratingRouteName = false
    @State private var isConfirmingRouteOverwrite = false
    @State private var pendingRouteOverwriteNumber = ""
    @State private var routeNumberDigits = ""
    @State private var routeNumberPrefix = ""
    @State private var routeNumberSuffix = ""
    @State private var includesRoutePrefix = false
    @State private var includesRouteSuffix = false
    @State private var routeNameInput = ""
    @State private var selectedRouteColor: Color = .blue
    @State private var routeSummaryColor = Color(hue: Double.random(in: 0...1), saturation: 0.76, brightness: 0.72)
    @State private var routeSummaryColorRouteID: String?
    @State private var routeCreationMode: RouteCreationMode = .manual
    @State private var fullScreenPresentation: PlannerFullScreenPresentation?
    @State private var isPreparingDrive = false
    @State private var savedRoutes: [SavedRoute] = []
    @State private var selectedPresetID: UUID?
    @State private var isPresetChooserExpanded = true
    @State private var presetError: String?
    @State private var presetSearchText = ""
    private enum PlaceField: String { case start = "Start", end = "End", stop = "Stop" }
    @State private var placeField: PlaceField?
    @State private var automaticDestination: MapWaypoint?
    @State private var stopIntervalMeters = 1_000.0
    @State private var stopIntervalInput = "1000"
    @State private var isExpressModeEnabled = false
    @State private var isShowingExpressHelp = false
    @State private var isGeneratingRoute = false
    @State private var isShowingOSMFailureAlert = false
    @State private var automaticStopMode: AutomaticStopMode = .regular
    @State private var tripHours = 2.0
    @State private var modeSuggestion: ModeSuggestion?
    /// True once the user has answered the "switch mode?" prompt for this route, so retries do not ask again.
    @State private var hasAnsweredModePrompt = false
    @State private var hasGeneratedAutomaticRoute = false
    @State private var areAutomaticControlsExpanded = true
    @State private var automaticRouteTask: Task<Void, Never>?
    @State private var automaticGenerationID = UUID()
    @State private var addressQuery = ""
    @State private var addressResults: [AddressSearchResult] = []
    @State private var isSearchingAddress = false
    @State private var activeAddressSearch: MKLocalSearch?
    @State private var addressSearchGeneration = UUID()
    @State private var addressSearchMessage: String?
    @State private var visibleRegion: MKCoordinateRegion?
    @State private var isMapExpanded = false
    @FocusState private var isAddressSearchFocused: Bool
    @FocusState private var isRouteNumberFocused: Bool
    @State private var editingWaypoint: MapWaypoint?
    @State private var routeSummaryNumber: String?
    @State private var routeSummaryName: String?
    @State private var drivePreparationError: String?

    @Environment(\.openURL) private var openURL

    private var routeSummaryTaskID: String {
        routeViewModel.routeTaskID + "|" + routeViewModel.waypoints.map { $0.title ?? "" }.joined(separator: "|")
    }

    var body: some View {
        // Read the model once per redraw so SwiftUI reliably refreshes the map content.
        let waypoints = routeViewModel.waypoints
        let legs = routeViewModel.legs

        GeometryReader { geometry in
            let compactAutomaticSetup = routeCreationMode == .automatic && !hasGeneratedAutomaticRoute
            let mapHeight: CGFloat = {
                if isMapExpanded {
                    return min(max(geometry.size.height * (routeCreationMode == .automatic ? 0.28 : 0.40), 210), 520)
                }
                if routeCreationMode == .automatic {
                    return min(max(geometry.size.height * 0.23, 150), 230)
                }
                return min(max(geometry.size.height * 0.29, 180), 280)
            }()
            VStack(spacing: 10) {
                if routeCreationMode == .automatic, placeField != nil {
                    ScrollView {
                        VStack(spacing: 10) {
                            addressSearchPanel(isAutomatic: true)
                            if !isAddressSearchFocused {
                                mapPreview(waypoints: waypoints, legs: legs)
                                    .frame(height: isMapExpanded ? 320 : 260)
                            }
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    routeHeader

                    routeModePicker

                    if (routeCreationMode != .loadPreset || routeViewModel.loadedPreset != nil) {
                        if compactAutomaticSetup {
                            mapPreview(waypoints: waypoints, legs: legs)
                                .frame(minHeight: isMapExpanded ? 320 : 260)
                                .frame(maxHeight: .infinity)
                        } else {
                            mapPreview(waypoints: waypoints, legs: legs)
                                .frame(height: mapHeight)
                        }
                    }

                    routeModePanel(
                        waypoints: waypoints,
                        isCompact: isMapExpanded
                    )
                        .frame(maxWidth: .infinity, maxHeight: compactAutomaticSetup ? nil : .infinity, alignment: .top)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .task { locationManager.start() }
        .task(id: routeSummaryTaskID) {
            let taskID = routeSummaryTaskID
            await routeViewModel.updateRoute()
            await updateRouteSummarySuggestions(for: taskID)
        }
        .onChange(of: locationManager.hasFix) { _, hasFix in centreOnUserOnce(hasFix: hasFix) }
        .sheet(isPresented: $isShowingSaveForm) { saveRouteForm }
        .sheet(item: $editingWaypoint) { waypoint in
            WaypointNameEditor(waypoint: waypoint) { title, overrides in
                routeViewModel.updateWaypointNames(id: waypoint.id, title: title, overrides: overrides)
                editingWaypoint = nil
            }
        }
        .fullScreenCover(item: $fullScreenPresentation, onDismiss: { refreshSavedRoutes() }) { presentation in
            switch presentation.content {
            case .driver(let snapshot, let session, let routeNumber, let routeName, let routeColor):
                DriverView(snapshot: snapshot, session: session,
                           routeNumber: routeNumber, routeName: routeName, routeColor: routeColor)
            case .routeLibrary:
                RouteLibraryView(locationManager: locationManager) { route, reversed in
                    routeViewModel.loadSavedRoute(route, reversed: reversed)
                    selectedPresetID = route.id
                    isPresetChooserExpanded = false
                    automaticDestination = nil
                    focusMap(on: route)
                }
            }
        }
        .alert("Route Can't Start", isPresented: Binding(
            get: { drivePreparationError != nil },
            set: { if !$0 { drivePreparationError = nil } }
        )) {
            Button("OK", role: .cancel) { drivePreparationError = nil }
        } message: {
            Text(drivePreparationError ?? "")
        }
        .alert("OSM Data Unavailable", isPresented: $isShowingOSMFailureAlert) {
            Button("Retry OSM Fetch") { generateAutomaticRoute() }
            Button("Use Default Stop Spacing") { generateAutomaticRoute(useDefaultSpacingAfterOSMFailure: true) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("OpenStreetMap stop data could not be fetched. You can retry, or continue with evenly spaced stops and address-based names.")
        }
        .alert("Switch Stop Mode?", isPresented: Binding(
            get: { modeSuggestion != nil },
            set: { isPresented in
                if !isPresented {
                    modeSuggestion = nil
                    routeViewModel.dismissModeSuggestion()
                }
            }
        ), presenting: modeSuggestion) { suggestion in
            Button(suggestion.suggested == .roadTrip ? "Switch to Road Trip" : "Switch to Regular") {
                automaticStopMode = suggestion.suggested
                hasAnsweredModePrompt = true
                generateAutomaticRoute()
            }
            Button(suggestion.suggested == .roadTrip ? "Keep Regular" : "Keep Road Trip") {
                hasAnsweredModePrompt = true
                generateAutomaticRoute()
            }
            Button("Cancel", role: .cancel) { }
        } message: { suggestion in
            Text(modeSuggestionMessage(suggestion))
        }
        .onChange(of: routeCreationMode) { _, mode in
            isMapExpanded = false
            placeField = nil
            automaticGenerationID = UUID()
            automaticRouteTask?.cancel()
            automaticRouteTask = nil
            isGeneratingRoute = false
            hasGeneratedAutomaticRoute = false
            areAutomaticControlsExpanded = true
            routeViewModel.resetDraft(defaultStart: locationManager.userCoordinate)
            automaticDestination = nil
            addressQuery = ""
            activeAddressSearch?.cancel()
            addressSearchGeneration = UUID()
            isSearchingAddress = false
            addressResults = []
            addressSearchMessage = nil
            selectedPresetID = nil
            presetSearchText = ""
            isEditingWaypoints = false
            editingWaypoint = nil
            isAddressSearchFocused = false
            if let coordinate = locationManager.userCoordinate {
                cameraPosition = .region(neighborhoodRegion(center: coordinate))
            }
            if mode == .loadPreset {
                refreshSavedRoutes()
                fullScreenPresentation = PlannerFullScreenPresentation(content: .routeLibrary)
            }
            isPresetChooserExpanded = true
        }
        .onChange(of: routeViewModel.savedRoute?.id) { _, _ in refreshSavedRoutes() }
    }

    // MARK: - Actions

    private func mapPreview(waypoints: [MapWaypoint], legs: [DrivingLeg]) -> some View {
        MapReader { mapProxy in
            let labeledWaypointIDs = nonOverlappingLabelIDs(for: waypoints, using: mapProxy)
            Map(position: $cameraPosition) {
                UserAnnotation()

                if routeViewModel.hasCompleteRoute {
                    ForEach(legs) { leg in
                        MapPolyline(leg.polyline)
                            .stroke(routeViewModel.savedRoute?.color.swiftUIColor ?? .red, lineWidth: 5)
                    }
                } else if let route = routeViewModel.savedRoute, route.polyline.count >= 2 {
                    MapPolyline(coordinates: route.polyline.map {
                        CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                    })
                    .stroke(route.color.swiftUIColor, lineWidth: 5)
                } else {
                    ForEach(legs) { leg in
                        MapPolyline(leg.polyline).stroke(.red, lineWidth: 5)
                    }
                }

                ForEach(waypoints) { waypoint in
                    let index = waypoints.firstIndex(where: { $0.id == waypoint.id }) ?? 0
                    Annotation("", coordinate: routeViewModel.displayedCoordinate(for: waypoint), anchor: .leading) {
                        HStack(spacing: 5) {
                            WaypointMarker(kind: routeViewModel.markerKind(for: waypoint))
                                .overlay(alignment: .topTrailing) {
                                    if routeViewModel.loadedReverseReviewStopIDs.contains(waypoint.id) {
                                        reverseReviewIcon
                                            .padding(2)
                                            .background(.regularMaterial, in: Circle())
                                            .offset(x: 5, y: -4)
                                    }
                                }
                            if labeledWaypointIDs.contains(waypoint.id) {
                                Text(waypointMapName(waypoint, index: index, count: waypoints.count))
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 3)
                                    .background(.regularMaterial, in: Capsule())
                                    .overlay(Capsule().stroke(.quaternary, lineWidth: 1))
                            }
                        }
                            .offset(waypointDrag?.id == waypoint.id ? waypointDrag?.translation ?? .zero : .zero)
                            .highPriorityGesture(
                                waypointDragGesture(for: waypoint, using: mapProxy),
                                including: canDragManualWaypoints ? .all : .none
                            )
                            .onTapGesture {
                                if canDragManualWaypoints {
                                    focusMap(on: waypoint)
                                } else if placeField != nil {
                                    if routeCreationMode == .automatic && placeField == .stop { return }
                                    selectPlace(at: waypoint.coordinate, title: waypoint.title)
                                } else if routeCreationMode != .loadPreset || isEditingWaypoints {
                                    routeViewModel.removeWaypoint(waypoint)
                                }
                            }
                    }
                }

                if routeCreationMode == .automatic, let automaticDestination {
                    Marker(automaticDestination.title ?? "Destination", coordinate: automaticDestination.coordinate)
                        .tint(.purple)
                }
            }
            .coordinateSpace(name: waypointMapCoordinateSpace)
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .onTapGesture { screenPoint in
                guard !isGeneratingRoute, !isPreparingDrive, !canDragManualWaypoints,
                      placeField != nil || !(routeCreationMode == .automatic && hasGeneratedAutomaticRoute) else { return }
                handleMapTap(at: screenPoint, using: mapProxy)
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleRegion = context.region
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(.quaternary, lineWidth: 1)
        }
        .overlay(alignment: .bottomTrailing) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) { isMapExpanded.toggle() }
            } label: {
                Image(systemName: isMapExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(10)
                    .background(.regularMaterial, in: Circle())
            }
            .accessibilityLabel(isMapExpanded ? "Shrink map" : "Expand map")
            .padding(10)
        }
    }

    private var canDragManualWaypoints: Bool {
        routeCreationMode == .manual && isEditingWaypoints && placeField == nil &&
            !isPreparingDrive && !routeViewModel.isSavingRoute && !routeViewModel.isRefreshingRoute
    }

    /// Preview with a screen-space offset and commit exactly once on release.
    /// The original map annotation stays at its coordinate during the gesture.
    private func waypointDragGesture(for waypoint: MapWaypoint, using mapProxy: MapProxy) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(waypointMapCoordinateSpace))
            .updating($waypointDrag) { value, state, _ in
                state = WaypointDrag(id: waypoint.id, translation: value.translation)
            }
            .onEnded { value in
                guard canDragManualWaypoints,
                      let start = mapProxy.convert(routeViewModel.displayedCoordinate(for: waypoint), to: .local),
                      let coordinate = mapProxy.convert(
                          CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height),
                          from: .local
                      ) else { return }
                routeViewModel.relocateManualWaypoint(id: waypoint.id, to: coordinate)
            }
    }

    private func handleMapTap(at screenPoint: CGPoint, using mapProxy: MapProxy) {
        guard let coordinate = mapProxy.convert(screenPoint, from: .local) else { return }
        if routeCreationMode == .loadPreset {
            guard routeViewModel.loadedPreset != nil, placeField == .stop || placeField == .end else { return }
        }
        selectPlace(at: coordinate, title: nil)
    }

    private var destination: MapWaypoint? {
        if routeCreationMode == .automatic { return automaticDestination }
        guard let last = routeViewModel.waypoints.last, last.id != routeViewModel.draftStart?.id else { return nil }
        return last
    }

    private func invalidateGeneratedStops() {
        guard hasGeneratedAutomaticRoute else { return }
        routeViewModel.removeWaypoints(at: IndexSet(routeViewModel.waypoints.indices.dropFirst()))
        hasGeneratedAutomaticRoute = false
    }

    private func selectPlace(at coordinate: CLLocationCoordinate2D, title: String?) {
        if routeCreationMode == .loadPreset {
            guard placeField == .stop || placeField == .end else { return }
            let replacingDestination = placeField == .end
            let fallback = replacingDestination ? "Destination" : "Stop \(routeViewModel.waypoints.count - 1)"
            guard let id = routeViewModel.editLoadedPreset(at: coordinate, title: title,
                                                           replacingDestination: replacingDestination) else { return }
            placeField = nil
            clearAddressSearch()
            Task {
                await routeViewModel.resolveWaypointName(id: id, fallback: title ?? fallback,
                                                         preservingTitle: title != nil)
            }
            return
        }
        if placeField == .start {
            chooseStart(at: coordinate, title: title)
            return
        }
        if routeCreationMode == .automatic && hasGeneratedAutomaticRoute && placeField == .stop {
            let id = routeViewModel.insertGeneratedRouteStop(at: coordinate, title: title)
            placeField = nil
            clearAddressSearch()
            if let id, let waypoint = routeViewModel.waypoints.first(where: { $0.id == id }) {
                let fallback = waypoint.title ?? "Stop"
                Task {
                    await routeViewModel.resolveWaypointName(id: id, fallback: fallback,
                                                             preservingTitle: title != nil)
                }
            }
            return
        }
        if routeCreationMode == .automatic {
            invalidateGeneratedStops()
            // A map pin is immediately usable for routing. Keep its title nil
            // until the stop-naming phase, so the display placeholder is never
            // mistaken for a user-selected place name.
            automaticDestination = MapWaypoint(coordinate: coordinate, title: title)
        } else {
            // A plain map tap appends; only explicitly selecting Add stop inserts
            // before the terminus. The marker role is derived from the current order.
            let replacingDestination = placeField == .end && destination != nil
            let fallbackIndex = max(1, routeViewModel.waypoints.count - (replacingDestination ? 1 : 0))
            let fallback = "Stop \(fallbackIndex)"
            let id = routeViewModel.selectManualWaypoint(at: coordinate, title: title ?? fallback,
                                                         insertBeforeDestination: placeField == .stop,
                                                         replaceDestination: replacingDestination)
            Task {
                await routeViewModel.resolveWaypointName(id: id, fallback: title ?? fallback,
                                                        preservingTitle: title != nil)
            }
        }
        placeField = nil
        clearAddressSearch()
    }

    private func searchAddresses(query rawQuery: String? = nil) async {
        let query = (rawQuery ?? addressQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let region = visibleRegion ?? cameraPosition.region {
            request.region = region
        } else if let userCoordinate = locationManager.userCoordinate {
            request.region = neighborhoodRegion(center: userCoordinate)
        }

        let generation = UUID()
        addressSearchGeneration = generation
        activeAddressSearch?.cancel()
        let search = MKLocalSearch(request: request)
        activeAddressSearch = search
        isSearchingAddress = true
        addressSearchMessage = nil

        do {
            let response = try await search.start()
            guard addressSearchGeneration == generation,
                  addressQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            addressResults = response.mapItems.prefix(5).map { AddressSearchResult(item: $0) }
            if addressResults.isEmpty {
                addressSearchMessage = "No matching addresses found."
            }
        } catch {
            guard addressSearchGeneration == generation else { return }
            if !(error is CancellationError) {
                addressSearchMessage = "Address search failed: \(error.localizedDescription)"
            }
        }
        if addressSearchGeneration == generation { isSearchingAddress = false }
    }

    private func submitAddressSearch() {
        let query = addressQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !isSearchingAddress else { return }
        addressResults = []
        addressSearchMessage = nil
        isAddressSearchFocused = false
        Task { await searchAddresses(query: query) }
    }

    private func selectAddress(_ result: AddressSearchResult) {
        let coordinate = result.item.placemark.coordinate
        let title = result.item.name ?? result.item.placemark.title
        selectPlace(at: coordinate, title: title)
        cameraPosition = .region(neighborhoodRegion(center: coordinate))
    }

    private func chooseStart(at coordinate: CLLocationCoordinate2D, title: String?, currentLocation: Bool = false) {
        if routeCreationMode == .automatic && hasGeneratedAutomaticRoute {
            routeViewModel.resetDraft(defaultStart: nil)
            hasGeneratedAutomaticRoute = false
        }
        routeViewModel.changeStart(to: coordinate, title: title, currentLocation: currentLocation)
        placeField = nil
        hasCentredOnUser = true
        cameraPosition = .region(neighborhoodRegion(center: coordinate))
        clearAddressSearch()
    }

    private func clearAddressSearch() {
        addressQuery = ""
        activeAddressSearch?.cancel()
        addressSearchGeneration = UUID()
        isSearchingAddress = false
        addressResults = []
        addressSearchMessage = nil
        isAddressSearchFocused = false
    }

    private func neighborhoodRegion(center: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: center, latitudinalMeters: 1_200, longitudinalMeters: 1_200)
    }

    private func waypointMapName(_ waypoint: MapWaypoint, index: Int, count: Int) -> String {
        if let title = waypoint.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return waypointTitle(at: index, count: count)
    }

    private func nonOverlappingLabelIDs(for waypoints: [MapWaypoint], using mapProxy: MapProxy) -> Set<UUID> {
        let projected = waypoints.compactMap { waypoint -> (MapWaypoint, CGPoint, String)? in
            guard let point = mapProxy.convert(routeViewModel.displayedCoordinate(for: waypoint), to: .local) else { return nil }
            let index = waypoints.firstIndex(where: { $0.id == waypoint.id }) ?? 0
            return (waypoint, point, waypointMapName(waypoint, index: index, count: waypoints.count))
        }
        let markerFrames = Dictionary(uniqueKeysWithValues: projected.map { item in
            (item.0.id, CGRect(x: item.1.x - 17, y: item.1.y - 17, width: 34, height: 34))
        })
        let priorityOrdered = projected.sorted { lhs, rhs in
            let lhsIsEndpoint = lhs.0.title == "Current Location" || lhs.0.title == "Destination"
            let rhsIsEndpoint = rhs.0.title == "Current Location" || rhs.0.title == "Destination"
            return lhsIsEndpoint && !rhsIsEndpoint
        }
        var acceptedFrames: [CGRect] = []
        var acceptedIDs: Set<UUID> = []
        for (waypoint, point, name) in priorityOrdered {
            let labelWidth = min(max(CGFloat(name.count) * 6.5 + 14, 52), 150)
            let labelFrame = CGRect(x: point.x + 20, y: point.y - 14, width: labelWidth, height: 28)
                .insetBy(dx: -5, dy: -4)
            let overlapsMarker = markerFrames.contains { id, frame in
                id != waypoint.id && frame.intersects(labelFrame)
            }
            guard !overlapsMarker, !acceptedFrames.contains(where: { $0.intersects(labelFrame) }) else { continue }
            acceptedFrames.append(labelFrame)
            acceptedIDs.insert(waypoint.id)
        }
        return acceptedIDs
    }

    private var routeModePicker: some View {
        Picker("Route setup", selection: $routeCreationMode) {
            ForEach(RouteCreationMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var routeModeControls: some View {
        switch routeCreationMode {
        case .manual:
            addressSearchPanel(isAutomatic: false)
        case .automatic:
            VStack(spacing: 2) {
                addressSearchPanel(isAutomatic: true)
                    .zIndex(2)
                automaticRoutePanel
                    .zIndex(1)
            }
        case .loadPreset:
            VStack(spacing: 2) {
                presetRoutePanel
                if routeViewModel.loadedPreset != nil {
                    addressSearchPanel(isAutomatic: false, isPreset: true)
                    if routeViewModel.savedRoute == nil {
                        Text("Unsaved changes · Save to keep this route, or reload the preset to discard changes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func routeModePanel(waypoints: [MapWaypoint], isCompact: Bool) -> some View {
        VStack(spacing: routeViewModel.hasCompleteRoute ? 0 : (routeCreationMode == .loadPreset ? 8 : 2)) {
            if routeCreationMode == .automatic && hasGeneratedAutomaticRoute {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        areAutomaticControlsExpanded.toggle()
                    }
                } label: {
                    HStack {
                        Text("Route settings")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: areAutomaticControlsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 4)
            }

            if (routeCreationMode != .automatic || !hasGeneratedAutomaticRoute || areAutomaticControlsExpanded) {
                routeModeControls
                    .zIndex(addressResults.isEmpty ? 0 : 20)
            }
            if !isCompact && routeCreationMode != .automatic
                && !routeViewModel.hasCompleteRoute {
                statusPanel(waypoints: waypoints)
            }
            if routeCreationMode != .automatic && (routeCreationMode != .loadPreset || routeViewModel.loadedPreset != nil)
                || hasGeneratedAutomaticRoute {
                waypointPanel(waypoints: waypoints)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity,
               maxHeight: routeCreationMode == .automatic && !hasGeneratedAutomaticRoute ? nil : .infinity,
               alignment: .top)
        .zIndex(2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(.quaternary, lineWidth: 1)
        }
    }

    private var automaticRoutePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Stop placement", selection: $automaticStopMode) {
                ForEach(AutomaticStopMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if automaticStopMode == .roadTrip {
                roadTripPresetSection
            } else {
                regularIntervalSection
            }

            HStack(spacing: 10) {
                Toggle("Expressway Usage", isOn: $isExpressModeEnabled)
                    .toggleStyle(.switch)
                Button { isShowingExpressHelp = true } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.title3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Express Mode help")
                Spacer()
            }

            Button(action: {
                hasAnsweredModePrompt = false
                generateAutomaticRoute()
            }) {
                HStack {
                    Spacer()
                    Text("Generate Route")
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isGenerateDisabled)

            if isGeneratingRoute {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("Generating waypoint list…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if routeViewModel.draftStart == nil {
                Text("Waiting for your current location to use as the start.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .alert("Express Mode", isPresented: $isShowingExpressHelp) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Route through highways are preferred when Express Mode is on")
        }
        .padding([.horizontal, .bottom], isMapExpanded ? 6 : 10)
        .padding(.top, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var isGenerateDisabled: Bool {
        let intervalInvalid = automaticStopMode == .regular && (Double(stopIntervalInput) ?? 0) <= 0
        return placeField != nil || routeViewModel.draftStart == nil || automaticDestination == nil
            || isGeneratingRoute || intervalInvalid
    }

    private var roadTripPresetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Time Between Stops")
                .font(.headline)
            HStack(spacing: 8) {
                ForEach([1.0, 2.0, 4.0], id: \.self) { hours in
                    Button(action: { tripHours = hours }) {
                        Text("\(Int(hours)) h")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(tripHours == hours ? .accentColor : .secondary)
                }
            }
            Text("Stops favour towns and cities, then rest stops and preferred chains, then attractions.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var regularIntervalSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Minimum Stop Interval")
                .font(.headline)
            HStack(spacing: 8) {
                ForEach([200.0, 300.0, 500.0, 1_000.0], id: \.self) { interval in
                    // Precompute values to simplify type-checking
                    let isSelected = (Double(stopIntervalInput) == interval)
                    let labelText: String = {
                        if interval == 1_000.0 { return "1 000 m" }
                        return "\(Int(interval)) m"
                    }()
                    let descriptor: String = {
                        switch interval {
                        case 200: return "LOCAL"
                        case 300: return "AREA"
                        case 500: return "REGIONAL"
                        default: return "EXPRESS"
                        }
                    }()

                    Button(action: {
                        stopIntervalMeters = interval
                        stopIntervalInput = formattedStopInterval(interval)
                    }) {
                        VStack(spacing: 2) {
                            Text(labelText)
                                .font(.caption.weight(.semibold))
                            Text(descriptor)
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .tracking(0.3)
                        }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? .accentColor : .secondary)
                }
            }
            HStack(spacing: 10) {
                Slider(value: Binding(
                    get: { min(max(stopIntervalMeters, 200), 1_000) },
                    set: { value in
                        stopIntervalMeters = value
                        stopIntervalInput = formattedStopInterval(value)
                    }
                ), in: 200...1_000, step: 10)
                TextField("m", text: $stopIntervalInput)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: stopIntervalInput) { _, value in
                        if let interval = Double(value), interval > 0 {
                            stopIntervalMeters = interval
                        }
                    }
                Text("m")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Wording for the "switch stop mode?" prompt.
    private func modeSuggestionMessage(_ suggestion: ModeSuggestion) -> String {
        let kilometres = String(format: "%.0f km", suggestion.distance / 1_000)
        let minutes = Int((suggestion.travelTime / 60).rounded())
        let duration = minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
        switch suggestion.suggested {
        case .roadTrip:
            return "This route takes about \(duration) (\(kilometres)). Road Trip mode spaces stops by drive time "
                + "and favours towns, rest stops and attractions. Switch to Road Trip mode?"
        case .regular:
            return "This route is only \(kilometres). Regular mode spaces stops by distance at bus stops and "
                + "intersections, which suits shorter routes. Switch to Regular mode?"
        }
    }

    private func formattedStopInterval(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private var presetRoutePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if routeViewModel.loadedPreset != nil {
                    Button {
                        withAnimation { isPresetChooserExpanded.toggle() }
                    } label: {
                        Label("Choose a saved route", systemImage: isPresetChooserExpanded ? "chevron.up" : "chevron.down")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("Choose a saved route")
                        .font(.subheadline.weight(.medium))
                }
                Spacer()
                Button("Route Library") {
                    fullScreenPresentation = PlannerFullScreenPresentation(content: .routeLibrary)
                }
                    .font(.subheadline.weight(.semibold))
            }

            if isPresetChooserExpanded || routeViewModel.loadedPreset == nil {
                if let presetError {
                    Text(presetError)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if savedRoutes.isEmpty {
                    Text("No saved routes yet. Build a route in Manual or Automatic, then save it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search route name or number", text: $presetSearchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !presetSearchText.isEmpty {
                            Button {
                                presetSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("Clear route search")
                        }
                    }
                    .padding(9)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

                    let normalizedSearch = presetSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let filteredRoutes = savedRoutes.filter { route in
                        normalizedSearch.isEmpty || route.name.localizedCaseInsensitiveContains(normalizedSearch) ||
                        route.routeNumber.localizedCaseInsensitiveContains(normalizedSearch)
                    }

                    if filteredRoutes.isEmpty {
                        Text("No routes match your search.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    } else {
                        ScrollView(.vertical) {
                            VStack(spacing: 6) {
                                ForEach(filteredRoutes) { route in
                                    presetRouteRow(route)
                                }
                            }
                        }
                        .frame(maxHeight: routeViewModel.loadedPreset == nil ? 360 : (isMapExpanded ? 88 : 150))

                        Button {
                            guard let selectedPresetID,
                                  let route = savedRoutes.first(where: { $0.id == selectedPresetID }) else { return }
                            placeField = nil
                            clearAddressSearch()
                            isEditingWaypoints = false
                            routeViewModel.loadSavedRoute(route)
                            isPresetChooserExpanded = false
                            focusMap(on: route)
                        } label: {
                            Label("Load Selected Route", systemImage: "arrow.down.to.line")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedPresetID == nil)
                    }
                }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func presetRouteRow(_ route: SavedRoute) -> some View {
        let isSelected = selectedPresetID == route.id
        return Button {
            selectedPresetID = route.id
        } label: {
            HStack(spacing: 10) {
                Text(route.routeNumber.isEmpty ? "—" : route.routeNumber)
                    .font(.title3.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(route.color.swiftUIColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(route.color.swiftUIColor, lineWidth: 2))
                    .frame(minWidth: 50)

                VStack(alignment: .leading, spacing: 3) {
                    Text(route.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if isSelected { Image(systemName: "checkmark.circle.fill").foregroundStyle(route.color.swiftUIColor) }
                if route.polyline.count >= 2 {
                    RouteLinePreview(coordinates: route.polyline, color: route.color.swiftUIColor)
                        .frame(width: 74, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                } else {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(route.color.swiftUIColor.opacity(0.12))
                        .overlay(Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(route.color.swiftUIColor))
                        .frame(width: 74, height: 44)
                }
            }
            .padding(6)
            .background(isSelected ? route.color.swiftUIColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected ? AnyShapeStyle(route.color.swiftUIColor) : AnyShapeStyle(.quaternary), lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(route.name), route \(route.routeNumber)")
    }

    private func focusMap(on route: SavedRoute) {
        let coordinates = route.polyline.map {
            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
        }
        let routeCoordinates = coordinates.count >= 2
            ? coordinates
            : route.waypoints.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        guard !routeCoordinates.isEmpty else { return }

        var bounds = MKMapRect.null
        for coordinate in routeCoordinates {
            let point = MKMapPoint(coordinate)
            bounds = bounds.union(MKMapRect(origin: point, size: MKMapSize(width: 1, height: 1)))
        }

        let horizontalPadding = max(bounds.width * 0.15, 4_000)
        let verticalPadding = max(bounds.height * 0.15, 4_000)
        cameraPosition = .rect(bounds.insetBy(dx: -horizontalPadding, dy: -verticalPadding))
    }

    private func refreshSavedRoutes() {
        do {
            savedRoutes = SavedRouteStore.sortedByRouteNumber(try SavedRouteStore.loadAll())
            presetError = nil
            if !savedRoutes.contains(where: { $0.id == selectedPresetID }) {
                selectedPresetID = savedRoutes.first?.id
            }
        } catch {
            presetError = "Could not load saved routes: \(error.localizedDescription)"
        }
    }

    private func generateAutomaticRoute(useDefaultSpacingAfterOSMFailure: Bool = false) {
        let stopMode = automaticStopMode
        // Road Trip spacing is a time, so the metre interval is only needed (and only updated) in regular mode.
        let requestedInterval = stopMode == .roadTrip ? max(Double(stopIntervalInput) ?? 1_000, 1)
                                                      : (Double(stopIntervalInput) ?? 0)
        guard !isGeneratingRoute,
              let origin = routeViewModel.draftStart?.coordinate,
              let destination = automaticDestination,
              requestedInterval > 0 else { return }
        isGeneratingRoute = true
        let generationID = UUID()
        automaticGenerationID = generationID
        let expressMode = isExpressModeEnabled
        let hours = tripHours
        let skipModePrompt = hasAnsweredModePrompt
        automaticRouteTask = Task {
            let effectiveInterval = await routeViewModel.generateAutomaticRoute(
                from: origin,
                to: destination.coordinate,
                destinationTitle: destination.title,
                destinationNames: destination.names,
                stopInterval: requestedInterval,
                expressMode: expressMode,
                useDefaultSpacingAfterOSMFailure: useDefaultSpacingAfterOSMFailure,
                stopMode: stopMode,
                tripHours: hours,
                skipModePrompt: skipModePrompt
            )
            guard automaticGenerationID == generationID else { return }
            if let effectiveInterval {
                if stopMode == .regular {
                    stopIntervalMeters = effectiveInterval
                    stopIntervalInput = formattedStopInterval(effectiveInterval)
                }
                // Publish the name resolved by the generator, not a second
                // independent geocoding request that could race with the route.
                if let terminus = routeViewModel.waypoints.last,
                   automaticDestination?.id == destination.id {
                    automaticDestination = MapWaypoint(id: destination.id,
                                                       coordinate: destination.coordinate,
                                                       title: terminus.title, names: terminus.names)
                }
                hasGeneratedAutomaticRoute = true
                areAutomaticControlsExpanded = false
                focusMap(onWaypoints: routeViewModel.waypoints)
            } else if let suggestion = routeViewModel.modeSuggestion {
                modeSuggestion = suggestion
            } else if routeViewModel.shouldOfferOSMRetry {
                isShowingOSMFailureAlert = true
            }
            isGeneratingRoute = false
            automaticRouteTask = nil
        }
    }

    /// Moves the camera to the user the first time a location arrives.
    private func centreOnUserOnce(hasFix: Bool) {
        guard hasFix, let coordinate = locationManager.userCoordinate else { return }
        routeViewModel.setDefaultStart(at: coordinate)
        if !hasCentredOnUser {
            hasCentredOnUser = true
            cameraPosition = .region(neighborhoodRegion(center: coordinate))
        }
    }

    // MARK: - Subviews

    private var routeHeader: some View {
        VStack(spacing: 2) {
            Text("Waypoint Navigator")
                .font(.title2.bold())
            Text("Choose or Create a Route to Ride")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let savedRoute = routeViewModel.savedRoute {
                HStack(spacing: 8) {
                    Text(savedRoute.routeNumber)
                        .font(.title3.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(savedRoute.color.swiftUIColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(savedRoute.color.swiftUIColor, lineWidth: 2)
                        }
                    Text(savedRoute.name)
                        .font(.headline)
                }
                .padding(.top, 3)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func statusPanel(waypoints: [MapWaypoint]) -> some View {
        return VStack(spacing: 4) {
            if routeCreationMode == .manual && (waypoints.isEmpty || (waypoints.count == 1 && waypoints[0].title == "Current Location")) {
                Text("Tap on the map or search for an address to add waypoints")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }

            if routeViewModel.isCalculating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Calculating route…").font(.subheadline)
                }
            }

        }
        .padding(.horizontal, 14)
        .padding(.vertical, routeCreationMode == .manual ? 2 : 8)
    }

    private func updateRouteSummarySuggestions(for taskID: String) async {
        guard routeSummaryTaskID == taskID else { return }
        guard routeViewModel.hasCompleteRoute else {
            routeSummaryNumber = nil
            routeSummaryName = nil
            return
        }

        let routeNumber = routeViewModel.savedRoute?.routeNumber ?? suggestedRouteNumber()
        routeSummaryNumber = routeNumber

        ensureRouteSummaryColorForCurrentRoute()

        if let savedRoute = routeViewModel.savedRoute,
           savedRoute.waypoints.map(\.id) == routeViewModel.waypoints.map(\.id) {
            routeSummaryName = savedRoute.name
            return
        }

        routeSummaryName = "Generating route name…"
        guard let suggestion = await routeViewModel.suggestedRouteName(),
              routeSummaryTaskID == taskID else {
            if routeSummaryTaskID == taskID {
                routeSummaryName = suggestedRouteName()
            }
            return
        }
        let generatedName = suggestion.name.uppercased()
        routeSummaryName = generatedName
        if isShowingSaveForm && routeNameInput == suggestedRouteName() {
            routeNameInput = generatedName
        }
    }

    private func placeRow(_ field: PlaceField, value: String, icon: String) -> some View {
        Button {
            clearAddressSearch()
            placeField = field
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(field == .start ? Color.blue : Color.red)
                    .frame(width: 18)
                Text(field.rawValue).font(.caption).foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .leading)
                Text(value).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func addressSearchPanel(isAutomatic: Bool, isPreset: Bool = false) -> some View {
        VStack(spacing: 2) {
            if isAutomatic && placeField == .stop {
                Text("Add stop · Tap the map or search for an address")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                if !isPreset {
                    placeRow(.start, value: routeViewModel.draftStart?.title ?? "Current Location", icon: "location.fill")
                    Divider()
                }
                placeRow(.end, value: destination?.title ?? (destination == nil ? "Choose destination" : "Destination pin set"), icon: "mappin")
                    .accessibilityLabel(isPreset ? "Change destination" : "Choose destination")
            }
            if !isAutomatic, destination != nil, placeField == nil {
                Button("Add stop") {
                    clearAddressSearch()
                    placeField = .stop
                }.font(.subheadline)
            }
            if let placeField {
                HStack {
                    if placeField == .start {
                        Button("Use Current Location") {
                            if let coordinate = locationManager.userCoordinate {
                                chooseStart(at: coordinate, title: nil, currentLocation: true)
                            }
                        }
                        .disabled(locationManager.userCoordinate == nil)
                    }
                    if placeField == .end, isAutomatic, automaticDestination != nil {
                        Button("Clear destination") {
                            invalidateGeneratedStops()
                            automaticDestination = nil
                            clearAddressSearch()
                            self.placeField = nil
                        }
                    }
                    Spacer()
                    Button("Cancel") {
                        clearAddressSearch()
                        self.placeField = nil
                    }
                }
                .font(.caption)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search \(placeField.rawValue.lowercased()) or tap map", text: $addressQuery)
                        .focused($isAddressSearchFocused)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .font(isAutomatic ? .body : .subheadline)
                        .submitLabel(.search)
                        .onSubmit { submitAddressSearch() }
                        .onChange(of: addressQuery) { _, _ in
                            activeAddressSearch?.cancel()
                            addressSearchGeneration = UUID()
                            isSearchingAddress = false
                            addressResults = []
                            addressSearchMessage = nil
                        }

                    if isSearchingAddress {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Search") {
                            submitAddressSearch()
                        }
                        .disabled(addressQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            if let addressSearchMessage {
                Text(addressSearchMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ForEach(addressResults) { result in
                Button {
                    selectAddress(result)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.item.name ?? result.item.placemark.title ?? "Address result")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let subtitle = result.item.placemark.title, subtitle != result.item.name {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
        .disabled(isGeneratingRoute || isPreparingDrive || routeViewModel.isSavingRoute)
        .padding(.horizontal, isAutomatic && !isMapExpanded ? 14 : 10)
        .padding(.top, isAutomatic && !isMapExpanded ? 14 : 10)
        .padding(.bottom, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func waypointPanel(waypoints: [MapWaypoint]) -> some View {
        VStack(spacing: 0) {
            if !waypoints.isEmpty {
                if routeViewModel.hasCompleteRoute {
                    routeSummaryRow
                        .padding(.horizontal, 12)
                        .padding(.top, 2)
                        .padding(.bottom, 1)
                }

                reorderRow
                    .padding(.horizontal, 12)
                if canDragManualWaypoints {
                    Text("Drag a marker on the map to adjust its position.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }

                if !routeViewModel.loadedReverseReviewStopIDs.isEmpty {
                    HStack(spacing: 5) {
                        reverseReviewIcon
                            .accessibilityHidden(true)
                        Text("Check flagged reverse stop positions.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
                }

                List {
                    ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        waypointRow(waypoint, index: index, count: waypoints.count)
                            .id(waypoint.id)
                            .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
                            .listRowBackground(Color.clear)
                            .deleteDisabled(routeCreationMode == .loadPreset && (index == 0 || index == waypoints.count - 1))
                            .moveDisabled(routeCreationMode == .loadPreset && (index == 0 || index == waypoints.count - 1))
                    }
                    .onMove { source, destination in
                        routeViewModel.moveWaypoints(from: source, to: destination)
                    }
                    .onDelete(perform: routeViewModel.removeWaypoints(at:))
                    if routeViewModel.hasCompleteRoute {
                        routeRefreshRow
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, 0, for: .scrollContent)
                .environment(\.editMode, .constant(isEditingWaypoints ? .active : .inactive))
                .frame(maxHeight: .infinity)

                if routeViewModel.hasCompleteRoute {
                    if let validationError = routeViewModel.navigationSnapshotValidationError {
                        Label("Drive unavailable: \(validationError)", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    } else {
                        Button(action: startDrive) {
                            if isPreparingDrive || routeViewModel.isRefreshingRoute {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text("Refreshing leg times…")
                                }
                                .frame(maxWidth: .infinity)
                            } else {
                                Label("Start Drive", systemImage: "car.fill")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isPreparingDrive || routeViewModel.isRefreshingRoute)
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    }
                } else if waypoints.count >= 2 {
                    Label("Complete route calculations before starting a drive.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                } else if !waypoints.isEmpty {
                    Label("Add a destination and complete the route before starting a drive.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                }

                HStack(spacing: 12) {
                    if !routeViewModel.hasCompleteRoute && routeViewModel.isCalculating {
                        ProgressView().controlSize(.small)
                        Text("Estimating…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        // Initialise the form synchronously, before presenting it.
                        // New routes always receive a fresh numeric suggestion, with no affixes.
                        // Existing routes retain their identifier when being edited.
                        pendingRouteOverwriteNumber = ""
                        isConfirmingRouteOverwrite = false
                        let existingNumber = routeViewModel.savedRoute?.routeNumber
                        let routeNumber = existingNumber.flatMap {
                            $0.contains(where: \.isNumber) ? $0 : nil
                        } ?? suggestedRouteNumber()
                        ensureRouteSummaryColorForCurrentRoute()
                        configureRouteNumberFields(from: routeNumber)
                        if existingNumber == nil {
                            routeNumberPrefix = ""
                            routeNumberSuffix = ""
                            includesRoutePrefix = false
                            includesRouteSuffix = false
                        }
                        routeNameInput = routeViewModel.savedRoute?.name
                            ?? (routeSummaryName == "Generating route name…"
                                ? suggestedRouteName()
                                : routeSummaryName ?? suggestedRouteName())
                        selectedRouteColor = routeViewModel.savedRoute?.color.swiftUIColor ?? routeSummaryColor
                        isShowingSaveForm = true
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!routeViewModel.hasCompleteRoute)

                    if routeCreationMode == .loadPreset, let savedRoute = routeViewModel.savedRoute {
                        Button {
                            placeField = nil
                            clearAddressSearch()
                            routeViewModel.loadSavedRoute(savedRoute, reversed: !routeViewModel.isLoadedReverse)
                            focusMap(onWaypoints: routeViewModel.waypoints)
                        } label: {
                            Label(routeViewModel.isLoadedReverse ? "Forward" : "Reverse", systemImage: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("Clear", role: .destructive) {
                        placeField = nil
                        routeViewModel.resetDraft(defaultStart: locationManager.userCoordinate)
                        clearAddressSearch()
                        isPresetChooserExpanded = true
                        hasGeneratedAutomaticRoute = false
                        editingWaypoint = nil
                        isEditingWaypoints = false
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 20)

                if routeCreationMode == .automatic && routeViewModel.shouldOfferOSMRetry {
                    Button {
                        generateAutomaticRoute()
                    } label: {
                        Label("Retry loading stop data", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isGeneratingRoute)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }

                if let message = routeViewModel.saveMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(message.hasPrefix("Could not") ? .red : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.bottom, 6)
                }
            }

            if let message = routeViewModel.errorMessage {
                errorBanner(message)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
            if let seconds = routeViewModel.etaRetrySecondsRemaining {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Retrying ETA calculations in \(seconds) seconds…")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
            if locationManager.isDenied {
                permissionDeniedBanner
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
        }
    }

    private func startDrive() {
        guard !isPreparingDrive, !routeViewModel.isRefreshingRoute else { return }
        isPreparingDrive = true

        Task { @MainActor in
            defer { isPreparingDrive = false }
            do {
                let session = DriveSessionModel()
                ensureRouteSummaryColorForCurrentRoute()
                let savedRoute = routeViewModel.savedRoute
                let routeNumber = savedRoute?.routeNumber ?? routeSummaryNumber ?? suggestedRouteNumber()
                let routeName = savedRoute?.name
                    ?? (routeSummaryName == "Generating route name…" ? suggestedRouteName() : routeSummaryName ?? suggestedRouteName())
                let routeColor = savedRoute?.color.swiftUIColor ?? routeSummaryColor
                session.activityRouteColor = savedRouteColor(from: routeColor)
                session.activityRouteID = savedRoute?.id
                session.announcementContent.number = routeNumber
                session.announcementContent.routeName = routeName
                let snapshot = try await routeViewModel.prepareDrive(in: session)
                fullScreenPresentation = PlannerFullScreenPresentation(
                    content: .driver(snapshot, session, routeNumber: routeNumber,
                                     routeName: routeName, routeColor: routeColor)
                )
            } catch {
                drivePreparationError = error.localizedDescription
            }
        }
    }

    private var reorderRow: some View {
        HStack {
            if routeCreationMode == .automatic && hasGeneratedAutomaticRoute {
                Button {
                    clearAddressSearch()
                    isEditingWaypoints = false
                    placeField = .stop
                } label: {
                    Label("Add stop", systemImage: "plus.circle")
                }
                .font(.subheadline.weight(.semibold))
                .disabled(!routeViewModel.hasCompleteRoute || routeViewModel.isRefreshingRoute ||
                          isGeneratingRoute || isPreparingDrive || routeViewModel.isSavingRoute)
            }
            Spacer()
            Button(isEditingWaypoints ? "Done" : (routeCreationMode == .manual ? "Edit stops" : "Reorder")) {
                withAnimation { isEditingWaypoints.toggle() }
            }
            .font(.subheadline.weight(.semibold))
            .disabled(routeViewModel.waypoints.count < (routeCreationMode == .manual ? 1 : 2))
        }
        .contentShape(Rectangle())
        .accessibilityHint(routeCreationMode == .manual ? "In edit mode, drag a stop marker on the map to reposition it." : "")
    }

    private var routeSummaryRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(routeSummaryNumber ?? "—")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(routeSummaryColor, in: RoundedRectangle(cornerRadius: 5))
                Text(routeSummaryName ?? "Generating route name…")
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            Text("\(formattedDistance(routeViewModel.totalDistance))  ·  \(formattedDuration(routeViewModel.totalTravelTime))  ·  \(max(routeViewModel.waypoints.count - 2, 0)) stops  ·  ETA \(routeViewModel.estimatedArrival(at: routeViewModel.waypoints.count - 1)?.formatted(date: .omitted, time: .shortened) ?? "Pending")")
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var routeRefreshRow: some View {
        VStack(spacing: 6) {
            Button {
                Task { await routeViewModel.refreshRoute() }
            } label: {
                HStack(spacing: 8) {
                    if routeViewModel.isRefreshingRoute {
                        ProgressView().controlSize(.small)
                        Text("Refreshing travel times and ETAs…")
                    } else {
                        Label("Refresh travel times and ETA", systemImage: "arrow.clockwise")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(routeViewModel.isRefreshingRoute)

            if let error = routeViewModel.routeRefreshError {
                Text("Could not refresh route: \(error)")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var reverseReviewIcon: some View {
        Image(systemName: "exclamationmark.triangle")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .accessibilityLabel("Reverse stop position may need review")
    }

    private func waypointRow(_ waypoint: MapWaypoint, index: Int, count: Int) -> some View {
        HStack(spacing: 10) {
            WaypointMarker(kind: routeViewModel.markerKind(for: waypoint))
                .scaleEffect(0.78)
                .frame(width: 30, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(waypointTitle(at: index, count: count))
                        .font(.subheadline.weight(.medium))
                    if routeViewModel.loadedReverseReviewStopIDs.contains(waypoint.id) {
                        reverseReviewIcon
                    }
                }
                Text(waypoint.title ?? waypointTitle(at: index, count: count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let english = waypoint.names["en"], english != waypoint.title {
                    Text("EN · " + english)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let french = waypoint.names["fr"], french != waypoint.title {
                    Text("FR · " + french)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button {
                editingWaypoint = waypoint
            } label: {
                Image(systemName: "pencil.circle").font(.title3)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Edit stop names")

            VStack(alignment: .trailing, spacing: 2) {
                Text(index == 0 ? "Start" : routeViewModel.estimatedLegTime(at: index).map { "Leg · \(formattedDuration($0))" } ?? "Leg · pending")
                    .font(.subheadline)
                Text("ETA · \(routeViewModel.estimatedArrival(at: index)?.formatted(date: .omitted, time: .shortened) ?? "pending")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { focusMap(on: waypoint) }
    }

    private func focusMap(on waypoint: MapWaypoint) {
        let coordinate = routeViewModel.displayedCoordinate(for: waypoint)
        cameraPosition = .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 700, longitudinalMeters: 700))
    }

    private func focusMap(onWaypoints waypoints: [MapWaypoint]) {
        guard !waypoints.isEmpty else { return }
        var rect = MKMapRect.null
        for waypoint in waypoints {
            let point = MKMapPoint(routeViewModel.displayedCoordinate(for: waypoint))
            rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
        }
        let padded = rect.insetBy(dx: -max(rect.width * 0.15, 500), dy: -max(rect.height * 0.2, 500))
        cameraPosition = .rect(padded)
    }

    private func waypointTitle(at index: Int, count: Int) -> String {
        if index == 0 { return "Start" }
        if index == count - 1 { return "Terminus" }
        return "Stop \(index)"
    }

    private var saveRouteForm: some View {
        NavigationStack {
            Form {
                Section("Route Number") {
                    TextField("Number", text: $routeNumberDigits)
                        .keyboardType(.numberPad)
                        .focused($isRouteNumberFocused)
                        .onChange(of: routeNumberDigits) { _, value in
                            let digitsOnly = String(value.filter(\.isNumber))
                            if digitsOnly != value { routeNumberDigits = digitsOnly }
                        }

                    Toggle("Add prefix", isOn: $includesRoutePrefix)
                    if includesRoutePrefix {
                        TextField("Prefix letters", text: $routeNumberPrefix)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .onChange(of: routeNumberPrefix) { _, value in
                                let lettersOnly = String(value.filter(\.isLetter)).uppercased()
                                if lettersOnly != value { routeNumberPrefix = lettersOnly }
                            }
                    }

                    Toggle("Add suffix", isOn: $includesRouteSuffix)
                    if includesRouteSuffix {
                        TextField("Suffix letters", text: $routeNumberSuffix)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .onChange(of: routeNumberSuffix) { _, value in
                                let lettersOnly = String(value.filter(\.isLetter)).uppercased()
                                if lettersOnly != value { routeNumberSuffix = lettersOnly }
                            }
                    }

                    LabeledContent("Complete Route Number", value: completeRouteNumber.isEmpty ? "—" : completeRouteNumber)
                }

                Section("Route Name") {
                    TextField("Name", text: $routeNameInput)
                        .textInputAutocapitalization(.words)
                    Button {
                        generateRouteNameSuggestion()
                    } label: {
                        if isGeneratingRouteName {
                            Label("Generating…", systemImage: "hourglass")
                        } else {
                            Label("Generate Route Name", systemImage: "sparkles")
                        }
                    }
                    .disabled(isGeneratingRouteName || routeViewModel.waypoints.count < 2)
                }

                Section("Route Colour") {
                    ColorPicker("Route colour", selection: $selectedRouteColor, supportsOpacity: false)
                }

                Section {
                    Text("Both directions will be calculated and saved independently. If reverse routing fails, the forward route is still saved.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if routeViewModel.isSavingRoute {
                        ProgressView(routeViewModel.saveMessage ?? "Saving route…")
                    }
                }
            }
            .navigationTitle("Save Line")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isShowingSaveForm = false }
                        .disabled(routeViewModel.isSavingRoute)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveRouteWithOverwriteCheck() }
                    .disabled(
                        routeViewModel.isSavingRoute || routeNumberDigits.isEmpty ||
                        routeNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isRouteNumberFocused = false }
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(routeViewModel.isSavingRoute)
        .alert("Overwrite saved route?", isPresented: $isConfirmingRouteOverwrite) {
            Button("Cancel", role: .cancel) { }
            Button("Overwrite", role: .destructive) {
                persistRoute()
            }
        } message: {
            Text("Route number \(pendingRouteOverwriteNumber) is already in your library. Saving will replace that route.")
        }
    }

    private func suggestedRouteNumber() -> String {
        let routes = (try? SavedRouteStore.loadAll()) ?? []
        let usedNumbers = Set(routes.map(\.routeNumber))
        var nextNumber = (routes.compactMap { Int(String($0.routeNumber.filter(\.isNumber))) }.max() ?? 0) + 1
        while usedNumbers.contains(String(nextNumber)) { nextNumber += 1 }
        return String(nextNumber)
    }

    private func randomRouteColor() -> Color {
        Color(hue: Double.random(in: 0...1), saturation: 0.76, brightness: 0.72)
    }

    private func ensureRouteSummaryColorForCurrentRoute() {
        let routeID = routeViewModel.routeTaskID
        guard routeSummaryColorRouteID != routeID else { return }
        routeSummaryColorRouteID = routeID
        routeSummaryColor = routeViewModel.savedRoute?.color.swiftUIColor ?? randomRouteColor()
    }

    private var completeRouteNumber: String {
        compileRouteNumber()
    }

    private func compileRouteNumber() -> String {
        let prefix = includesRoutePrefix ? String(routeNumberPrefix.filter(\.isLetter)).uppercased() : ""
        let number = String(routeNumberDigits.filter(\.isNumber))
        let suffix = includesRouteSuffix ? String(routeNumberSuffix.filter(\.isLetter)).uppercased() : ""
        return prefix + number + suffix
    }

    private func saveRouteWithOverwriteCheck() {
        pendingRouteOverwriteNumber = compileRouteNumber()
        let duplicateExists = ((try? SavedRouteStore.loadAll()) ?? []).contains {
            $0.routeNumber.caseInsensitiveCompare(pendingRouteOverwriteNumber) == .orderedSame
        }
        if duplicateExists { isConfirmingRouteOverwrite = true }
        else { persistRoute() }
    }

    private func persistRoute() {
        let number = pendingRouteOverwriteNumber.isEmpty ? compileRouteNumber() : pendingRouteOverwriteNumber
        let name = routeNameInput
        let color = savedRouteColor(from: selectedRouteColor)
        Task {
            await routeViewModel.saveRoute(routeNumber: number, name: name, color: color)
            isShowingSaveForm = false
            refreshSavedRoutes()
        }
    }

    private func configureRouteNumberFields(from fullNumber: String) {
        let characters = Array(fullNumber)
        let digitPositions = characters.indices.filter { characters[$0].isNumber }
        routeNumberDigits = String(characters.filter(\.isNumber))
        if let firstDigit = digitPositions.first, let lastDigit = digitPositions.last {
            routeNumberPrefix = String(characters[..<firstDigit].filter(\.isLetter)).uppercased()
            routeNumberSuffix = String(characters[(lastDigit + 1)...].filter(\.isLetter)).uppercased()
        } else {
            routeNumberPrefix = ""
            routeNumberSuffix = ""
        }
        includesRoutePrefix = !routeNumberPrefix.isEmpty
        includesRouteSuffix = !routeNumberSuffix.isEmpty
    }

    private func generateRouteNameSuggestion() {
        guard !completeRouteNumber.isEmpty else { return }
        isGeneratingRouteName = true
        Task {
            defer { isGeneratingRouteName = false }
            guard let suggestion = await routeViewModel.suggestedRouteName() else { return }
            routeNameInput = suggestion.name.uppercased()
        }
    }

    private func suggestedRouteName() -> String {
        let origin = routeViewModel.waypoints.first?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = (routeCreationMode == .automatic ? automaticDestination?.title : nil)
            ?? routeViewModel.waypoints.last?.title
        let cleanOrigin = origin.flatMap { $0.isEmpty || $0 == "Origin" ? nil : $0 } ?? "Origin"
        let cleanDestination = destination.flatMap { $0.isEmpty || $0 == "Destination" ? nil : $0 } ?? "Destination"
        return "\(cleanOrigin) → \(cleanDestination)"
    }

    private func savedRouteColor(from color: Color) -> SavedRouteColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 1
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return SavedRouteColor(red: Double(red), green: Double(green), blue: Double(blue), alpha: Double(alpha))
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
            Button(routeViewModel.hasCompleteRoute ? "Retry refresh" : "Retry") {
                Task {
                    if routeViewModel.hasCompleteRoute {
                        await routeViewModel.refreshRoute()
                    } else {
                        await routeViewModel.updateRoute()
                    }
                }
            }
            .buttonStyle(.bordered)
            .disabled(routeViewModel.isRefreshingRoute)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var permissionDeniedBanner: some View {
        VStack(spacing: 8) {
            Text("Location access is off. Turn it on in Settings to see your position.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Formatting

    private func formattedDistance(_ meters: CLLocationDistance) -> String {
        if meters < 1000 { return "\(Int(meters.rounded())) m" }
        return String(format: "%.1f km", meters / 1000)
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Circular marker: green S (start), orange number (stop), red E (end).
private struct WaypointMarker: View {
    let kind: MarkerKind

    private var label: String {
        switch kind {
        case .start: return "S"
        case .end: return "E"
        case .stop(let number): return "\(number)"
        }
    }

    private var color: Color {
        switch kind {
        case .start: return .green
        case .end: return .red
        case .stop: return .orange
        }
    }

    var body: some View {
        Text(label)
            .font(.subheadline.bold())
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(Circle().fill(color))
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(radius: 2)
            .contentShape(Circle())
    }
}

private struct AddressSearchResult: Identifiable {
    let id = UUID()
    let item: MKMapItem
}

private enum RouteCreationMode: String, CaseIterable, Identifiable {
    case manual
    case automatic
    case loadPreset

    var id: Self { self }

    var title: String {
        switch self {
        case .manual: return "Manual"
        case .automatic: return "Automatic"
        case .loadPreset: return "Load Preset"
        }
    }
}

#Preview {
    WaypointMapView()
}
