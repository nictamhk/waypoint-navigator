//
//  ContentView.swift
//  waypoint-navigator
//
//  Created by 譚德朗 on 21/11/2026.
//

import MapKit
import NavigationCore
import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var navigation: AppNavigation
    @State private var locationManager = LocationManager()
    @State private var showsOnboarding = false
    @State private var readyForOnboarding = false
    private var onboarding = OnboardingProgress()
    private let existingUse: Bool?

    init(navigation: AppNavigation, existingUse: Bool?) {
        _navigation = State(initialValue: navigation)
        self.existingUse = existingUse
    }

    private var drivePreventsOnboarding: Bool {
        navigation.isPreparingDrive || navigation.isDriveCoverOpen
            || navigation.activeDrive?.session.isDriving == true || navigation.interruptedDrive != nil
    }

    var body: some View {
        mainContent
            .fullScreenCover(isPresented: $showsOnboarding) {
                StopOnboardingView(locationManager: locationManager, onboarding: onboarding) {
                    showsOnboarding = false
                }
            }
            .onChange(of: navigation.activeDrive?.session.state) { _, state in
                handleDriveStateChange(state)
            }
            .fullScreenCover(isPresented: $navigation.showsDrive, onDismiss: navigation.driveViewDismissed) {
                driveCover
            }
            .modifier(SpecialRouteSavePrompt(navigation: navigation, onDriveScreen: false))
            .fullScreenCover(item: specialSaveBinding) { request in
                WaypointMapView(navigation: navigation, locationManager: locationManager, specialSaveRequest: request)
            }
            .alert("Route Can't Start", isPresented: driveErrorBinding) {
                Button("OK", role: .cancel) { navigation.driveError = nil }
            } message: {
                Text(navigation.driveError ?? "")
            }
    }

    private var tabs: some View {
        TabView(selection: Binding(get: { navigation.tab }, set: { tab in
            if tab == .library {
                navigation.openRouteLibrary()
            } else {
                navigation.selectTab(tab)
            }
        })) {
            Tab("Home", systemImage: "house", value: MainTab.home) {
                NetworkHomeView(navigation: navigation, locationManager: locationManager)
                    .routeGenerationFooter(navigation)
            }
            Tab("Library", systemImage: "books.vertical", value: MainTab.library) {
                Group {
                    switch navigation.librarySection {
                    case .routes:
                        RouteLibraryView(navigation: navigation, locationManager: locationManager)
                    case .stops:
                        StopLibraryView(navigation: navigation, locationManager: locationManager)
                    }
                }
                .routeGenerationFooter(navigation)
            }
            .contextMenu {
                Button("Route Library", systemImage: "books.vertical", action: navigation.openRouteSearch)
                Button("Stop Library", systemImage: "bus", action: navigation.openStopLibrary)
            }
            Tab("Planner", systemImage: "point.topleft.down.to.point.bottomright.curvepath", value: MainTab.planner) {
                WaypointMapView(navigation: navigation, locationManager: locationManager)
                    .routeGenerationFooter(navigation)
            }
            .contextMenu {
                Button("Manual", systemImage: "hand.draw") { navigation.openPlanner(mode: .manual) }
                Button("Automatic", systemImage: "wand.and.rays") { navigation.openPlanner(mode: .automatic) }
            }
            Tab("Journal", systemImage: "book.closed", value: MainTab.journal) {
                TripHistoryView(navigation: navigation, request: navigation.tripHistoryRequest)
                    .id(navigation.tripHistoryRequest?.id)
                    .routeGenerationFooter(navigation)
            }
            Tab("Settings", systemImage: "gearshape", value: MainTab.settings) {
                SettingsView(isSelected: navigation.tab == .settings, canRevisitOnboarding: !drivePreventsOnboarding) {
                    showsOnboarding = true
                }
                .routeGenerationFooter(navigation)
            }
        }
        .tabBarMinimizeBehavior(.never)
    }

    private var mainContent: some View {
        tabs
            .accessibilityHidden(navigation.isPreparingDrive)
            .overlay {
                if navigation.isPreparingDrive {
                    DrivePreparationPopup()
                }
            }
            .task {
                locationManager.start()
                readyForOnboarding = true
                presentOnboardingIfNeeded()
                navigation.resumeRoadTripRefinement()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    locationManager.start()
                    navigation.reloadInterruptedDrive()
                }
                if phase == .background { navigation.activeDrive?.session.saveResumeCheckpoint() }
            }
            .onChange(of: drivePreventsOnboarding) { _, _ in presentOnboardingIfNeeded() }
            .task(id: navigation.interruptedDrive?.expiresAt) {
                guard let expiry = navigation.interruptedDrive?.expiresAt else { return }
                do {
                    try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                    navigation.reloadInterruptedDrive()
                } catch {
                    return
                }
            }
            .modifier(OSMCacheOnOpen(locationManager: locationManager))
    }

    @ViewBuilder private var driveCover: some View {
        if let tripID = navigation.postDriveTripID {
            NavigationStack {
                TripHistoryDetailView(navigation: navigation, id: tripID, onDeletion: {},
                                      onClose: navigation.closePostDriveSummary)
            }
            .interactiveDismissDisabled()
        } else if let drive = navigation.activeDrive {
            DriverView(snapshot: drive.snapshot, session: drive.session, routeNumber: drive.identity.number,
                       routeName: drive.identity.name, routeColor: drive.identity.color.swiftUIColor,
                       navigation: navigation, locationManager: locationManager,
                       onHome: navigation.showHomeDuringDrive, onEnd: navigation.endDrive)
                .routeGenerationFooter(navigation, canOpenRoute: false)
                .modifier(SpecialRouteSavePrompt(navigation: navigation, onDriveScreen: true))
        }
    }

    private var specialSaveBinding: Binding<SpecialRouteSaveRequest?> {
        Binding(
            get: { navigation.specialSaveRequest },
            set: { request in
                if request == nil, let current = navigation.specialSaveRequest {
                    navigation.consumeSpecialSaveRequest(current)
                }
            }
        )
    }

    private var driveErrorBinding: Binding<Bool> {
        Binding(
            get: { navigation.driveError != nil },
            set: { if !$0 { navigation.driveError = nil } }
        )
    }

    private func handleDriveStateChange(_ state: DriveSessionModel.State?) {
        if state == .arrived || state == .finished { navigation.offerToSaveSpecialDrive() }
    }

    private func presentOnboardingIfNeeded() {
        guard readyForOnboarding, !showsOnboarding, !onboarding.hasCompleted, !drivePreventsOnboarding else { return }
        guard let existingUse else { return }
        let existingUser = !onboarding.hasStarted && existingUse
        if onboarding.shouldPresent(existingUser: existingUser, driveInProgress: drivePreventsOnboarding) {
            onboarding.begin()
            showsOnboarding = true
        } else if existingUser {
            onboarding.finish()
        }
    }

}

private struct DrivePreparationPopup: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .accessibilityHidden(true)

            VStack(spacing: 18) {
                ProgressView()
                    .controlSize(.extraLarge)
                    .accessibilityHidden(true)
                Text("Preparing drive…")
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 30)
            .frame(maxWidth: 300)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
            .shadow(color: .black.opacity(0.2), radius: 18, y: 8)
            .padding(.horizontal, 24)
        }
    }
}

private struct SpecialRouteSavePrompt: ViewModifier {
    let navigation: AppNavigation
    let onDriveScreen: Bool

    func body(content: Content) -> some View {
        content.alert("Save route permanently?", isPresented: Binding(
            get: {
                let canPresent = onDriveScreen ? navigation.showsDrive : !navigation.isDriveCoverOpen
                return canPresent && navigation.specialSaveOffer != nil
            },
            set: { _ in }
        ), presenting: navigation.specialSaveOffer) { request in
            Button("Save Route") { navigation.respondToSpecialSaveOffer(request, save: true) }
            Button("Discard Route", role: .cancel) { navigation.respondToSpecialSaveOffer(request, save: false) }
        } message: { request in
            Text("Save \(request.number) to the Route Library and use its permanent number and name in the Trip Journal.")
        }
    }
}

struct RouteGenerationBanner: View {
    let navigation: AppNavigation
    var canOpenRoute = true
    var beforeOpeningRoute: () -> Void = {}
    @State private var refinementReview: GeneratedRouteRequest?
    @State private var refinementToAdopt: RouteViewModel?

    var body: some View {
        if navigation.routeGenerationStatus != nil || navigation.roadTripRefinementStatus != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let status = navigation.routeGenerationStatus {
                    switch status {
                    case .building(let worker):
                        HStack(spacing: 8) {
                            progress(worker)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Cancel", action: navigation.clearRouteGeneration)
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Cancel route generation")
                        }
                    case .ready(let route, let message):
                        notice(message, icon: "checkmark.circle.fill")
                        Button("Open Route Editor", systemImage: "map") {
                            beforeOpeningRoute()
                            navigation.openGeneratedRoute(route)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canOpenRoute || navigation.isPreparingDrive)
                    case .failed(let message):
                        notice(message, icon: "exclamationmark.circle")
                    }
                }
                if let status = navigation.roadTripRefinementStatus {
                    if navigation.routeGenerationStatus != nil { Divider() }
                    refinementStatus(status)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, ignoresSafeAreaEdges: [])
            .overlay(alignment: .top) { Divider() }
            .sheet(item: $refinementReview, onDismiss: adoptReviewedRefinement) { request in
                RoadTripRefinementReview(route: request.route,
                                         canAdopt: canOpenRoute && !navigation.isPreparingDrive && !navigation.isGeneratingRoute) {
                    refinementToAdopt = request.route
                    refinementReview = nil
                }
            }
        }
    }

    private func adoptReviewedRefinement() {
        guard let route = refinementToAdopt else { return }
        refinementToAdopt = nil
        beforeOpeningRoute()
        navigation.adoptRoadTripRefinement(route)
    }

    @ViewBuilder private func refinementStatus(_ status: RouteGenerationStatus) -> some View {
        switch status {
        case .building(let worker):
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenStreetMap refinement").font(.caption.weight(.semibold))
                    progress(worker)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel OSM") { navigation.discardRoadTripRefinement() }
                    .buttonStyle(.bordered)
            }
        case .ready(let route, let message):
            Label(message, systemImage: "checkmark.circle.fill").font(.subheadline.weight(.medium))
            HStack {
                Button("Review refined route", systemImage: "map") {
                    refinementReview = GeneratedRouteRequest(route: route)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canOpenRoute)
                Button("Discard") { navigation.discardRoadTripRefinement() }.buttonStyle(.bordered)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle").font(.subheadline.weight(.medium))
            HStack {
                if navigation.canRetryRoadTripRefinement {
                    Button("Retry OSM", action: navigation.retryRoadTripRefinement).buttonStyle(.bordered)
                }
                Button("Dismiss") { navigation.discardRoadTripRefinement() }.buttonStyle(.bordered)
            }
        }
    }

    private func notice(_ message: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Label(message, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss route update", systemImage: "xmark", action: navigation.clearRouteGeneration)
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
        }
    }

    private func progress(_ worker: RouteViewModel) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let status = progressText(for: worker)
            HStack(spacing: 8) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.message).font(.subheadline.weight(.medium))
                    if let time = status.time {
                        Text(time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func progressText(for worker: RouteViewModel) -> (message: String, time: String?) {
        switch worker.osmRouteProgress {
        case .some(.outsideCache):
            return ("Part of this route is outside cached areas. Generating stops may take some time.", nil)
        case .some(.retrying(until: let deadline)):
            return ("OpenStreetMap is temporarily unavailable. Retrying automatically…", retryText(until: deadline))
        case nil:
            if let seconds = worker.etaRetrySecondsRemaining {
                return ("Apple Maps is temporarily busy.", "Retrying in \(seconds.formatted()) s")
            }
            if worker.isCalculating {
                let seconds = worker.generationEstimate.flatMap { secondsRemaining(until: $0) }
                let remaining = seconds.map { seconds in
                    let rounded = ((seconds + 4) / 5) * 5
                    let duration = Duration.seconds(rounded).formatted(.units(allowed: [.minutes, .seconds],
                                                                               width: .abbreviated))
                    return "About \(duration) remaining"
                }
                return ("Calculating travel times for the detailed route…", remaining)
            }
            return (worker.saveMessage ?? "Generating route…", nil)
        }
    }

    private func retryText(until deadline: ContinuousClock.Instant) -> String? {
        secondsRemaining(until: deadline).map { "Retrying in \($0.formatted()) s" }
    }

    private func secondsRemaining(until deadline: ContinuousClock.Instant) -> Int? {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return nil }
        let parts = remaining.components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }
}

private struct RoadTripRefinementReview: View {
    let route: RouteViewModel
    let canAdopt: Bool
    let adopt: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsAdoption = false

    var body: some View {
        NavigationStack {
            List {
                Map(interactionModes: [.pan, .zoom]) {
                    ForEach(route.legs) { leg in
                        MapPolyline(leg.polyline).stroke(.blue, lineWidth: 4)
                    }
                    ForEach(route.waypoints) { waypoint in
                        Marker(waypoint.title ?? "Stop", coordinate: waypoint.coordinate)
                    }
                }
                .frame(height: 240)
                let distance = Measurement(value: route.totalDistance / 1_000, unit: UnitLength.kilometers)
                let duration = Duration.seconds(route.totalTravelTime)
                Label(distance.formatted(.measurement(width: .abbreviated, usage: .asProvided)), systemImage: "ruler")
                Label(duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)), systemImage: "clock")
                Section("Waypoints") {
                    ForEach(Array(route.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        LabeledContent("\(index + 1)", value: waypoint.title ?? "Stop")
                    }
                }
            }
            .navigationTitle("Refined Road Trip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Route") { confirmsAdoption = true }.disabled(!canAdopt)
                }
            }
            .confirmationDialog("Use the OpenStreetMap route?", isPresented: $confirmsAdoption, titleVisibility: .visible) {
                Button("Replace Planner Draft", action: adopt)
            } message: {
                Text("The refined route will open in the Route Editor. Saved routes and any drive already in progress are kept.")
            }
        }
    }
}

extension View {
    func routeGenerationFooter(_ navigation: AppNavigation, canOpenRoute: Bool = true,
                               beforeOpeningRoute: @escaping () -> Void = {}) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            RouteGenerationBanner(navigation: navigation, canOpenRoute: canOpenRoute,
                                  beforeOpeningRoute: beforeOpeningRoute)
        }
    }
}

struct AppPageTitle: View {
    let title: LocalizedStringKey
    let minimumScaleFactor: CGFloat

    init(_ title: LocalizedStringKey, minimumScaleFactor: CGFloat = 0.75) {
        self.title = title
        self.minimumScaleFactor = minimumScaleFactor
    }

    var body: some View {
        Text(title)
            .font(.largeTitle.bold())
            .minimumScaleFactor(minimumScaleFactor)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

#Preview {
    ContentView(navigation: AppNavigation(), existingUse: true)
}
