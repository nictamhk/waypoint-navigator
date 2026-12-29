import Testing
@testable import NavigationCore

struct RouteNamerTests {
    @Test func formatsCityLinksAndRequiresBothMunicipalities() {
        let name = RouteNamer.cityLink(originCity: " Ottawa ", destinationCity: "Toronto")
        #expect(name?.name == "OTTAWA - TORONTO LINK")
        #expect(name?.rule == .cityLink)
        #expect(RouteNamer.cityLink(originCity: "Saint-Jérôme", destinationCity: "Montréal")?.name == "SAINT-JÉRÔME - MONTRÉAL LINK")
        #expect(RouteNamer.cityLink(originCity: "Ottawa", destinationCity: nil) == nil)
        #expect(RouteNamer.cityLink(originCity: " ", destinationCity: "Toronto") == nil)
    }

    private func name(_ neighbourhood: String?, road: (name: String, rule: RouteNameRule)? = nil,
                      highwayFraction: Double = 0) -> RouteNameSuggestion {
        RouteNamer.finalize(road: road, neighbourhood: neighbourhood,
                            originName: "Origin", destinationName: "Terminus",
                            highwayFraction: highwayFraction)
    }

    @Test func localSuffixOnlyForNeighbourhoodRule() {
        #expect(name("Centretown").name == "Centretown LOCAL")
        #expect(name("Centretown — Westboro").name == "Centretown — Westboro LOCAL")
        #expect(name("Centretown LOCAL").name == "Centretown LOCAL")
        #expect(name("Centretown", road: ("Bank", .singleRoad)).name == "Bank")
        #expect(name(nil).name == "Origin → Terminus")
        #expect(name("Centretown", highwayFraction: 0.6).name == "Centretown LOCAL Express")
    }

    @Test func selectsTwoNeighbourhoodsWhenNeitherDominates() {
        var tally = NeighbourhoodTally(totalStops: 10)
        for _ in 0..<4 { tally.add("Centretown"); tally.add("Westboro") }
        #expect(!tally.isDecided)
        tally.add(nil)
        tally.add("Hintonburg")
        #expect(tally.routeName == "Centretown — Westboro")
        #expect(name(tally.routeName).name == "Centretown — Westboro LOCAL")
    }

    @Test func preservesSingleNeighbourhoodPriority() {
        var tally = NeighbourhoodTally(totalStops: 5)
        for _ in 0..<3 { tally.add("Westboro") }
        #expect(tally.isDecided)
        #expect(tally.routeName == "Westboro")
    }

    @Test func insufficientCombinedCoverageFallsBack() {
        var tally = NeighbourhoodTally(totalStops: 6)
        for value in ["A", "A", "B", "B", "C", "C"] { tally.add(value) }
        #expect(tally.routeName == nil)
    }
}
