import XCTest
@testable import NavigationCore

final class StreetNameNormalizerTests: XCTestCase {
    func testStreetGenericsAndDirectionsPreserveDistinctiveNames() {
        let cases = [
            ("Jim Mortson Dr", "Jim Mortson Drive", "Promenade Jim Mortson"),
            ("St. Laurent Blvd / Montreal Rd", "St. Laurent Boulevard / Montreal Road", "Boulevard St. Laurent / Chemin Montreal"),
            ("Dr. Penfield Ave", "Dr. Penfield Avenue", "Avenue Dr. Penfield"),
            ("Avenue Road", "Avenue Road", "Chemin Avenue"),
            ("North Road", "North Road", "Chemin North"),
            ("Main St. NE (NB)", "Main Street Northeast", "Rue Main Nord-Est"),
            ("Bank St @ Laurier Ave W", "Bank Street / Laurier Avenue West", "Rue Bank / Avenue Laurier Ouest"),
            ("Rue Principale / Ch. d'Aylmer", "Principale Street / d'Aylmer Road", "Rue Principale / Chemin d'Aylmer"),
            ("Rue de l'Église", "de l'Église Street", "Rue de l'Église"),
            ("Rue du Nord", "du Nord Street", "Rue du Nord"),
            ("Hwy 417", "Highway 417", "Autoroute 417"),
            ("Autoroute 50", "Highway 50", "Autoroute 50")
        ]
        for (source, english, french) in cases {
            for (language, expected) in [("en", english), ("fr", french)] {
                func spoken(_ value: String) -> String {
                    StreetNameNormalizer.spokenName(LocalizedText(), original: value, language: language)
                        .map(\.text).joined(separator: " / ")
                }
                XCTAssertEqual(spoken(source), expected, source)
                XCTAssertEqual(spoken(expected), expected, source)
            }
        }
        XCTAssertEqual(StreetNameNormalizer.displayName(LocalizedText(), original: "Jim Mortson Dr", language: "fr"),
                       "prom Jim Mortson")
    }

    func testAuthoritativeNamesAndUntranslatedNamesKeepTheirOwnLanguage() {
        let names = LocalizedText(["default": "Jim Mortson Dr", "fr": "Rue des Érables"])
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr"), "Rue des Érables")
        let untranslated = StreetNameNormalizer.spokenName(names, language: "yue")
        XCTAssertEqual(untranslated.first?.text, "Jim Mortson Drive")
        XCTAssertEqual(untranslated.first?.language, "en")
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(["default": "Rue Principale"]), language: "yue").first?.language, "fr")
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(["default": "Stone House"]), language: "fr").first?.language, "en")
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(["default": "Main St"]), language: "fr", translates: false).first?.text,
                       "Main Street")
        for name in ["St. John's", "3e Avenue", "Montée Saint-Rémi", "QC-138", "ON-401", "The Centre at West Point"] {
            XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: name, language: "en"), name)
            XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: name, language: "en").first?.text, name)
        }
        let landmark = LocalizedText(StreetNameNormalizer.markingNonStreet(["default": "Market Square"]))
        XCTAssertEqual(StreetNameNormalizer.displayName(landmark, language: "fr"), "Market Square")
    }

    func testStructuredIntersectionKeepsEachLanguageProvidedByItsSource() throws {
        let bank = try XCTUnwrap(MultilingualStopName(names: ["default": "Bank St", "fr": "Rue de la Banque"]))
        let laurier = try XCTUnwrap(MultilingualStopName(names: ["default": "Laurier Ave W"]))
        let label = try XCTUnwrap(MultilingualStopName.combining([bank, laurier], separator: " & ", streetIntersection: true))
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(label.names), language: "fr"), "Rue de la Banque / av Laurier O")
    }
}
