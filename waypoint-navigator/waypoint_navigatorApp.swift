//
//  waypoint_navigatorApp.swift
//  waypoint-navigator
//
//  Created by 譚德朗 on 21/11/2026.
//

import SwiftUI

@main
struct waypoint_navigatorApp: App {
    init() { LiveActivityManager.shared.reconcile() }

    var body: some Scene {
        WindowGroup { StartupWindow() }
    }
}

private struct StartupWindow: View {
    @State private var startup = AppStartup()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let presentation = startup.presentation {
                ContentView(navigation: presentation.navigation, existingUse: presentation.existingUse)
            } else if startup.showsSplash {
                StartupSplash(stage: startup.stage, isReady: startup.isReady)
                    .onAppear { startup.splashDidAppear(reduceMotion: reduceMotion) }
            } else {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
        .task { startup.start() }
    }
}
