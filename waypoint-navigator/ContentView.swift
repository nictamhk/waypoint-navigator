//
//  ContentView.swift
//  waypoint-navigator
//
//  Created by 譚德朗 on 21/11/2026.
//

import SwiftUI

struct ContentView: View {
    @State private var navigation = AppNavigation()
    @State private var locationManager = LocationManager()

    var body: some View {
        TabView(selection: $navigation.tab) {
            Tab("Home", systemImage: "house", value: MainTab.home) {
                NetworkHomeView(navigation: navigation, locationManager: locationManager)
            }
            Tab("Planner", systemImage: "point.topleft.down.to.point.bottomright.curvepath", value: MainTab.planner) {
                WaypointMapView(navigation: navigation, locationManager: locationManager)
            }
            Tab("Library", systemImage: "books.vertical", value: MainTab.library) {
                RouteLibraryView(navigation: navigation, locationManager: locationManager)
            }
            Tab("Settings", systemImage: "gearshape", value: MainTab.settings) {
                SettingsView()
            }
        }
        .tabBarMinimizeBehavior(.never)
        .task {
            locationManager.start()
            navigation.reloadRoutes()
        }
        .modifier(OSMCacheOnOpen(locationManager: locationManager))
        .sheet(item: $navigation.tripHistoryRequest) { request in
            TripHistoryView(navigation: navigation, request: request)
        }
        .fullScreenCover(isPresented: $navigation.showsDrive, onDismiss: navigation.driveViewDismissed) {
            if let drive = navigation.activeDrive {
                DriverView(snapshot: drive.snapshot, session: drive.session, routeNumber: drive.identity.number,
                           routeName: drive.identity.name, routeColor: drive.identity.color.swiftUIColor,
                           onHome: navigation.showHomeDuringDrive, onEnd: navigation.endDrive)
            }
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
