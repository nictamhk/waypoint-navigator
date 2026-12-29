import NavigationCore
import SwiftUI

struct OnboardingCity: Decodable, Identifiable {
    static let preferenceKey = "onboardingMapCity"

    let id: String
    let name: String
    let country: String
    let latitude: Double
    let longitude: Double

    var coordinate: GeoCoordinate { GeoCoordinate(latitude: latitude, longitude: longitude) }

    // City coordinates come from the public-domain IANA tzdb zone.tab, with additional cities.
    static let all: [Self] = {
        guard let url = Bundle.main.url(forResource: "OnboardingCities", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }()
    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func selected(_ id: String) -> Self? { byID[id] }

    func title(in locale: Locale) -> String {
        switch id {
        case "Asia/Hong_Kong": return String(localized: "Hong Kong", locale: locale)
        case "America/New_York": return String(localized: "New York", locale: locale)
        case "America/Toronto": return String(localized: "Toronto", locale: locale)
        case "America/Vancouver": return String(localized: "Vancouver", locale: locale)
        case "city/montreal": return String(localized: "Montréal", locale: locale)
        case "city/ottawa": return String(localized: "Ottawa", locale: locale)
        default: return name
        }
    }
}

struct OnboardingCityPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var query = ""
    @Binding var selection: String

    private var matches: [OnboardingCity] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return OnboardingCity.all.filter { city in
            term.isEmpty || city.name.localizedStandardContains(term) || city.title(in: locale).localizedStandardContains(term)
                || locale.localizedString(forRegionCode: city.country)?.localizedStandardContains(term) == true
        }.sorted { $0.title(in: locale).localizedStandardCompare($1.title(in: locale)) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List(matches) { city in
                Button {
                    selection = city.id
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(city.title(in: locale))
                            Text(locale.localizedString(forRegionCode: city.country) ?? city.country)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selection == city.id { Image(systemName: "checkmark") }
                    }
                }
            }
            .overlay {
                if matches.isEmpty { ContentUnavailableView("No matching cities", systemImage: "magnifyingglass") }
            }
            .searchable(text: $query, prompt: "Search cities")
            .navigationTitle("Choose a City")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                if !selection.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Clear City") {
                            selection = ""
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}
