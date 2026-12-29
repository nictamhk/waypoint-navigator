import XCTest
@testable import NavigationCore

final class StreetNameNormalizerTests: XCTestCase {
    func testDirectionAbbreviationsInAnnouncementNames() {
        let cases = [
            ("en", "E / NW / S.W. / N / NE / S / SE / W", "East / Northwest / Southwest / North / Northeast / South / Southeast / West"),
            ("fr", "E / NO / S.O. / N / NE / S / SE / O", "Est / Nord-Ouest / Sud-Ouest / Nord / Nord-Est / Sud / Sud-Est / Ouest"),
            ("en", "E Main St / John E. Smith / NW42", "East Main St / John E. Smith / NW42"),
            ("fr", "Gatineau NO / Jean E. Tremblay / NO42", "Gatineau Nord-Ouest / Jean E. Tremblay / NO42")
        ]
        for (language, name, expected) in cases {
            XCTAssertEqual(StreetNameNormalizer.expandingDirections(in: name, language: language), expected)
        }
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: "E", language: "fr"),
                       [.init(text: "Est", language: "fr")])
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init("Riverside NW", language: "en"), language: "en"),
                       [.init(text: "Riverside Northwest", language: "en")])
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: "Gatineau NO", language: "fr"),
                       [.init(text: "Gatineau Nord-Ouest", language: "fr")])
        XCTAssertEqual(StreetNameNormalizer.pronunciation("Gatineau NO", language: "fr"),
                       .init(text: "Gatineau Nord-Ouest", language: "fr"))
    }

    func testStreetGenericsAndDirectionsPreserveDistinctiveNames() {
        let cases = [
            ("Jim Mortson Dr", "Jim Mortson Drive", "Promenade Jim Mortson"),
            ("St. Laurent Blvd / Montreal Rd", "St. Laurent Boulevard / Montreal Road", "Boulevard Saint Laurent / Chemin Montreal"),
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

    func testEnglishCivicAddressUsesFrenchAddressOrder() {
        let source = "3505 Steeles Avenue East"
        let names = LocalizedText(["en": source, "default": source])
        let french = "3505, avenue Steeles Est"
        XCTAssertEqual(StreetNameNormalizer.streetLanguage(of: source), "en")
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr"), french)
        XCTAssertEqual(StreetNameNormalizer.spokenName(names, language: "fr"), [.init(text: french, language: "fr")])
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "en"), source)
        XCTAssertEqual(StreetNameNormalizer.displayName(names, language: "fr", translates: false), source)
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: "3505, Steeles Avenue East", language: "fr"), french)
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: "21 Main St. NW", language: "fr"), "21, rue Main NO")
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: "1st Avenue", language: "fr"), "Avenue 1st")
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(["en": source, "fr": "Adresse officielle"]), language: "fr"),
                       "Adresse officielle")
    }

    func testStructuredIntersectionKeepsEachLanguageProvidedByItsSource() throws {
        let bank = try XCTUnwrap(MultilingualStopName(names: ["default": "Bank St", "fr": "Rue de la Banque"]))
        let laurier = try XCTUnwrap(MultilingualStopName(names: ["default": "Laurier Ave W"]))
        let label = try XCTUnwrap(MultilingualStopName.combining([bank, laurier], separator: " & ", streetIntersection: true))
        XCTAssertEqual(StreetNameNormalizer.displayName(.init(label.names), language: "fr"), "Rue de la Banque / av Laurier O")
    }

    func testSaintExpandsInFrenchSpeechWhileKeepingDisplayAbbreviations() {
        for (source, expected) in [("St-Laurent", "Saint-Laurent"), ("St. Laurent", "Saint Laurent"),
                                   ("Rue St‑Louis", "Rue Saint‑Louis")] {
            XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: source, language: "fr"), source)
            XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: source, language: "fr", translates: false),
                           [.init(text: expected, language: "fr")])
        }
        let englishName = LocalizedText(["en": "St. John's"])
        XCTAssertEqual(StreetNameNormalizer.spokenName(englishName, language: "fr"), [.init(text: "St. John's", language: "en")])
        XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: "Main St.", language: "fr").first?.text, "Rue Main")
    }

    func testHyphenatedSaintNamesStayFrenchInOtherLanguages() {
        for (source, expected) in [("St-Laurent", "Saint-Laurent"), ("Saint-Laurent", "Saint-Laurent"),
                                   ("Rue St‑Louis", "Rue Saint‑Louis")] {
            let speech = StreetNameNormalizer.SpeechName(text: expected, language: "fr")
            XCTAssertEqual(StreetNameNormalizer.displayName(.init(), original: source, language: "en"), source)
            for language in ["en", "fr", "yue"] {
                XCTAssertEqual(StreetNameNormalizer.spokenName(.init(), original: source, language: language) { _, _ in true },
                               [speech])
            }
            XCTAssertEqual(StreetNameNormalizer.pronunciation(source, language: "en"), speech)
        }
        let name = LocalizedText(["en": "Saint-Laurent & Bank St"])
        XCTAssertEqual(StreetNameNormalizer.spokenName(name, language: "en"),
                       [.init(text: "Saint-Laurent", language: "fr"), .init(text: "Bank Street", language: "en")])
    }

    func testDictionaryChecksTheOtherLanguageBeforeTheRegionalDefault() {
        func language(for name: String, inQuebec: Bool, dictionaryLanguage: String? = nil) -> String? {
            StreetNameNormalizer.spokenName(.init(), original: name, language: "yue", inQuebec: inQuebec) {
                _, language in language == dictionaryLanguage
            }.first?.language
        }
        XCTAssertEqual(language(for: "Stone House", inQuebec: true, dictionaryLanguage: "en"), "en")
        XCTAssertEqual(language(for: "Stone House", inQuebec: true, dictionaryLanguage: "fr"), "fr")
        XCTAssertEqual(language(for: "Maison Blanche", inQuebec: false, dictionaryLanguage: "fr"), "fr")
        XCTAssertEqual(language(for: "Maison Blanche", inQuebec: false, dictionaryLanguage: "en"), "en")
        XCTAssertEqual(language(for: "Érables", inQuebec: true, dictionaryLanguage: "en"), "fr")
        XCTAssertEqual(language(for: "石屋", inQuebec: false, dictionaryLanguage: "fr"), "yue")
        XCTAssertEqual(language(for: "Main St", inQuebec: true), "en")
        for (inQuebec, expected) in [(true, "fr"), (false, "en")] {
            let shared = StreetNameNormalizer.spokenName(.init(), original: "Central", language: "yue", inQuebec: inQuebec) {
                _, _ in true
            }
            XCTAssertEqual(shared.first?.language, expected)
        }
    }

    func testNamesInBothDictionariesUseTheAnnouncementLanguage() {
        for inQuebec in [true, false] {
            for language in ["en", "fr"] {
                let shared = StreetNameNormalizer.spokenName(.init(), original: "Lisa", language: language,
                                                            inQuebec: inQuebec) { _, _ in true }
                XCTAssertEqual(shared, [.init(text: "Lisa", language: language)])
            }
        }
        let englishOnly = StreetNameNormalizer.spokenName(.init(), original: "Lisa", language: "fr", inQuebec: true) {
            _, language in language == "en"
        }
        XCTAssertEqual(englishOnly, [.init(text: "Lisa", language: "en")])
    }
}
