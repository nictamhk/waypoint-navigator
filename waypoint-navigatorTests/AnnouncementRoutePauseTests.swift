import Foundation
import NavigationCore
import Testing
@testable import waypoint_navigator

@MainActor
struct AnnouncementRoutePauseTests {
    @Test func welcomeAndTerminusPauseBetweenSpokenRouteNumberAndName() {
        let origin = Waypoint(coordinate: .init(latitude: 45, longitude: -75),
                              name: LocalizedText(), source: .origin)
        let snapshot = RouteSnapshot(plannedDeparture: .now, waypoints: [origin], legs: [],
                                     geometry: RouteGeometry(vertices: [origin.coordinate], legEndVertexIndices: []),
                                     stops: [], warnings: [])
        var content = AnnouncementContent(voices: ["en-CA", "fr-CA"], number: "42", routeName: "Central",
                                          spokenRouteNames: LocalizedText(["fr": "Centre"]), templates: [
            AnnouncementMessage.welcome.textKey("en"): "Welcome to route {route}.",
            AnnouncementMessage.welcome.textKey("fr"): "Bienvenue sur la ligne {route}.",
            AnnouncementMessage.terminus.textKey("en"): "Thank you for taking route {route}.",
            AnnouncementMessage.terminus.textKey("fr"): "Merci d’avoir pris la ligne {route}."
        ])

        for kind in [AnnouncementKind.welcome, .terminus] {
            let parts = content.parts(for: [kind], snapshot: snapshot, stop: nil)
            #expect(parts.map(\.voice) == ["en-CA", "en-CA", "fr-CA", "fr-CA"])
            #expect(parts.map(\.pauseBefore) == [0, 0.2, 0, 0.2])
            #expect(parts.filter { $0.pauseBefore == 0.2 }.map(\.text) == ["Central.", "Centre."])
            #expect(parts.filter { $0.pauseBefore == 0 }.allSatisfy { $0.text.hasSuffix("42") })
        }

        content.spokenRouteNames = LocalizedText()
        for name in ["", "Start → End"] {
            content.routeName = name
            let parts = content.parts(for: [.welcome, .terminus], snapshot: snapshot, stop: nil)
            #expect(parts.count == 4)
            #expect(parts.allSatisfy { $0.pauseBefore == 0 && $0.text.hasSuffix("42.") })
        }
    }
}
