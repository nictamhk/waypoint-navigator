//
//  ContentView.swift
//  waypoint-navigator
//
//  Created by 譚德朗 on 21/11/2026.
//

import NavigationCore
import SwiftUI

struct ContentView: View {
    @State private var navigation = AppNavigation()
    @State private var locationManager = LocationManager()

    var body: some View {
        TabView(selection: $navigation.tab) {
            Tab("Home", systemImage: "house", value: MainTab.home) {
                NetworkHomeView(navigation: navigation, locationManager: locationManager)
                    .routeGenerationFooter(navigation)
            }
            Tab("Planner", systemImage: "point.topleft.down.to.point.bottomright.curvepath", value: MainTab.planner) {
                WaypointMapView(navigation: navigation, locationManager: locationManager)
                    .routeGenerationFooter(navigation)
            }
            Tab("Library", systemImage: "books.vertical", value: MainTab.library) {
                RouteLibraryView(navigation: navigation, locationManager: locationManager)
                    .routeGenerationFooter(navigation)
            }
            Tab("Journal", systemImage: "book.closed", value: MainTab.journal) {
                TripHistoryView(navigation: navigation, request: navigation.tripHistoryRequest)
                    .id(navigation.tripHistoryRequest?.id)
                    .routeGenerationFooter(navigation)
            }
            Tab("Settings", systemImage: "gearshape", value: MainTab.settings) {
                SettingsView()
                    .routeGenerationFooter(navigation)
            }
        }
        .tabBarMinimizeBehavior(.never)
        .task {
            locationManager.start()
            navigation.reloadRoutes()
        }
        .modifier(OSMCacheOnOpen(locationManager: locationManager))
        .onChange(of: navigation.activeDrive?.session.state) { _, state in
            if state == .arrived || state == .finished { navigation.offerToSaveSpecialDrive() }
        }
        .fullScreenCover(isPresented: $navigation.showsDrive, onDismiss: navigation.driveViewDismissed) {
            if let drive = navigation.activeDrive {
                DriverView(snapshot: drive.snapshot, session: drive.session, routeNumber: drive.identity.number,
                           routeName: drive.identity.name, routeColor: drive.identity.color.swiftUIColor,
                           navigation: navigation, onHome: navigation.showHomeDuringDrive, onEnd: navigation.endDrive)
                    .modifier(SpecialRouteSavePrompt(navigation: navigation, onDriveScreen: true))
            }
        }
        .modifier(SpecialRouteSavePrompt(navigation: navigation, onDriveScreen: false))
        .fullScreenCover(item: Binding(
            get: { navigation.specialSaveRequest },
            set: { request in
                if request == nil, let current = navigation.specialSaveRequest {
                    navigation.consumeSpecialSaveRequest(current)
                }
            }
        )) { request in
            WaypointMapView(navigation: navigation, locationManager: locationManager, specialSaveRequest: request)
        }
        .alert("Route Can't Start", isPresented: Binding(
            get: { navigation.driveError != nil },
            set: { if !$0 { navigation.driveError = nil } }
        )) {
            Button("OK", role: .cancel) { navigation.driveError = nil }
        } message: {
            Text(navigation.driveError ?? "")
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
            Button("Keep Temporary", role: .cancel) { navigation.respondToSpecialSaveOffer(request, save: false) }
        } message: { request in
            Text("Save \(request.number) to the Route Library and use its permanent number and name in the Trip Journal.")
        }
    }
}

struct RouteGenerationBanner: View {
    let navigation: AppNavigation
    var canOpenRoute = true
    var beforeOpeningRoute: () -> Void = {}

    var body: some View {
        if let status = navigation.routeGenerationStatus {
            VStack(alignment: .leading, spacing: 4) {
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
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, ignoresSafeAreaEdges: [])
            .overlay(alignment: .top) { Divider() }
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

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.largeTitle.bold())
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

#Preview {
    ContentView()
}
