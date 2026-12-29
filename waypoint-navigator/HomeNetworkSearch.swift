import MapKit
import NavigationCore
import SwiftUI

struct HomeNetworkSearch: View {
    let navigation: AppNavigation
    let searchCenter: GeoCoordinate?
    let translatesNames: Bool
    @Binding var isSearching: Bool

    @Environment(\.locale) private var locale
    @AppStorage("homeSearchHistory") private var storedSearchHistory = Data()
    @FocusState private var searchFocused: Bool
    @State private var input = ""
    @State private var stopResults: (key: StopSearchKey, items: [AddressSearchResult])?
    @State private var addressResults: (query: String, status: AddressStatus)?

    private struct StopSearchKey: Equatable {
        let query: String
        let libraryRevision: Int
    }

    private enum AddressStatus {
        case results([AddressSearchResult]), failed
    }

    private var query: String { isSearching ? input.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
    private var stopKey: StopSearchKey { StopSearchKey(query: query, libraryRevision: navigation.libraryRevision) }
    private var addressQuery: String? { query.count >= 2 && !query.hasPrefix("#") ? query : nil }
    private var searchHistory: [String] { (try? JSONDecoder().decode([String].self, from: storedSearchHistory)) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search routes, stops, or addresses", text: $input,
                              prompt: Text("Search routes, stops, or addresses").foregroundStyle(.primary))
                        .focused($searchFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit(submitSearch)
                    if !input.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") {
                            input = ""
                            searchFocused = true
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    }
                }
                .font(.body)
                .fontWeight(.medium)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(minHeight: 44)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(searchFocused ? 1 : 0.62), lineWidth: 2)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onTapGesture { searchFocused = true }
                if isSearching || searchFocused {
                    Button("Cancel", action: closeSearch)
                } else {
                    routeNumberSearchButton
                }
            }
            if isSearching {
                if !query.isEmpty {
                    results
                } else {
                    let searches = searchHistory
                    if !searches.isEmpty { recentSearches(searches) }
                }
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { isSearching = true }
        }
        .onChange(of: navigation.tab) { _, tab in
            if tab != .home { closeSearch() }
        }
        .task(id: stopKey) { await searchStops(for: stopKey) }
        .task(id: addressQuery) {
            if let addressQuery { await searchAddresses(for: addressQuery) }
        }
    }

    private var routeNumberSearchButton: some View {
        Button {
            navigation.openRouteSearch()
        } label: {
            VStack(spacing: 2) {
                RoundedRectangle(cornerRadius: 1)
                    .frame(width: 10, height: 3)
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 9))
            }
            .frame(width: 16, height: 21)
            .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(lineWidth: 1.5) }
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.blue, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search route numbers")
    }

    private func recentSearches(_ searches: [String]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Recent searches").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Clear") { storedSearchHistory = Data() }
                        .accessibilityLabel("Clear search history")
                }
                ForEach(searches, id: \.self) { search in
                    Button {
                        input = search
                        submitSearch()
                    } label: {
                        Label(search, systemImage: "clock.arrow.circlepath")
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var results: some View {
        let numbers = routesMatchingNumber
        let numberedIDs = Set(numbers.map(\.id))
        let nameQuery = LibraryRouteQuery(name: query)
        let names = navigation.routes.filter { !numberedIDs.contains($0.id) && nameQuery.matches($0) }
        let stops = stopResults?.key == stopKey ? stopResults?.items ?? [] : []
        let matchingAddresses = addressResults?.query == query ? addressResults?.status : nil
        let addresses = if case .results(let items) = matchingAddresses { items } else { [AddressSearchResult]() }
        let searchingAddresses = addressQuery != nil && matchingAddresses == nil
        let searchingStops = stopResults?.key != stopKey
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if !numbers.isEmpty { routeResults("Route Numbers", routes: numbers) }
                if !names.isEmpty { routeResults("Route Names", routes: names) }
                if !stops.isEmpty { destinationResults("Saved Stops", items: stops) }
                if !addresses.isEmpty { destinationResults("Addresses", items: addresses) }
                if searchingStops || searchingAddresses {
                    ProgressView().frame(maxWidth: .infinity).padding(8)
                } else if numbers.isEmpty, names.isEmpty, stops.isEmpty, addresses.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                if case .failed = matchingAddresses {
                    Label("Address search unavailable", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var routesMatchingNumber: [SavedRoute] {
        let normalized = routeNumberKey(query)
        guard !normalized.isEmpty else { return [] }
        return navigation.routes.filter { route in
            let parts = RouteNumberParts(route.routeNumber)
            return routeNumberKey(route.routeNumber).hasPrefix(normalized)
                || routeNumberKey(parts.digits + parts.suffix).hasPrefix(normalized)
        }.sorted {
            let firstExact = routeNumberKey($0.routeNumber) == normalized
            let secondExact = routeNumberKey($1.routeNumber) == normalized
            return firstExact && !secondExact
        }
    }

    private func routeNumberKey(_ value: String) -> String {
        value.filter { !$0.isWhitespace }.uppercased()
    }

    private func routeResults(_ title: LocalizedStringKey, routes: [SavedRoute]) -> some View {
        resultGroup(title) {
            ForEach(routes) { route in
                HomeRouteChip(route: route, navigation: navigation, showsHistory: true, showsName: true) { action in
                    recordSearch()
                    closeSearch()
                    action()
                }
            }
        }
    }

    private func destinationResults(_ title: LocalizedStringKey, items: [AddressSearchResult]) -> some View {
        resultGroup(title) {
            ForEach(items) { item in
                Button {
                    recordSearch()
                    closeSearch()
                    navigation.openPlanner(mode: .automatic, destination: .init(coordinate: GeoCoordinate(item.coordinate),
                                                                                  title: item.title, stopIdentity: item.stopIdentity))
                } label: {
                    HStack(spacing: 8) {
                        if item.number == nil { Image(systemName: "mappin").foregroundStyle(.tint) }
                        VStack(alignment: .leading, spacing: 2) {
                            if let number = item.number {
                                Text("🚏 #\(number) · \(item.title)").fontWeight(.semibold)
                            } else {
                                Text(item.title)
                            }
                            if let subtitle = item.subtitle, !subtitle.isEmpty {
                                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func resultGroup<Rows: View>(_ title: LocalizedStringKey, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
            rows()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func submitSearch() {
        recordSearch()
        searchFocused = false
    }

    private func recordSearch() {
        guard !query.isEmpty else { return }
        let previous = searchHistory.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        if let data = try? JSONEncoder().encode([query] + previous.prefix(9)) {
            storedSearchHistory = data
        }
    }

    private func closeSearch() {
        searchFocused = false
        isSearching = false
        input = ""
        stopResults = nil
        addressResults = nil
    }

    private func searchStops(for key: StopSearchKey) async {
        guard !key.query.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        let library = navigation.stopLibrary
        let center = searchCenter
        let language = locale.language.languageCode?.identifier ?? "en"
        let translates = translatesNames
        let matches = await Task.detached(priority: .userInitiated) {
            library.searchStops(key.query, near: center, language: language, translates: translates,
                                limit: library.entries.count)
        }.value
        guard !Task.isCancelled, stopKey == key else { return }
        stopResults = (key, matches.map { entry in
            AddressSearchResult(stop: entry, number: entry.identity.number(stopCount: library.entries.count),
                                title: entry.displayName(language: language, translates: translates))
        })
    }

    private func searchAddresses(for query: String) async {
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = .address
        if let searchCenter {
            request.region = MKCoordinateRegion(center: searchCenter.clCoordinate, latitudinalMeters: 10_000,
                                                longitudinalMeters: 10_000)
        }
        let search = MKLocalSearch(request: request)
        do {
            let response = try await withTaskCancellationHandler {
                try await search.start()
            } onCancel: {
                Task { @MainActor in search.cancel() }
            }
            guard !Task.isCancelled, addressQuery == query else { return }
            let results = response.mapItems.map(AddressSearchResult.init(item:))
                .filter { GeoCoordinate($0.coordinate).isValidForNavigation }
            addressResults = (query, .results(results))
        } catch {
            guard !Task.isCancelled, addressQuery == query else { return }
            let noResults = (error as? MKError)?.code == .placemarkNotFound
            addressResults = (query, noResults ? .results([]) : .failed)
        }
    }
}
