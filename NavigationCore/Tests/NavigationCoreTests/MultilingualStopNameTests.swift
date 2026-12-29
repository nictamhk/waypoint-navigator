import XCTest
@testable import NavigationCore

final class MultilingualStopNameTests: XCTestCase {
    func testStopNameDropsDirectionalQualifiersFromEachLanguage() throws {
        let label = try XCTUnwrap(StopNaming.label(names: [
            "en": "Bank NORTHBOUND at Queen",
            "fr": "rue Bank @ rue Queen [Westbound]"
        ], defaultTitle: "Bank (Eastbound) / Queen South-bound"))

        XCTAssertEqual(label.title, "Bank / Queen")
        XCTAssertEqual(label.names["en"], "Bank at Queen")
        XCTAssertEqual(label.names["fr"], "rue Bank @ rue Queen")
        XCTAssertEqual(StopNaming.withoutTravelDirection("Northbound / Bank / Eastbound / Queen"), "Bank / Queen")
        XCTAssertEqual(StopNaming.withoutTravelDirection("Northbounder at Main"), "Northbounder at Main")
        XCTAssertNil(StopNaming.withoutTravelDirection("(southbound)"))
    }

    func testStopAnnouncementComponentsRecognizeEachIntersectionSeparator() {
        for name in ["Bank/Queen", "Bank at Queen", "Bank AT Queen", "Bank @ Queen", "Bank@Queen"] {
            XCTAssertEqual(StopNaming.announcementComponents(for: name), ["Bank", "Queen"])
        }
        XCTAssertEqual(StopNaming.announcementComponents(for: "The Station at-grade"), ["The Station at-grade"])
        XCTAssertEqual(StopNaming.announcementComponents(for: "Bank / @ Queen"), ["Bank", "Queen"])
    }

    func testFrenchOnlyOSMFeatureIsEligible() throws {
        let names = OSMFeatureProvider.localizedNames([
            "name:fr": "Musée", "name:etymology": "ignored"
        ])
        XCTAssertEqual(names["default"], "Musée")
        XCTAssertEqual(names["fr"], "Musée")
        XCTAssertNil(names["en"])
        XCTAssertNil(names["etymology"])
    }

    func testDefaultNameDoesNotInventTranslations() throws {
        let name = try XCTUnwrap(MultilingualStopName(names: ["default": "Bank Street"]))
        XCTAssertNil(name.names["fr"])
        XCTAssertEqual(name.name(for: "fr-CA"), "Bank Street")
    }

    func testLocalizedIntersectionAndRoadsideQualifier() throws {
        let first = try XCTUnwrap(MultilingualStopName(names: [
            "en": "Main Street", "fr": "rue Main"
        ]))
        let second = try XCTUnwrap(MultilingualStopName(names: ["default": "Bank"]))
        let intersection = try XCTUnwrap(MultilingualStopName.combining([first, second], separator: " & "))
        XCTAssertEqual(intersection.names["en"], "Main Street & Bank")
        XCTAssertEqual(intersection.names["fr"], "rue Main & Bank")

        let rest = try XCTUnwrap(MultilingualStopName(names: [
            "en": "Rest Area", "fr": "Aire de repos"
        ]))
        let qualified = try XCTUnwrap(MultilingualStopName.combining([rest, second], separator: ", "))
        XCTAssertEqual(qualified.names["fr"], "Aire de repos, Bank")
    }

    func testUniqueSuffixPreservesLanguages() throws {
        let name = try XCTUnwrap(MultilingualStopName(names: ["en": "Exit 42", "fr": "Sortie 42"]))
        let unique = name.appending(" (km 2.0)")
        XCTAssertEqual(unique.title, "Exit 42 (km 2.0)")
        XCTAssertEqual(unique.names["fr"], "Sortie 42 (km 2.0)")
    }

    func testSelectedTitleAndExplicitLanguageVariants() throws {
        let name = try XCTUnwrap(MultilingualStopName(
            names: ["EN": "  National Gallery  ", "fr": "Musée des beaux-arts"],
            defaultTitle: "Musée des beaux-arts"
        ))
        XCTAssertEqual(name.title, "Musée des beaux-arts")
        XCTAssertEqual(name.name(for: "en-CA"), "National Gallery")
        XCTAssertEqual(name.name(for: "fr-CA"), "Musée des beaux-arts")
    }
}
