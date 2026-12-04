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
        WindowGroup {
            ContentView()
        }
    }
}
