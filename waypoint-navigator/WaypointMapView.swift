import SwiftUI
import MapKit
import UIKit
import NavigationCore

struct WaypointMapView: View {
    let navigation: AppNavigation
    let locationManager: LocationManager
    private let specialSaveRequest: SpecialRouteSaveRequest?
    @State private var routeViewModel = RouteViewModel()
    @State private var cameraPosition: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    @State private var hasCentredOnUser = false
    @State private var isEditingWaypoints = false
    @State private var isMovingStops = false
    @State private var recalculationTask: Task<Void, Never>?
    @State private var routeToFrameAfterAddingStop: String?
    private struct WaypointDrag {
        let id: UUID
        let translation: CGSize
    }
    @GestureState private var waypointDrag: WaypointDrag?
    private let waypointMapCoordinateSpace = "waypointEditorMap"
    @State private var isShowingSaveForm = false
    @State private var savesReverseDirection = true
    @State private var nameSuggestionRequest: UUID?
    @State private var saveFailure: String?
    @State private var isConfirmingRouteOverwrite = false
    @State private var pendingRouteOverwriteNumber = ""
    @State private var routeNumberDigits = ""
    @State private var routeNumberPrefix = ""
    @State private var routeNumberSuffix = ""
    @State private var routeNameInput = ""
    @State private var returnRouteNameInput = ""
    @State private var routeNameEdited = false
    @State private var returnRouteNameEdited = false
    @State private var showsLocalizedNames = false
    @State private var showsReturnRouteName = false
    @State private var localizedRouteNames: [String: String] = [:]
    @State private var selectedRouteColor: Color = .blue
    @State private var routeSummaryColor = Color(hue: Double.random(in: 0...1), saturation: 0.76, brightness: 0.72)
    @State private var routeCreationMode: RouteCreationMode = .manual
    private enum PlaceField: String { case start = "Start", end = "End", stop = "Stop", waypoint = "Waypoint" }
    @State private var placeField: PlaceField?
    @State private var automaticDestination: MapWaypoint?
    @State private var automaticWaypoints: [MapWaypoint] = []
    @State private var showsAutomaticWaypoints = false
    @State private var stopIntervalMeters = 1_000.0
    @State private var stopIntervalInput = "1000"
    @State private var isExpressModeEnabled = false
    @State private var isShowingExpressHelp = false
    @AppStorage("roadTripUsesOpenStreetMap") private var roadTripUsesOpenStreetMap = true
    @State private var isShowingRoadTripOSMHelp = false
    @State private var intervalRoute: RouteViewModel?
    @State private var detailedRoute: RouteViewModel?
    @State private var isUsingIntervalRoute = false
    @State private var automaticStopMode: AutomaticStopMode = .regular
    @State private var tripHours = 2.0
    @State private var modeSuggestion: ModeSuggestion?
    /// True once the user has answered the "switch mode?" prompt for this route, so retries do not ask again.
    @State private var hasAnsweredModePrompt = false
    @State private var hasFinishedBuilding = false
    @State private var addressQuery = ""
    @State private var addressResults: [AddressSearchResult] = []
    @State private var isSearchingAddress = false
    @State private var activeAddressSearch: MKLocalSearch?
    @State private var addressSearchGeneration = UUID()
    @State private var addressSearchMessage: String?
    @State private var visibleRegion: MKCoordinateRegion?
    @State private var isMapExpanded = false
    @State private var isWaypointCardExpanded = false
    @State private var isWaypointListExpanded = false
    @FocusState private var isAddressSearchFocused: Bool
    private enum SaveField: Hashable { case number, prefix, suffix, name, returnName, englishName, frenchName }
    @FocusState private var focusedSaveField: SaveField?
    @State private var branchPicker: BranchPickerScope?
    @State private var editingWaypoint: MapWaypoint?
    @State private var provisionalIdentity: DriveIdentity?

    @AppStorage(DrivePreferences.bilingualNamesKey) private var bilingualNames = true
    @Environment(\.locale) private var locale
    private var editorLanguage: String {
        let tag = locale.identifier.lowercased()
        if tag.hasPrefix("yue") || (tag.hasPrefix("zh") && tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains("hk")) {
            return "yue"
        }
        return tag.hasPrefix("fr") ? "fr" : "en"
    }

    @Environment(\.openURL) private var openURL

    init(navigation: AppNavigation, locationManager: LocationManager,
         specialSaveRequest: SpecialRouteSaveRequest? = nil) {
        self.navigation = navigation
        self.locationManager = locationManager
        self.specialSaveRequest = specialSaveRequest
        if let specialSaveRequest {
            _routeViewModel = State(initialValue: specialSaveRequest.draft.planner)
            _provisionalIdentity = State(initialValue: specialSaveRequest.draft.suggestedIdentity)
        }
    }

    private var isPreparingDrive: Bool { navigation.isPreparingDrive }
    private var isGeneratingRoute: Bool { navigation.isGeneratingRoute }
    private var isNewRoute: Bool { routeViewModel.loadedPreset == nil && routeViewModel.savedRoute == nil }

    private var isRouteEditor: Bool { hasFinishedBuilding }
    private var editorIsBusy: Bool {
        isPreparingDrive || routeViewModel.isSavingRoute || routeViewModel.isRefreshingRoute
    }
    private var builderMode: RouteCreationMode { routeCreationMode == .savedRoute ? .manual : routeCreationMode }
    private var canAddManualStop: Bool {
        let pendingStart = routeViewModel.draftStart == nil ? 1 : 0
        return routeViewModel.waypoints.count + pendingStart < StopPlacementService.maximumStops
    }
    private var canFinishManualRoute: Bool {
        routeViewModel.draftStart != nil && routeViewModel.waypoints.count >= 2
    }
    private var routeIdentity: DriveIdentity? {
        if let savedRoute = routeViewModel.savedRoute ?? routeViewModel.loadedPreset {
            return DriveIdentity(route: savedRoute, reversed: routeViewModel.isLoadedReverse)
        }
        return provisionalIdentity
    }
    private var namingTaskID: String? {
        guard isRouteEditor, !isShowingSaveForm, routeIdentity == nil, routeViewModel.hasCompleteRoute else { return nil }
        return routeViewModel.routeTaskID
    }

    var body: some View {
        if specialSaveRequest != nil {
            saveRouteForm.onAppear(perform: presentSaveForm)
        } else {
            plannerBody
        }
    }

    private var plannerBody: some View {
        let waypoints = routeViewModel.waypoints
        let legs = routeViewModel.legs

        return GeometryReader { geometry in
            VStack(spacing: 8) {
                routeHeader
                if placeField != nil {
                    placeSelection(waypoints: waypoints, legs: legs, availableHeight: geometry.size.height)
                } else if isRouteEditor {
                    if !isWaypointListExpanded {
                        mapPreview(waypoints: waypoints, legs: legs, canResize: isWaypointCardExpanded)
                            .frame(height: isWaypointCardExpanded
                                   ? min(max(geometry.size.height * (isMapExpanded ? 0.40 : 0.26), 130), 420) : nil)
                            .frame(maxHeight: isWaypointCardExpanded ? nil : .infinity)
                    }
                    routeEditor(waypoints: waypoints)
                } else {
                    routeModePicker
                    if !familyBases.isEmpty {
                        Button("Branch from Existing Route", systemImage: "arrow.triangle.branch") {
                            branchPicker = .existingRoute
                        }
                        .font(.subheadline)
                    }
                    if routeCreationMode == .automatic {
                        if showsAutomaticWaypoints { automaticWaypointsCard }
                        else { automaticBuilder(waypoints: waypoints, legs: legs, availableHeight: geometry.size.height) }
                    } else {
                        manualBuilder(waypoints: waypoints, legs: legs)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .onChange(of: navigation.libraryRevision) { _, _ in
            routeViewModel.refreshStopNames(from: navigation.stopLibrary)
            intervalRoute?.refreshStopNames(from: navigation.stopLibrary)
            detailedRoute?.refreshStopNames(from: navigation.stopLibrary)
        }
        .task(id: routeViewModel.routeTaskID) {
            let editor = routeViewModel
            let revision = editor.routeTaskID
            await editor.updateRoute()
            guard !Task.isCancelled, isRouteEditor, placeField == nil,
                  routeViewModel === editor, editor.routeTaskID == revision,
                  routeToFrameAfterAddingStop == revision else { return }
            routeToFrameAfterAddingStop = nil
            if editor.hasCompleteRoute { fitMapToEditorRoute() }
        }
        .task(id: namingTaskID) {
            guard let taskID = namingTaskID else { return }
            let suggestion = await routeViewModel.suggestedRouteName(showsProgress: false)
            guard !Task.isCancelled, namingTaskID == taskID else { return }
            assignProvisionalIdentity(name: suggestion?.name.uppercased() ?? suggestedRouteName())
        }
        .onChange(of: locationManager.hasFix, initial: true) { _, hasFix in centreOnUserOnce(hasFix: hasFix) }
        .onChange(of: placeField) { _, field in
            if field != nil { isMovingStops = false }
        }
        .onChange(of: isWaypointListExpanded) { _, expanded in
            if expanded { isMovingStops = false }
        }
        .fullScreenCover(isPresented: $isShowingSaveForm) {
            saveRouteForm.routeGenerationFooter(navigation, canOpenRoute: !routeViewModel.isSavingRoute)
        }
        .sheet(item: $branchPicker) { scope in
            branchRoutePicker(for: scope)
                .presentationDetents([.medium, .large])
                .routeGenerationFooter(navigation, beforeOpeningRoute: { branchPicker = nil })
        }
        .sheet(item: $editingWaypoint) { waypoint in
            WaypointNameEditor(waypoint: waypoint, allowsDwell: routeViewModel.markerKind(for: waypoint).isIntermediate) {
                title, overrides, dwell, sharedID in
                routeViewModel.updateWaypointNames(id: waypoint.id, title: title, overrides: overrides,
                                                   plannedDwellSeconds: dwell, managedWaypointID: sharedID)
                editingWaypoint = nil
            }
            .routeGenerationFooter(navigation)
        }
        .onChange(of: navigation.generatedRouteRequest?.id, initial: true) { _, id in
            guard let request = navigation.generatedRouteRequest, request.id == id else { return }
            recalculationTask?.cancel()
            isShowingSaveForm = false
            editingWaypoint = nil
            detailedRoute = nil
            isUsingIntervalRoute = false
            routeCreationMode = .automatic
            showAutomaticRoute(request.route)
            navigation.consumeGeneratedRouteRequest(request)
        }
        .onChange(of: navigation.editRequest?.id, initial: true) { _, id in
            guard let request = navigation.editRequest, request.id == id else { return }
            resetPlanner(to: .savedRoute)
            let calculateReverse = request.reversed && request.route.reverseDirection == nil
            if request.newBranch {
                routeViewModel.beginBranch(from: request.route)
                let number = request.route.nextBranchNumber(in: navigation.routes) ?? request.route.familyKey
                provisionalIdentity = DriveIdentity(routeID: nil, number: number,
                                                     name: request.route.name, color: request.route.color)
            } else {
                routeViewModel.loadSavedRoute(request.route, reversed: request.reversed && !calculateReverse)
            }
            openRouteEditor()
            focusMap(onWaypoints: routeViewModel.waypoints)
            navigation.consumeEditRequest(request)
            if calculateReverse {
                Task {
                    guard routeViewModel.loadedPreset?.id == request.route.id else { return }
                    await routeViewModel.reverseEditedRoute()
                    if routeViewModel.loadedPreset?.id == request.route.id { focusMap(onWaypoints: routeViewModel.waypoints) }
                }
            }
        }
        .onChange(of: navigation.plannerEntryRequest?.id, initial: true) { _, id in
            guard let request = navigation.plannerEntryRequest, request.id == id else { return }
            switch request.mode {
            case .manual: resetPlanner(to: .manual)
            case .automatic: resetPlanner(to: .automatic)
            }
            navigation.consumePlannerEntryRequest(request)
        }
        .onDisappear { recalculationTask?.cancel() }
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
    }

    // MARK: - Actions

    private func resetPlanner(to mode: RouteCreationMode) {
        recalculationTask?.cancel()
        routeToFrameAfterAddingStop = nil
        routeCreationMode = mode
        isMapExpanded = mode == .automatic
        isWaypointCardExpanded = false
        isWaypointListExpanded = false
        provisionalIdentity = nil
        routeSummaryColor = randomRouteColor()
        placeField = nil
        navigation.clearRouteGeneration()
        intervalRoute = nil
        detailedRoute = nil
        isUsingIntervalRoute = false
        hasFinishedBuilding = false
        automaticDestination = nil
        automaticWaypoints = []
        showsAutomaticWaypoints = false
        modeSuggestion = nil
        hasAnsweredModePrompt = false
        clearAddressSearch()
        isEditingWaypoints = false
        isMovingStops = false
        editingWaypoint = nil
        if mode != .savedRoute {
            let coordinate = locationManager.userCoordinate
            routeViewModel.resetDraft(defaultStart: coordinate)
            visibleRegion = nil
            hasCentredOnUser = coordinate != nil
            cameraPosition = coordinate.map { .region(neighborhoodRegion(center: $0)) }
                ?? .userLocation(followsHeading: false, fallback: .automatic)
        }
    }

    private func mapPreview(waypoints: [MapWaypoint], legs: [DrivingLeg], canResize: Bool = false) -> some View {
        let showsRoute = isRouteEditor || builderMode != .automatic
        let displayedWaypoints = showsRoute ? waypoints : Array(waypoints.prefix(1))
        let displayedIDs = Set(displayedWaypoints.map(\.id))
        return MapReader { mapProxy in
            let labeledWaypointIDs = nonOverlappingLabelIDs(for: displayedWaypoints, using: mapProxy)
            Map(position: $cameraPosition, interactionModes: canDragWaypoints ? [.zoom] : .all) {
                UserAnnotation()

                if showsRoute {
                    if routeViewModel.hasCompleteRoute {
                        ForEach(legs) { leg in
                            MapPolyline(leg.polyline)
                                .stroke(routeIdentity?.color.swiftUIColor ?? .red, lineWidth: 5)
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
                }

                ForEach(displayedWaypoints) { waypoint in
                    let index = displayedWaypoints.firstIndex(where: { $0.id == waypoint.id }) ?? 0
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
                                Text(waypointMapName(waypoint, index: index, count: displayedWaypoints.count))
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 3)
                                    .background(.regularMaterial, in: Capsule())
                                    .overlay(Capsule().stroke(.quaternary, lineWidth: 1))
                            }
                        }
                            .contentShape(Rectangle())
                            .offset(waypointDrag?.id == waypoint.id ? waypointDrag?.translation ?? .zero : .zero)
                            .highPriorityGesture(
                                waypointDragGesture(for: waypoint, using: mapProxy),
                                including: canDragWaypoints ? .all : .none
                            )
                            .onTapGesture {
                                guard !canDragWaypoints else { return }
                                if placeField != nil {
                                    selectPlace(at: waypoint.coordinate, title: waypoint.title)
                                } else if isEditingWaypoints || (!isRouteEditor && builderMode == .manual) {
                                    routeViewModel.removeWaypoint(waypoint)
                                } else {
                                    focusMap(on: waypoint)
                                }
                            }
                    }
                }

                if routeCreationMode == .automatic, !isRouteEditor, let automaticDestination,
                   !displayedIDs.contains(automaticDestination.id) {
                    Annotation(automaticDestination.title ?? "Destination",
                               coordinate: automaticDestination.coordinate, anchor: .bottom) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .purple)
                            .shadow(radius: 2)
                    }
                }
                if builderMode == .automatic, !isRouteEditor {
                    let draftPins = automaticWaypoints.enumerated().filter { !displayedIDs.contains($0.element.id) }
                    ForEach(draftPins, id: \.element.id) { index, waypoint in
                        Annotation(waypoint.title ?? "Waypoint \(index + 1)", coordinate: waypoint.coordinate) {
                            WaypointMarker(kind: .stop(index + 1))
                        }
                    }
                }
            }
            .coordinateSpace(name: waypointMapCoordinateSpace)
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .onTapGesture { screenPoint in
                guard (!isGeneratingRoute || isRouteEditor), !isPreparingDrive, !canDragWaypoints,
                      placeField != nil || !isRouteEditor else { return }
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
        .overlay(alignment: .topLeading) {
            if placeField == nil, !waypoints.isEmpty, isRouteEditor || builderMode == .manual {
                moveStopsButton
                    .padding(10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if canResize {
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
    }

    private var canToggleStopMovement: Bool {
        placeField == nil && !isPreparingDrive &&
            !routeViewModel.isSavingRoute && !routeViewModel.isRefreshingRoute
    }

    private var canDragWaypoints: Bool { isMovingStops && canToggleStopMovement }

    private var moveStopsButton: some View {
        Button {
            isMovingStops.toggle()
            if isMovingStops { isEditingWaypoints = false }
        } label: {
            Label(isMovingStops ? "Done moving" : "Move stops",
                  systemImage: isMovingStops ? "checkmark" : "hand.draw")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isMovingStops ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background {
                    if isMovingStops {
                        Capsule().fill(Color.accentColor)
                    } else {
                        Capsule().fill(.regularMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!canToggleStopMovement)
        .accessibilityHint(isMovingStops ? "Finish moving stops and restore map panning" : "Drag a stop to change its position")
    }

    /// Preview with a screen-space offset and commit exactly once on release.
    /// The original map annotation stays at its coordinate during the gesture.
    private func waypointDragGesture(for waypoint: MapWaypoint, using mapProxy: MapProxy) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(waypointMapCoordinateSpace))
            .updating($waypointDrag) { value, state, _ in
                state = WaypointDrag(id: waypoint.id, translation: value.translation)
            }
            .onEnded { value in
                guard canDragWaypoints,
                      let start = mapProxy.convert(routeViewModel.displayedCoordinate(for: waypoint), to: .local),
                      let coordinate = mapProxy.convert(
                          CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height),
                          from: .local
                      ) else { return }
                routeViewModel.relocateManualWaypoint(id: waypoint.id, to: coordinate,
                                                      snapToRoad: routeCreationMode == .manual)
            }
    }

    private func handleMapTap(at screenPoint: CGPoint, using mapProxy: MapProxy) {
        guard let coordinate = mapProxy.convert(screenPoint, from: .local) else { return }
        selectPlace(at: coordinate, title: nil)
    }

    private func selectPlace(at coordinate: CLLocationCoordinate2D, title: String?) {
        let title = StopNaming.withoutTravelDirection(title)
        if placeField == .waypoint {
            guard !isGeneratingRoute, !isRouteEditor, builderMode == .automatic,
                  automaticWaypoints.count < RouteViewModel.maximumAutomaticWaypoints else { return }
            automaticWaypoints.append(MapWaypoint(coordinate: coordinate, title: title))
            automaticInputsChanged()
            placeField = nil
            clearAddressSearch()
            return
        }
        if placeField == .start {
            chooseStart(at: coordinate, title: title)
            return
        }

        let waypointID: UUID?
        if isRouteEditor {
            guard placeField == .stop || (placeField == .end && routeCreationMode == .savedRoute) else { return }
            switch routeCreationMode {
            case .manual:
                guard canAddManualStop else { return }
                waypointID = routeViewModel.selectManualWaypoint(at: coordinate, title: title,
                                                                 insertBeforeDestination: true)
            case .automatic:
                waypointID = routeViewModel.insertGeneratedRouteStop(at: coordinate, title: title)
            case .savedRoute:
                waypointID = routeViewModel.editLoadedPreset(at: coordinate, title: title,
                                                              replacingDestination: placeField == .end)
            }
        } else if routeCreationMode == .automatic {
            // Keep an unnamed pin separate from the generator's eventual stop name.
            automaticDestination = MapWaypoint(coordinate: coordinate, title: title)
            automaticInputsChanged()
            hasCentredOnUser = true
            cameraPosition = .region(neighborhoodRegion(center: coordinate))
            waypointID = nil
        } else {
            guard canAddManualStop else { return }
            let fallback = "Stop \(max(1, routeViewModel.waypoints.count))"
            waypointID = routeViewModel.selectManualWaypoint(at: coordinate, title: title ?? fallback,
                                                             snapToRoad: routeCreationMode == .manual)
        }

        if let waypointID, let waypoint = routeViewModel.waypoints.first(where: { $0.id == waypointID }) {
            if isRouteEditor, placeField == .stop {
                routeToFrameAfterAddingStop = routeViewModel.routeTaskID
                fitMapToEditorRoute()
            }
            Task {
                await routeViewModel.resolveWaypointName(id: waypointID, fallback: waypoint.title ?? "Stop",
                                                          preservingTitle: title != nil)
            }
        }
        placeField = nil
        clearAddressSearch()
    }

    private func openRouteEditor() {
        routeViewModel.beginEditingRoute()
        hasFinishedBuilding = true
        showsAutomaticWaypoints = false
        isMapExpanded = false
        isWaypointCardExpanded = true
        isWaypointListExpanded = false
        isEditingWaypoints = false
        isMovingStops = false
        placeField = nil
        clearAddressSearch()
    }

    private func undoRouteEdit() {
        routeViewModel.undoWaypointEdit()
        if builderMode == .manual, !canFinishManualRoute {
            if isRouteEditor {
                routeViewModel.endEditingRoute()
                hasFinishedBuilding = false
                isMapExpanded = false
                isWaypointCardExpanded = false
                isWaypointListExpanded = false
                isEditingWaypoints = false
                isMovingStops = false
                placeField = nil
                clearAddressSearch()
            }
            centreOnUserOnce(hasFix: locationManager.hasFix)
        }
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
        routeViewModel.changeStart(to: coordinate, title: title, currentLocation: currentLocation)
        if builderMode == .automatic { automaticInputsChanged() }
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

    private func automaticInputsChanged() {
        intervalRoute = nil
        detailedRoute = nil
        if !isGeneratingRoute { navigation.clearRouteGeneration() }
    }

    private func neighborhoodRegion(center: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: center, latitudinalMeters: 1_200, longitudinalMeters: 1_200)
    }

    private func waypointMapName(_ waypoint: MapWaypoint, index: Int, count: Int) -> String {
        StreetNameNormalizer.displayName(LocalizedText(waypoint.names), original: waypoint.title,
                                         language: editorLanguage, translates: bilingualNames)
            ?? waypointTitle(at: index, count: count)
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
        HStack(spacing: 4) {
            routeModeOption(.manual, title: "Manual", subtitle: "Place my own stops")
            routeModeOption(.automatic, title: "Automatic", subtitle: "Place stops for me")
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .disabled(isPreparingDrive || routeViewModel.isSavingRoute)
    }

    private func routeModeOption(_ mode: RouteCreationMode, title: LocalizedStringKey,
                                 subtitle: LocalizedStringKey) -> some View {
        let isSelected = builderMode == mode
        return Button {
            if !isSelected { resetPlanner(to: mode) }
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.title3.weight(isSelected ? .bold : .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                Text(subtitle)
                    .font(.caption2.smallCaps().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color.accentColor.opacity(0.16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9)
                                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
                        }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func manualBuilder(waypoints: [MapWaypoint], legs: [DrivingLeg]) -> some View {
        VStack(spacing: 8) {
            mapPreview(waypoints: waypoints, legs: legs)
                .frame(minHeight: 100, maxHeight: .infinity)
                .layoutPriority(-1)
            manualRouteProperties
            waypointCard(waypoints: waypoints)
        }
        .frame(maxHeight: .infinity)
    }

    private var manualRouteProperties: some View {
        VStack(spacing: 4) {
            addressSearchPanel(isAutomatic: false)

            HStack(spacing: 8) {
                Button("Done", systemImage: "checkmark") {
                    openRouteEditor()
                    focusMap(onWaypoints: routeViewModel.waypoints)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canFinishManualRoute)

                Button("Undo", systemImage: "arrow.uturn.backward") {
                    placeField = nil
                    clearAddressSearch()
                    undoRouteEdit()
                }
                .buttonStyle(.bordered)
                .disabled(!routeViewModel.canUndoWaypointEdit)

                Button("Clear", role: .destructive) { resetPlanner(to: .manual) }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            .padding(.bottom, 6)

            if locationManager.isDenied { permissionDeniedBanner }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func automaticBuilder(waypoints: [MapWaypoint], legs: [DrivingLeg], availableHeight: CGFloat) -> some View {
        let preview = mapPreview(waypoints: waypoints, legs: legs)
        let addresses = addressSearchPanel(isAutomatic: true)
        let options = automaticRoutePanel
        let setup = VStack(spacing: 6) {
            addresses
            options
            if let message = routeViewModel.errorMessage { errorBanner(message) }
        }
        return Group {
            if automaticStopMode == .roadTrip {
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 6) {
                        preview.frame(minHeight: 48, idealHeight: 48, maxHeight: .infinity)
                            .layoutPriority(-1)
                        setup.fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)

                    VStack(spacing: 6) {
                        preview.frame(height: 48)
                        ScrollView {
                            addresses
                            if let message = routeViewModel.errorMessage { errorBanner(message) }
                        }
                        .frame(idealHeight: 48)
                        options.fixedSize(horizontal: false, vertical: true)
                    }

                    // Keep controls reachable at accessibility sizes that cannot fit the options card.
                    ScrollView {
                        VStack(spacing: 6) {
                            preview.frame(height: 48)
                            setup
                        }
                    }
                }
            } else {
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 8) {
                        preview.frame(minHeight: 100, idealHeight: 100, maxHeight: .infinity)
                            .layoutPriority(-1)
                        setup.fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)

                    ScrollView {
                        VStack(spacing: 8) {
                            setup
                            preview.frame(height: isMapExpanded ? max(180, availableHeight * 0.4) : 135)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 6) {
                generateRouteButton
                if let intervalRoute {
                    Button("Use Interval Stops Now", systemImage: "clock") {
                        self.intervalRoute = nil
                        isUsingIntervalRoute = true
                        showAutomaticRoute(intervalRoute)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Opens the route with stops at the selected interval.")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var automaticWaypointsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Waypoints").font(.headline)
                Spacer()
                Text("\(automaticWaypoints.count) / \(RouteViewModel.maximumAutomaticWaypoints)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Done") { showsAutomaticWaypoints = false }
                    .buttonStyle(.bordered)
            }

            if automaticWaypoints.isEmpty {
                Text("Add a waypoint by searching for an address or tapping the map.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(Array(automaticWaypoints.enumerated()), id: \.element.id) { index, waypoint in
                        HStack {
                            Text((index + 1).formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(StreetNameNormalizer.displayName(LocalizedText(waypoint.names), original: waypoint.title,
                                                                  language: editorLanguage, translates: bilingualNames)
                                 ?? "Waypoint \(index + 1)")
                        }
                    }
                    .onMove { offsets, destination in
                        automaticWaypoints.move(fromOffsets: offsets, toOffset: destination)
                        automaticInputsChanged()
                    }
                    .onDelete { offsets in
                        automaticWaypoints.remove(atOffsets: offsets)
                        automaticInputsChanged()
                    }
                }
                .listStyle(.plain)
                .environment(\.editMode, .constant(.active))
            }

            Button("Add Waypoint", systemImage: "plus") {
                clearAddressSearch()
                placeField = .waypoint
            }
            .buttonStyle(.borderedProminent)
            .disabled(automaticWaypoints.count >= RouteViewModel.maximumAutomaticWaypoints)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func placeSelection(waypoints: [MapWaypoint], legs: [DrivingLeg], availableHeight: CGFloat) -> some View {
        let fieldsHeight: CGFloat = isRouteEditor ? 100 : (builderMode == .manual ? 192 : 145)
        let resultsHeight = CGFloat(addressResults.count) * 60
        let panelHeight = fieldsHeight + resultsHeight + (addressSearchMessage == nil ? 0 : 24)

        return VStack(spacing: 8) {
            ScrollView {
                if isRouteEditor {
                    addressSearchPanel(isAutomatic: false, isPreset: true)
                } else if builderMode == .manual {
                    manualRouteProperties
                } else {
                    addressSearchPanel(isAutomatic: true)
                }
            }
            .frame(height: min(panelHeight, availableHeight * 0.62))
            .scrollDismissesKeyboard(.interactively)

            mapPreview(waypoints: waypoints, legs: legs)
                .frame(maxHeight: .infinity)
        }
    }

    private var automaticRoutePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Route Options").font(.subheadline.weight(.semibold))
            automaticStopModePicker

            if automaticStopMode == .roadTrip {
                roadTripPresetSection
                routeOptionToggle("Use OpenStreetMap", isOn: $roadTripUsesOpenStreetMap,
                                  help: "About OpenStreetMap refinement") { isShowingRoadTripOSMHelp = true }
            } else {
                regularIntervalSection
            }

            routeOptionToggle("Expressway Usage", isOn: $isExpressModeEnabled,
                              help: "Express Mode help") { isShowingExpressHelp = true }

            if routeViewModel.draftStart == nil {
                Text("Waiting for your current location to use as the start.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(isGeneratingRoute)
        .alert("Express Mode", isPresented: $isShowingExpressHelp) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Route through highways are preferred when Express Mode is on")
        }
        .alert("Use OpenStreetMap", isPresented: $isShowingRoadTripOSMHelp) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("OpenStreetMap can be used to refine stopover selection, as its richer geographical data and more granular feature classifications allow for better identification of suitable stopping locations. The route generation can take much longer, in magnitudes of tens of minutes, which will happen in background while a provisional route would be made available in the time being.")
        }
        .padding([.horizontal, .bottom], isMapExpanded ? 6 : 10)
        .padding(.top, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var automaticStopModePicker: some View {
        VStack(spacing: 3) {
            Picker("Stop placement", selection: $automaticStopMode) {
                ForEach(AutomaticStopMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            HStack(alignment: .top, spacing: 0) {
                ForEach(AutomaticStopMode.allCases) { mode in
                    Text(mode == .regular ? "Short trips within a city" : "Multi-hour intercity trips")
                        .font(.caption2.smallCaps().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func routeOptionToggle(_ title: LocalizedStringKey, isOn: Binding<Bool>,
                                   help: LocalizedStringKey, showHelp: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
            Button(help, systemImage: "questionmark.circle", action: showHelp)
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 32, height: 32)
                .buttonStyle(.plain)
        }
    }

    private var generateRouteButton: some View {
        Button {
            hasAnsweredModePrompt = false
            generateAutomaticRoute()
        } label: {
            HStack(spacing: 7) {
                if isGeneratingRoute { ProgressView().controlSize(.small) }
                Text(isGeneratingRoute ? "Generating Route…" : "Generate Route")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isGenerateDisabled)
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
            Text("Stops favour roadside services, then attractions, then towns and cities.")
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

    private func generateAutomaticRoute() {
        let stopMode = automaticStopMode
        // Road Trip spacing is a time, so the metre interval is only needed (and only updated) in regular mode.
        let requestedInterval = stopMode == .roadTrip ? max(Double(stopIntervalInput) ?? 1_000, 1)
                                                      : (Double(stopIntervalInput) ?? 0)
        guard !isGeneratingRoute,
              let origin = routeViewModel.draftStart,
              let destination = automaticDestination,
              requestedInterval > 0 else { return }
        intervalRoute = nil
        detailedRoute = nil
        isUsingIntervalRoute = false
        let worker = RouteViewModel()
        let expressMode = isExpressModeEnabled
        let hours = tripHours
        let skipModePrompt = hasAnsweredModePrompt
        let via = automaticWaypoints
        let refine: ((RoadTripRefinement) -> Void)? = stopMode == .roadTrip && roadTripUsesOpenStreetMap
            ? { navigation.startRoadTripRefinement($0) } : nil
        navigation.startRouteGeneration(using: worker) {
            let effectiveInterval = await worker.generateAutomaticRoute(
                from: origin,
                through: via,
                to: destination,
                stopInterval: requestedInterval,
                expressMode: expressMode,
                stopMode: stopMode,
                tripHours: hours,
                skipModePrompt: skipModePrompt,
                onRoadTripBaseline: refine
            ) { preview in
                if !Task.isCancelled { intervalRoute = preview }
            }
            guard !Task.isCancelled else { return nil }
            if effectiveInterval != nil { await worker.updateRoute(estimatesGenerationTime: true) }
            guard !Task.isCancelled else { return nil }
            if let effectiveInterval, worker.hasCompleteRoute, worker.navigationSnapshotValidationError == nil {
                intervalRoute = nil
                if stopMode == .regular {
                    stopIntervalMeters = effectiveInterval
                    stopIntervalInput = formattedStopInterval(effectiveInterval)
                }
                if isUsingIntervalRoute { detailedRoute = worker }
                else { showAutomaticRoute(worker) }
                let message: String
                if stopMode == .roadTrip {
                    message = "Apple Maps Road Trip route ready."
                } else if worker.usesAddressFallback {
                    message = "Route ready with interval stops. OpenStreetMap was unavailable."
                } else if worker.hasReducedOSMCoverage {
                    message = "Detailed route ready. Some sections had limited OpenStreetMap data."
                } else {
                    message = "Detailed route ready."
                }
                AccessibilityNotification.Announcement(message).post()
                return .ready(worker, message: message)
            } else if let suggestion = worker.modeSuggestion {
                modeSuggestion = suggestion
                return nil
            } else {
                var message = worker.errorMessage ?? worker.navigationSnapshotValidationError
                    ?? "Could not finish calculating the detailed route."
                if isUsingIntervalRoute {
                    message += " Your interval route is still available."
                }
                AccessibilityNotification.Announcement(message).post()
                return .failed(message)
            }
        }
    }

    private func showAutomaticRoute(_ route: RouteViewModel) {
        if routeViewModel !== route { provisionalIdentity = nil }
        routeViewModel = route
        automaticDestination = route.waypoints.last
        openRouteEditor()
        if route.usesIntervalEstimates { assignProvisionalIdentity(name: suggestedRouteName()) }
        focusMap(onWaypoints: route.waypoints)
    }

    private var detailedRouteButton: some View {
        Button("Open Route Editor", systemImage: "map") {
            guard let detailedRoute else { return }
            self.detailedRoute = nil
            isUsingIntervalRoute = false
            showAutomaticRoute(detailedRoute)
        }
        .buttonStyle(.bordered)
        .disabled(isPreparingDrive || routeViewModel.isSavingRoute || routeViewModel.isRefreshingRoute)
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

    private var routeHeader: some View {
        VStack(spacing: 4) {
            HStack {
                AppPageTitle(isRouteEditor ? "Route Editor" : "Route Builder")
                if isRouteEditor {
                    Button("Builder", systemImage: "chevron.left") { resetPlanner(to: builderMode) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Start a new route in the Route Builder")
                        .disabled(editorIsBusy)
                    Button("Library", systemImage: "books.vertical") { navigation.tab = .library }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Return to Route Library")
                        .disabled(editorIsBusy)
                }
            }
            .padding(.horizontal, 4)

            if isRouteEditor || routeIdentity != nil {
                ZStack {
                    // Reserve the row height without adding a blank line to the aligned route name.
                    Text(verbatim: " ")
                        .font(.headline)
                        .lineLimit(2, reservesSpace: true)
                        .hidden()

                    HStack(alignment: .center, spacing: 8) {
                        if let routeIdentity {
                            RouteNumberChip(number: routeIdentity.number, color: routeIdentity.color)
                        }
                        Text(routeIdentity?.name ?? "Preparing route…")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    .accessibilityElement(children: .combine)
                }

                routeStatistics
                if isRouteEditor {
                    HStack {
                        if let member = routeViewModel.branchSource ?? routeViewModel.loadedPreset {
                            branchControl(member)
                        }
                        directionControl
                    }
                    .font(.caption.weight(.semibold))
                    .disabled(editorIsBusy || routeViewModel.waypoints.count < 2)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    private var familyBases: [SavedRoute] {
        navigation.routes.filter { $0.branchSuffix.isEmpty && !RouteNumberParts($0.routeNumber).digits.isEmpty }
    }

    private func branchControl(_ member: SavedRoute) -> some View {
        Button {
            branchPicker = .family(member.familyKey)
        } label: {
            HStack(spacing: 4) {
                Label("[Branch]", systemImage: "arrow.triangle.branch").bold()
                    .fixedSize()
                Text(routeIdentity?.number ?? member.routeNumber).lineLimit(1)
            }
        }
    }

    private var directionControl: some View {
        Menu {
            if let member = routeViewModel.loadedPreset {
                Button("→ \(member.forwardDirection.destinationName ?? "Destination")") { navigation.edit(member) }
                    .disabled(!routeViewModel.isLoadedReverse)
                if let reverse = member.reverseDirection {
                    Button("→ \(reverse.destinationName ?? "Origin")") { navigation.edit(member, reversed: true) }
                        .disabled(routeViewModel.isLoadedReverse)
                } else if !routeViewModel.isLoadedReverse {
                    Button("Calculate reverse direction", action: reverseEditorDirection)
                }
            } else {
                Button("Reverse direction", action: reverseEditorDirection)
            }
            if routeCreationMode == .savedRoute {
                Button("Change destination", systemImage: "mappin") { clearAddressSearch(); placeField = .end }
            }
        } label: {
            HStack(spacing: 4) {
                Label("[Direction]", systemImage: "arrow.right").bold()
                    .fixedSize()
                Text(routeViewModel.waypoints.last?.title ?? "Destination").lineLimit(1)
            }
        }
    }

    private func reverseEditorDirection() {
        isEditingWaypoints = false
        isMovingStops = false
        let editor = routeViewModel
        Task {
            await editor.reverseEditedRoute()
            if isRouteEditor, routeViewModel === editor { focusMap(onWaypoints: editor.waypoints) }
        }
    }

    @ViewBuilder private func branchRoutePicker(for scope: BranchPickerScope) -> some View {
        switch scope {
        case .existingRoute:
            BranchRoutePicker(title: "Choose Base Route", routes: familyBases) { route in
                branchPicker = nil
                navigation.createBranch(of: route)
            }
        case .family(let key):
            let routes = navigation.routes.filter { $0.familyKey == key }
            let base = familyBases.first { $0.familyKey == key }
            BranchRoutePicker(title: "Branch", routes: routes, selectedID: routeIdentity?.routeID, base: base,
                              onCreateBranch: { route in
                                  branchPicker = nil
                                  navigation.createBranch(of: route)
                              }) { route in
                branchPicker = nil
                navigation.edit(route)
            }
        }
    }

    private func assignProvisionalIdentity(name: String) {
        guard routeIdentity == nil else { return }
        provisionalIdentity = DriveIdentity(routeID: nil, number: suggestedRouteNumber(),
                                             name: name, color: savedRouteColor(from: routeSummaryColor))
    }

    private func placeRow(_ field: PlaceField, label: String? = nil, value: String, icon: String) -> some View {
        Button {
            clearAddressSearch()
            placeField = field
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(field == .start ? Color.blue : Color.red)
                    .frame(width: 18)
                Text(label ?? field.rawValue).font(.caption).foregroundStyle(.secondary)
                    .frame(minWidth: 58, alignment: .leading)
                Text(value).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var inlineWaypointButton: some View {
        HStack(spacing: 5) {
            Rectangle().fill(.quaternary).frame(height: 1)
            Button {
                showsAutomaticWaypoints = true
            } label: {
                Label {
                    if automaticWaypoints.isEmpty { Text("Add Waypoint") }
                    else { Text("Add Waypoint · \(automaticWaypoints.count.formatted())") }
                } icon: {
                    Image(systemName: "plus")
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 5)
                .frame(minHeight: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the waypoint card")
            Rectangle().fill(.quaternary).frame(height: 1)
        }
    }

    private func addressSearchPanel(isAutomatic: Bool, isPreset: Bool = false) -> some View {
        VStack(spacing: 2) {
            if placeField == .waypoint {
                Text("Add waypoint · Tap the map or search for an address")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if isPreset && placeField == .stop {
                Text("Add stop · Tap the map or search for an address")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !isPreset {
                placeRow(.start, value: routeViewModel.draftStart?.title ?? "Current Location", icon: "location.fill")
                if isAutomatic {
                    inlineWaypointButton
                    placeRow(.end, value: automaticDestination?.title ??
                             (automaticDestination == nil ? "Choose destination" : "Destination pin set"), icon: "mappin")
                        .accessibilityLabel("Choose destination")
                } else {
                    Divider()
                    placeRow(.stop, label: "Next stop", value: canAddManualStop
                             ? "Search or tap the map" : "\(StopPlacementService.maximumStops)-stop limit reached", icon: "plus.circle")
                        .disabled(!canAddManualStop)
                        .accessibilityLabel("Add next stop")
                }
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
                            automaticDestination = nil
                            automaticInputsChanged()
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
                    TextField(placeField == .stop && !isRouteEditor && builderMode == .manual
                              ? "Search for the next stop" : "Search \(placeField.rawValue.lowercased()) or tap map",
                              text: $addressQuery)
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
        .disabled((isGeneratingRoute && !isRouteEditor) || isPreparingDrive || routeViewModel.isSavingRoute)
        .padding(.horizontal, isAutomatic && !isMapExpanded ? 14 : 10)
        .padding(.top, isAutomatic && !isMapExpanded ? 14 : 10)
        .padding(.bottom, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func routeEditor(waypoints: [MapWaypoint]) -> some View {
        let validationError = routeViewModel.navigationSnapshotValidationError
        let canStartDrive = routeViewModel.hasCompleteRoute && validationError == nil

        return VStack(spacing: 4) {
            waypointCard(waypoints: waypoints)

            routeValidationMessage(waypointCount: waypoints.count, validationError: validationError)
                .padding(.horizontal, 12)

            routeActions(canStartDrive: canStartDrive)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

            if isUsingIntervalRoute {
                if detailedRoute != nil, navigation.routeGenerationStatus == nil { detailedRouteButton }
                if routeViewModel.usesIntervalEstimates {
                    Text("Interval stops use estimated travel times from the initial route.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let message = routeViewModel.errorMessage {
                errorBanner(message)
                    .padding(.horizontal)
            }
            if let seconds = routeViewModel.etaRetrySecondsRemaining {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Retrying ETA calculations in \(seconds) seconds…")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
            if let message = routeViewModel.saveMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(message.hasPrefix("Could not") ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
            if let message = routeViewModel.roadTripSpacingMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
        }
        .frame(maxHeight: isWaypointCardExpanded ? .infinity : nil, alignment: .top)
    }

    private func waypointCard(waypoints: [MapWaypoint]) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isWaypointCardExpanded.toggle()
                        if !isWaypointCardExpanded {
                            isWaypointListExpanded = false
                            isEditingWaypoints = false
                        }
                    }
                } label: {
                    HStack {
                        if isRouteEditor || isWaypointCardExpanded {
                            Text("Waypoint List")
                        } else {
                            Text("\(waypoints.count) / \(StopPlacementService.maximumStops) stops selected")
                        }
                        Spacer()
                        if !isRouteEditor {
                            Image(systemName: isWaypointCardExpanded ? "chevron.up" : "chevron.down")
                        }
                    }
                    .font(isRouteEditor ? .headline : .subheadline.weight(.semibold))
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isRouteEditor ? .isHeader : [])
                .accessibilityHint(isWaypointCardExpanded ? "Collapse waypoint list" : "Show waypoint list")

                if isRouteEditor {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isWaypointListExpanded.toggle()
                            isWaypointCardExpanded = true
                        }
                    } label: {
                        Image(systemName: isWaypointListExpanded
                              ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .frame(minWidth: 34, minHeight: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isWaypointListExpanded ? "Restore editor layout" : "Maximize waypoint list")
                }
            }
            .padding(.horizontal, 12)

            if isRouteEditor {
                editorActions
                    .padding(.horizontal, 8)
                if canDragWaypoints && !isWaypointListExpanded {
                    Text("Drag a stop on the map to move it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }
            }

            if isWaypointCardExpanded {
                if !routeViewModel.loadedReverseReviewStopIDs.isEmpty {
                    Label("Check flagged reverse stop positions.", systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }
                waypointList(waypoints: waypoints)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func waypointList(waypoints: [MapWaypoint]) -> some View {
        List {
            ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                let endpoint = isRouteEditor && (index == 0 || index == waypoints.count - 1)
                VStack(spacing: 2) {
                    waypointRow(waypoint, index: index, count: waypoints.count)
                    if index > 0, index < waypoints.count - 1, waypoint.plannedDwellSeconds > 0 {
                        waypointStopoverRow(waypoint)
                    }
                }
                .id(waypoint.id)
                .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
                .listRowBackground(Color.clear)
                .deleteDisabled(endpoint || editorIsBusy)
                .moveDisabled(endpoint || editorIsBusy)
            }
            .onMove(perform: routeViewModel.moveWaypoints)
            .onDelete(perform: routeViewModel.removeWaypoints(at:))

            if isRouteEditor && routeViewModel.hasCompleteRoute {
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
        .frame(minHeight: 66, maxHeight: .infinity)
    }

    private var editorActions: some View {
        HStack(alignment: .top, spacing: 4) {
            Group {
                editorButton("Add Stop", icon: "plus.circle") {
                    isEditingWaypoints = false
                    clearAddressSearch()
                    routeToFrameAfterAddingStop = nil
                    placeField = .stop
                    fitMapToEditorRoute()
                }
                .disabled(routeViewModel.waypoints.count < 2 ||
                          (routeCreationMode == .manual && !canAddManualStop) ||
                          (routeCreationMode == .automatic && !routeViewModel.hasCompleteRoute))

                editorButton(isEditingWaypoints ? "Done" : "Reorder",
                             icon: isEditingWaypoints ? "checkmark" : "arrow.up.arrow.down") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isMovingStops = false
                        isWaypointCardExpanded = true
                        isEditingWaypoints.toggle()
                    }
                }
                .disabled(routeViewModel.waypoints.count < 3)

                editorButton("Undo", icon: "arrow.uturn.backward", action: undoRouteEdit)
                    .disabled(!routeViewModel.canUndoWaypointEdit)

                editorButton("Clear", icon: "trash", role: .destructive) {
                    resetPlanner(to: routeCreationMode == .savedRoute ? .manual : routeCreationMode)
                }
            }
            .disabled(editorIsBusy)

            if let recalculationTask {
                editorButton("Cancel", icon: "xmark.circle") {
                    recalculationTask.cancel()
                }
                .accessibilityLabel("Cancel recalculation")
            } else {
                editorButton("Recalculate", icon: "arrow.clockwise", action: recalculateEditorRoute)
                    .disabled(editorIsBusy || routeViewModel.isCalculating || routeViewModel.waypoints.count < 2)
            }
        }
    }

    private func recalculateEditorRoute() {
        isEditingWaypoints = false
        isMovingStops = false
        let editor = routeViewModel
        recalculationTask = Task {
            defer { recalculationTask = nil }
            if await editor.recalculateEditedRoute(), isRouteEditor, routeViewModel === editor {
                focusMap(onWaypoints: editor.waypoints)
            }
        }
    }

    private func editorButton(_ title: String, icon: String, role: ButtonRole? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.subheadline.weight(.semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? Color.red : Color.accentColor)
    }

    @ViewBuilder
    private func routeValidationMessage(waypointCount: Int, validationError: String?) -> some View {
        if routeViewModel.hasCompleteRoute {
            if let message = validationError {
                Label("Drive unavailable: \(message)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(spacing: 6) {
                if routeViewModel.isCalculating {
                    ProgressView().controlSize(.small)
                    Text("Calculating route…")
                } else {
                    Image(systemName: "info.circle")
                    if waypointCount >= 2 {
                        Text("Complete route calculations before starting a drive.")
                    } else {
                        Text(routeCreationMode == .manual ? "Add the next stop to complete the route."
                                                         : "Add a destination to complete the route.")
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func routeActions(canStartDrive: Bool) -> some View {
        HStack(spacing: 8) {
            if canStartDrive {
                Button(action: startDrive) {
                    HStack(spacing: 5) {
                        if isPreparingDrive || (routeViewModel.isRefreshingRoute && recalculationTask == nil) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "car.fill")
                        }
                        Text("Start Drive")
                            .font(.body.bold())
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPreparingDrive || routeViewModel.isRefreshingRoute)
                .accessibilityValue(recalculationTask != nil ? "Recalculating route" :
                                    isPreparingDrive || routeViewModel.isRefreshingRoute ? "Refreshing leg times" : "")
            } else {
                Spacer(minLength: 0)
            }

            HStack(spacing: 4) {
                if !isNewRoute {
                    Button("Save Changes", systemImage: "square.and.arrow.down", action: persistRouteChanges)
                        .font(.subheadline)
                    Button("Edit Details", systemImage: "slider.horizontal.3", action: presentSaveForm)
                        .labelStyle(.iconOnly)
                } else {
                    Button("Save Route", systemImage: "square.and.arrow.down", action: presentSaveForm)
                        .font(.subheadline)
                }
            }
            .buttonStyle(.bordered)
            .disabled(!routeViewModel.hasCompleteRoute || routeViewModel.isSavingRoute || routeViewModel.isRefreshingRoute)
        }
        .controlSize(.small)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func presentSaveForm() {
        assignProvisionalIdentity(name: suggestedRouteName())
        guard let routeIdentity else { return }
        pendingRouteOverwriteNumber = ""
        isConfirmingRouteOverwrite = false
        saveFailure = nil
        showsLocalizedNames = false
        showsReturnRouteName = false
        savesReverseDirection = isNewRoute || routeViewModel.loadedPreset?.reverseDirection != nil
        let number: String
        if let source = routeViewModel.branchSource {
            number = source.nextBranchNumber(in: navigation.routes) ?? ""
            if number.isEmpty {
                saveFailure = "All branch suffixes for route \(source.familyKey) are in use. Choose a different route number."
            }
        } else {
            number = specialSaveRequest == nil ? routeIdentity.number : suggestedRouteNumber()
        }
        configureRouteNumberFields(from: number)
        let branch = routeViewModel.loadedPreset?.branchNames
        routeNameInput = isNewRoute ? fallbackSaveName(returning: false) : routeIdentity.name
        returnRouteNameInput = branch?.name(reversed: !routeViewModel.isLoadedReverse) ?? fallbackSaveName(returning: true)
        routeNameEdited = !isNewRoute
        returnRouteNameEdited = branch != nil
        localizedRouteNames = routeIdentity.names.values
        selectedRouteColor = routeIdentity.color.swiftUIColor
        nameSuggestionRequest = isNewRoute ? UUID() : nil
        if specialSaveRequest == nil { isShowingSaveForm = true }
    }

    private func closeSaveForm() {
        nameSuggestionRequest = nil
        dismissSaveKeyboard()
        if let specialSaveRequest { navigation.consumeSpecialSaveRequest(specialSaveRequest) }
        else { isShowingSaveForm = false }
    }

    private var fallbackBranchQualifier: String { "'\(routeNumberSuffix)'" }

    private func suggestedQualifier(_ destination: String?, base: SavedRoute, reversed: Bool) -> String {
        let reference = reversed ? base.reverseDirection?.destinationName ?? base.waypoints.first?.title : base.forwardDirection.destinationName
        if let destination, !destination.isEmpty, destination.localizedCaseInsensitiveCompare(reference ?? "") != .orderedSame {
            return "to " + destination
        }
        return fallbackBranchQualifier
    }

    private func startDrive() {
        guard !isPreparingDrive, !routeViewModel.isRefreshingRoute else { return }
        assignProvisionalIdentity(name: suggestedRouteName())
        guard let routeIdentity else { return }
        navigation.startDrive(from: routeViewModel, identity: routeIdentity)
    }

    private var routeStatistics: some View {
        let hasRoute = routeViewModel.hasCompleteRoute
        let distance = hasRoute ? formattedDistance(routeViewModel.totalDistance) : "—"
        let duration = hasRoute ? formattedDuration(routeViewModel.totalTravelTime) : "—"
        let stopCount = max(routeViewModel.waypoints.count - 2, 0)
        let arrival = hasRoute ? routeViewModel.estimatedArrival(at: routeViewModel.waypoints.count - 1) : nil
        return Text("\(distance)  ·  \(duration)  ·  \(stopCount) stops  ·  ETA \(arrival?.formatted(date: .omitted, time: .shortened) ?? "Pending")")
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private var routeRefreshRow: some View {
        VStack(spacing: 6) {
            Button {
                Task { await routeViewModel.refreshRoute() }
            } label: {
                HStack(spacing: 8) {
                    if routeViewModel.isRefreshingRoute && recalculationTask == nil {
                        ProgressView().controlSize(.small)
                        Text("Refreshing travel times and ETAs…")
                    } else {
                        Label("Refresh travel times and ETA", systemImage: "arrow.clockwise")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(editorIsBusy)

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
                    Text(waypointMapName(waypoint, index: index, count: count))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if routeViewModel.loadedReverseReviewStopIDs.contains(waypoint.id) {
                        reverseReviewIcon
                    }
                }
                if let english = StreetNameNormalizer.displayName(LocalizedText(waypoint.names), original: waypoint.title, language: "en", translates: bilingualNames), english != waypointMapName(waypoint, index: index, count: count) {
                    Text("EN · " + english)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let french = StreetNameNormalizer.displayName(LocalizedText(waypoint.names), original: waypoint.title, language: "fr", translates: bilingualNames), french != waypointMapName(waypoint, index: index, count: count) {
                    Text("FR · " + french)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if index == 0 || index == count - 1 {
                let badgeColor: Color = index == 0 ? .blue : .red
                Text(index == 0 ? "Start" : "Terminus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.12), in: Capsule())
                    .fixedSize()
            }

            Button {
                editingWaypoint = waypoint
            } label: {
                Image(systemName: "pencil.circle").font(.title3)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Edit waypoint")
            .disabled(editorIsBusy)

            VStack(alignment: .trailing, spacing: 2) {
                if index > 0 {
                    let duration = routeViewModel.estimatedLegTime(at: index).map(formattedDuration)
                    Text(duration ?? "Pending")
                        .font(.subheadline)
                        .accessibilityLabel("Travel time \(duration ?? "pending")")
                }
                Text("ETA · \(routeViewModel.estimatedArrival(at: index)?.formatted(date: .omitted, time: .shortened) ?? "pending")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.trailing)
            .layoutPriority(1)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { focusMap(on: waypoint) }
    }

    private func waypointStopoverRow(_ waypoint: MapWaypoint) -> some View {
        let minutes = max(1, Int((TimeInterval(waypoint.plannedDwellSeconds) / 60).rounded()))
        let title: LocalizedStringKey = minutes == 1 ? "Stopover for 1 minute" : "Stopover for \(minutes) minutes"

        return Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 44)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .trailing) {
                Button {
                    editingWaypoint = waypoint
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption.weight(.semibold))
                        .frame(width: 44, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Edit stopover duration")
                .disabled(editorIsBusy)
            }
    }

    private func focusMap(on waypoint: MapWaypoint) {
        let coordinate = routeViewModel.displayedCoordinate(for: waypoint)
        cameraPosition = .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 700, longitudinalMeters: 700))
    }

    private func fitMapToEditorRoute() {
        focusMap(onWaypoints: routeViewModel.waypoints, including: routeViewModel.legs)
    }

    private func focusMap(onWaypoints waypoints: [MapWaypoint], including legs: [DrivingLeg] = []) {
        guard !waypoints.isEmpty else { return }
        var rect = legs.reduce(MKMapRect.null) { $0.union($1.polyline.boundingMapRect) }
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
            GeometryReader { geometry in
                let formWidth = min(max(geometry.size.width - 32, 0), 480)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        saveRoutePreview
                        saveNumberSection(affixWidth: max(formWidth - 16, 0) * 0.27)
                        saveNameSection
                        saveColourSection
                        saveDirectionSection
                        if routeViewModel.isSavingRoute {
                            ProgressView(routeViewModel.saveMessage ?? "Saving route…")
                                .font(.footnote)
                        } else if let saveFailure {
                            Label(saveFailure, systemImage: "exclamationmark.circle")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                    .disabled(routeViewModel.isSavingRoute)
                    .frame(width: formWidth)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .submitLabel(.done)
            .onSubmit(dismissSaveKeyboard)
            .onChange(of: completeRouteNumber) { previous, _ in updateSaveNames(afterChanging: previous) }
            .task(id: nameSuggestionRequest) {
                guard let request = nameSuggestionRequest else { return }
                await generateRouteNameSuggestion(for: request)
            }
            .navigationTitle("Save Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color(uiColor: .secondarySystemGroupedBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: closeSaveForm)
                        .disabled(routeViewModel.isSavingRoute)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: saveRouteWithOverwriteCheck)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(routeViewModel.isSavingRoute || routeViewModel.isRefreshingRoute ||
                                  !routeViewModel.hasCompleteRoute || routeNumberDigits.isEmpty || !hasValidSaveAffixes ||
                                  routeNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done", action: dismissSaveKeyboard)
                }
            }
        }
        .interactiveDismissDisabled(routeViewModel.isSavingRoute)
        .alert("Overwrite saved route?", isPresented: $isConfirmingRouteOverwrite) {
            Button("Cancel", role: .cancel) { }
            Button("Overwrite", role: .destructive, action: persistRoute)
        } message: {
            Text("Route number \(pendingRouteOverwriteNumber) is already in your library. Saving will replace that route.")
        }
    }

    private var saveRoutePreview: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                RouteNumberChip(number: completeRouteNumber, color: saveRouteColour)
                Text(routeNameInput.isEmpty ? "Route name" : routeNameInput)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            routeStatistics
            Divider()
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    private func saveNumberSection(affixWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            saveSectionTitle("Route Number")
            HStack(alignment: .top, spacing: 8) {
                saveNumberField("Prefix", text: $routeNumberPrefix, field: .prefix)
                    .frame(width: affixWidth)
                saveNumberField("Number", text: $routeNumberDigits, field: .number)
                    .frame(maxWidth: .infinity)
                saveNumberField("Suffix", text: $routeNumberSuffix, field: .suffix)
                    .frame(width: affixWidth)
            }
            if !hasValidSaveAffixes {
                Text("Use up to two letters A–Z in each prefix and suffix.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func saveNumberField(_ title: LocalizedStringKey, text: Binding<String>, field: SaveField) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            saveFieldSurface {
                TextField("—", text: text)
                    .font(field == .number ? .title.bold() : .title3.weight(.semibold))
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .keyboardType(field == .number ? .numberPad : .asciiCapable)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focusedSaveField, equals: field)
                    .accessibilityLabel(Text(title))
                    .frame(minHeight: 38)
                    .onChange(of: text.wrappedValue) { _, value in
                        let cleaned = field == .number ? String(value.filter(\.isNumber)) : RouteNumberParts.sanitizedAffix(value)
                        if cleaned != value { text.wrappedValue = cleaned }
                    }
            }
        }
    }

    private var saveNameSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            saveSectionTitle("Route Name")
            HStack(spacing: 8) {
                saveFieldSurface {
                    TextField("Route name", text: Binding(
                        get: { routeNameInput },
                        set: {
                            routeNameInput = $0
                            routeNameEdited = true
                            nameSuggestionRequest = nil
                        }
                    ))
                    .focused($focusedSaveField, equals: .name)
                    .textInputAutocapitalization(.words)
                }
                Button("Generate") { nameSuggestionRequest = UUID() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(nameSuggestionRequest != nil || !routeViewModel.hasCompleteRoute)
            }
            if nameSuggestionRequest != nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Finding a suggested name…").font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            saveFieldSurface {
                DisclosureGroup("Names in Other Languages", isExpanded: $showsLocalizedNames) {
                    VStack(spacing: 10) {
                        localizedSaveNameField("English", language: "en", field: .englishName)
                        localizedSaveNameField("Français", language: "fr", field: .frenchName)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
            }
        }
    }

    private func localizedSaveNameField(_ title: LocalizedStringKey, language: String, field: SaveField) -> some View {
        LabeledContent(title) {
            TextField("Optional", text: Binding(
                get: { localizedRouteNames[language] ?? "" },
                set: { localizedRouteNames[language] = $0 }
            ))
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.words)
            .focused($focusedSaveField, equals: field)
            .accessibilityLabel(Text(title))
        }
    }

    private var saveColourSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            saveSectionTitle("Route Colour")
            saveFieldSurface {
                if let source = saveColourSource {
                    LabeledContent {
                        Circle()
                            .fill(saveRouteColour.swiftUIColor)
                            .frame(width: 25, height: 25)
                            .accessibilityHidden(true)
                    } label: {
                        Text("Inherited from route \(source.routeNumber)")
                    }
                    .font(.subheadline)
                } else {
                    ColorPicker("Choose route colour", selection: $selectedRouteColor, supportsOpacity: false)
                        .font(.subheadline)
                }
            }
        }
    }

    private var saveDirectionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            saveSectionTitle("Route Direction")
            saveFieldSurface {
                Toggle("Save Both Directions", isOn: $savesReverseDirection)
                    .font(.subheadline)
            }
            if savesReverseDirection {
                if routeViewModel.loadedPreset?.reverseDirection == nil {
                    Text("A return route will be calculated and saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Both saved directions will be kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if saveBranchBaseName != nil {
                    saveFieldSurface {
                        DisclosureGroup("Return Route Name", isExpanded: $showsReturnRouteName) {
                            TextField("Return route name", text: Binding(
                                get: { returnRouteNameInput },
                                set: {
                                    returnRouteNameInput = $0
                                    returnRouteNameEdited = true
                                }
                            ))
                            .focused($focusedSaveField, equals: .returnName)
                            .textInputAutocapitalization(.words)
                            .padding(.top, 8)
                        }
                        .font(.subheadline)
                    }
                }
            } else {
                Text("Save the current direction only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func saveSectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func saveFieldSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.4))
                    .allowsHitTesting(false)
            }
    }

    private func dismissSaveKeyboard() {
        focusedSaveField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func suggestedRouteNumber() -> String {
        let routes = navigation.routes
        let usedNumbers = Set(routes.map(\.routeNumber))
        var nextNumber = (routes.compactMap { Int(String($0.routeNumber.filter(\.isNumber))) }.max() ?? 0) + 1
        while usedNumbers.contains(String(nextNumber)) { nextNumber += 1 }
        return String(nextNumber)
    }

    private func randomRouteColor() -> Color {
        Color(hue: Double.random(in: 0...1), saturation: 0.76, brightness: 0.72)
    }

    private var completeRouteNumber: String {
        routeNumberPrefix + routeNumberDigits + routeNumberSuffix
    }

    private var hasValidSaveAffixes: Bool {
        RouteNumberParts.sanitizedAffix(routeNumberPrefix) == routeNumberPrefix &&
            RouteNumberParts.sanitizedAffix(routeNumberSuffix) == routeNumberSuffix
    }

    private var saveBranchBase: SavedRoute? { saveBranchBase(for: completeRouteNumber) }

    private func saveBranchBase(for number: String) -> SavedRoute? {
        let parts = RouteNumberParts(number)
        guard !parts.suffix.isEmpty else { return nil }
        let familyKey = parts.prefix + parts.digits
        if let base = familyBases.first(where: { $0.familyKey == familyKey }) { return base }
        if let source = routeViewModel.branchSource, source.familyKey == familyKey { return source }
        return nil
    }

    private var saveBranchBaseName: String? {
        if let saveBranchBase { return saveBranchBase.name }
        guard !routeNumberSuffix.isEmpty, let saved = routeViewModel.loadedPreset,
              saved.familyKey == routeNumberPrefix + routeNumberDigits else { return nil }
        return saved.branchNames?.base
    }

    private var saveColourSource: SavedRoute? {
        guard !routeNumberDigits.isEmpty else { return nil }
        let familyKey = routeNumberPrefix + routeNumberDigits
        let loaded = routeViewModel.loadedPreset
        if !routeNumberSuffix.isEmpty, let saveBranchBase, saveBranchBase.id != loaded?.id { return saveBranchBase }
        guard familyKey != loaded?.familyKey else { return nil }
        if routeNumberSuffix.isEmpty, familyBases.contains(where: { $0.familyKey == familyKey }) { return nil }
        return navigation.routes.first { $0.familyKey == familyKey }
    }

    private var saveRouteColour: SavedRouteColor {
        guard let source = saveColourSource else { return savedRouteColor(from: selectedRouteColor) }
        if let loaded = routeViewModel.loadedPreset, !loaded.branchSuffix.isEmpty,
           loaded.familyKey == source.familyKey { return loaded.color }
        return source.color
    }

    private func saveRouteWithOverwriteCheck() {
        guard hasValidSaveAffixes else { return }
        nameSuggestionRequest = nil
        dismissSaveKeyboard()
        pendingRouteOverwriteNumber = completeRouteNumber
        let currentID = (routeViewModel.savedRoute ?? routeViewModel.loadedPreset)?.id
        let duplicateExists = navigation.routes.contains {
            $0.id != currentID && $0.routeNumber.caseInsensitiveCompare(pendingRouteOverwriteNumber) == .orderedSame
        }
        if duplicateExists {
            if routeViewModel.branchSource != nil {
                saveFailure = "This branch number is already in use. Choose an available route number."
            } else {
                isConfirmingRouteOverwrite = true
            }
        } else {
            persistRoute()
        }
    }

    private func persistRoute() {
        saveFailure = nil
        let number = pendingRouteOverwriteNumber.isEmpty ? completeRouteNumber : pendingRouteOverwriteNumber
        let reversesOrder = routeViewModel.isLoadedReverse && !isNewRoute && savesReverseDirection
        let branch = saveBranchBaseName.map { base in
            var names = BranchNames(base: base, forward: "", reverse: "")
            names.setName(routeNameInput, reversed: reversesOrder)
            let returnName = returnRouteNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
            names.setName(returnName.isEmpty ? fallbackSaveName(returning: true) : returnName, reversed: !reversesOrder)
            return names
        }
        let name = branch?.name(reversed: false) ?? routeNameInput
        let color = saveRouteColour
        let includesReverse = savesReverseDirection
        let tripID = specialSaveRequest?.id
        let returnBase = returnRouteNameEdited ? nil : saveBranchBase
        let returnFallback = fallbackBranchQualifier
        let generateCityLinkName = isNewRoute && branch == nil && !routeNameEdited
        let translations = localizedRouteNames.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.value.isEmpty }
        Task {
            guard await routeViewModel.saveRoute(routeNumber: number, name: name, color: color, localizedNames: translations,
                                                 includesReverse: includesReverse, branchNames: branch,
                                                 returnBase: returnBase, returnFallback: returnFallback,
                                                 generateCityLinkName: generateCityLinkName,
                                                 replacingSpecialTripID: tripID) else {
                saveFailure = routeViewModel.saveMessage ?? "Could not save the route. Please try again."
                return
            }
            finishRouteSave()
            closeSaveForm()
        }
    }

    private func persistRouteChanges() {
        Task {
            if await routeViewModel.saveRouteChanges() { finishRouteSave() }
        }
    }

    private func finishRouteSave() {
        if let savedRoute = routeViewModel.savedRoute {
            provisionalIdentity = DriveIdentity(route: savedRoute)
        }
        navigation.reloadRoutes(recordingActivityFor: routeViewModel.savedRoute?.id)
    }

    private func configureRouteNumberFields(from fullNumber: String) {
        let parts = RouteNumberParts(fullNumber)
        routeNumberDigits = parts.digits
        routeNumberPrefix = parts.prefix
        routeNumberSuffix = parts.suffix
    }

    private func fallbackSaveName(returning: Bool) -> String {
        guard let base = saveBranchBase else {
            if let baseName = saveBranchBaseName { return baseName + " " + fallbackBranchQualifier }
            return suggestedRouteName(returning: returning)
        }
        let destination = returning ? routeViewModel.waypoints.first?.title : routeViewModel.waypoints.last?.title
        let reversed = returning != routeViewModel.isLoadedReverse
        let qualifier = suggestedQualifier(destination, base: base, reversed: reversed)
        return base.name + " " + qualifier
    }

    private func updateSaveNames(afterChanging previous: String) {
        saveFailure = nil
        let base = saveBranchBase
        guard saveBranchBase(for: previous)?.id != base?.id ||
                (base != nil && RouteNumberParts(previous).suffix != routeNumberSuffix) else { return }
        if !routeNameEdited {
            routeNameInput = fallbackSaveName(returning: false)
            nameSuggestionRequest = routeNumberDigits.isEmpty ? nil : UUID()
        } else {
            nameSuggestionRequest = nil
        }
        if !returnRouteNameEdited { returnRouteNameInput = fallbackSaveName(returning: true) }
    }

    private func generateRouteNameSuggestion(for request: UUID) async {
        let revision = routeViewModel.routeTaskID
        let suggestion: String?
        if let base = saveBranchBase {
            let reversed = routeViewModel.isLoadedReverse
            let qualifier = suggestedQualifier(routeViewModel.waypoints.last?.title, base: base, reversed: reversed)
            let reference = reversed ? base.reverseDirection ?? base.forwardDirection : base.forwardDirection
            if qualifier == fallbackBranchQualifier, let road = await routeViewModel.currentBranchRoad(relativeTo: reference) {
                suggestion = base.name + " via " + road
            } else {
                suggestion = base.name + " " + qualifier
            }
        } else {
            suggestion = await routeViewModel.suggestedRouteName(showsProgress: false)?.name.uppercased()
        }
        guard !Task.isCancelled, request == nameSuggestionRequest else { return }
        nameSuggestionRequest = nil
        if revision == routeViewModel.routeTaskID, let suggestion { routeNameInput = suggestion }
    }

    private func suggestedRouteName(returning: Bool = false) -> String {
        if !returning, let cityLink = routeViewModel.cachedCityLinkName { return cityLink }
        let origin = routeViewModel.waypoints.first?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = routeViewModel.waypoints.last?.title ?? automaticDestination?.title
        let cleanOrigin = origin.flatMap { $0.isEmpty || $0 == "Origin" ? nil : $0 } ?? "Origin"
        let cleanDestination = destination.flatMap { $0.isEmpty || $0 == "Destination" ? nil : $0 } ?? "Destination"
        return returning ? "\(cleanDestination) → \(cleanOrigin)" : "\(cleanOrigin) → \(cleanDestination)"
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
private enum BranchPickerScope: Hashable, Identifiable {
    case existingRoute
    case family(String)

    var id: Self { self }
}

private struct BranchRoutePicker: View {
    let title: LocalizedStringKey
    let routes: [SavedRoute]
    var selectedID: UUID?
    var base: SavedRoute?
    var onCreateBranch: ((SavedRoute) -> Void)?
    let onSelect: (SavedRoute) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var matchingRoutes: [SavedRoute] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = LibraryRouteQuery(name: text)
        return routes.filter { names.matches($0) || $0.routeNumber.localizedStandardContains(text) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let base, let onCreateBranch {
                    Button("New Branch", systemImage: "plus") { onCreateBranch(base) }
                }
                let results = matchingRoutes
                if results.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
                ForEach(results) { route in
                    Button {
                        onSelect(route)
                    } label: {
                        HStack(spacing: 10) {
                            RouteNumberChip(number: route.routeNumber, color: route.color)
                                .layoutPriority(1)
                            Text(route.name).font(.headline.bold())
                            Spacer(minLength: 0)
                            if route.id == selectedID {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(route.id == selectedID ? .isSelected : [])
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Route number or name")
            .autocorrectionDisabled()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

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

private enum RouteCreationMode: Hashable {
    case manual
    case automatic
    case savedRoute
}

#Preview {
    WaypointMapView(navigation: AppNavigation(), locationManager: LocationManager())
}
