import MapKit
import NavigationCore
import SwiftUI

struct JournalTimingPreferences: DynamicProperty {
    @AppStorage("journalOnTimeEarlyMinutes") var earlyMinutes = JournalOnTimeWindow.standard.earlyMinutes
    @AppStorage("journalOnTimeLateMinutes") var lateMinutes = JournalOnTimeWindow.standard.lateMinutes

    var window: JournalOnTimeWindow {
        JournalOnTimeWindow(earlyMinutes: max(0, earlyMinutes), lateMinutes: max(0, lateMinutes))
    }
}

struct SettingsView: View {
    let isSelected: Bool
    let canRevisitOnboarding: Bool
    let revisitOnboarding: () -> Void
    @AppStorage(DrivePreferences.driverKey) private var driver = DrivePreferences.defaultDriver
    @AppStorage(DrivePreferences.companyKey) private var company = DrivePreferences.defaultCompany
    @AppStorage(RouteBuilderDefaults.storageKey) private var storedRouteDefaults = Data()
    private var journalTiming = JournalTimingPreferences()
    @Environment(\.locale) private var locale
    @State private var badgeMetrics: TripHistoryStore.DriverBadgeMetrics?

    init(isSelected: Bool, canRevisitOnboarding: Bool, revisitOnboarding: @escaping () -> Void) {
        self.isSelected = isSelected
        self.canRevisitOnboarding = canRevisitOnboarding
        self.revisitOnboarding = revisitOnboarding
    }

    private var versionLabel: Text {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let hexadecimal = build.flatMap { UInt64($0) }.map { String($0, radix: 16, uppercase: true) } ?? "—"
        return Text("Version \(version) (\(hexadecimal))")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TransitEmployeeBadge(driver: $driver, company: $company, statistics: badgeMetrics)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                defaultRouteOptions
                Section("Audio") {
                    NavigationLink("Announcements") {
                        AnnouncementSettingsView()
                            .toolbar(.visible, for: .navigationBar)
                    }
                }
                Section("OpenStreetMap") {
                    NavigationLink("OpenStreetMap Cache") {
                        OSMCacheSettingsView()
                            .toolbar(.visible, for: .navigationBar)
                    }
                }
                Section {
                    Stepper(value: journalTiming.$earlyMinutes, in: 0...Int.max) {
                        LabeledContent("Early tolerance") { Text("\(journalTiming.window.earlyMinutes) min") }
                    }
                    Stepper(value: journalTiming.$lateMinutes, in: 0...Int.max) {
                        LabeledContent("Late tolerance") { Text("\(journalTiming.window.lateMinutes) min") }
                    }
                } header: {
                    Text("Metrics")
                } footer: {
                    Text("These limits define an on-time stop in Trip Journal.")
                }
                Section {
                    Link("Frequently Asked Questions", destination: URL(string: "https://stopsalong.nictam.com/en/support/")!)
                    Button("Replay Introduction", action: revisitOnboarding)
                        .disabled(!canRevisitOnboarding)
                } header: {
                    Text("FAQ and Support")
                } footer: {
                    if !canRevisitOnboarding { Text("Finish your current drive to revisit onboarding.") }
                }
                Section("About") {
                    Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Link("Apple Maps via MapKit", destination: URL(string: "https://developer.apple.com/maps/")!)
                    versionLabel.foregroundStyle(.secondary)
                }
            }
            .contentMargins(.top, 0, for: .scrollContent)
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .safeAreaInset(edge: .top, spacing: 0) {
                AppPageTitle("Settings")
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    .background(Color(uiColor: .systemGroupedBackground))
            }
            .navigationTitle("Settings")
            .toolbar(.hidden, for: .navigationBar)
            .task(id: isSelected) {
                if (isSelected || badgeMetrics == nil),
                   let statistics = try? TripHistoryStore.local.driverBadgeMetrics() {
                    badgeMetrics = statistics
                }
            }
        }
    }

    private var defaultRouteOptions: some View {
        let defaults = RouteBuilderDefaults.load(storedRouteDefaults)
        return Section("Default Route Options") {
            NavigationLink {
                RoutePresetSettings(kind: .stopInterval, storage: $storedRouteDefaults, locale: locale)
                    .toolbar(.visible, for: .navigationBar)
            } label: {
                let preset = RouteBuilderDefaults.StopPreset.allCases[defaults.defaultStopIndex].title
                let distance = defaults.defaultStopInterval.formatted(.number.locale(locale))
                LabeledContent("Stop Interval") { Text("\(preset) · \(distance) m") }
            }
            Toggle("Expressway Usage", isOn: Binding(
                get: { defaults.usesExpressways },
                set: { enabled in
                    var updated = RouteBuilderDefaults.load(storedRouteDefaults)
                    updated.usesExpressways = enabled
                    if let data = try? JSONEncoder().encode(updated) { storedRouteDefaults = data }
                }
            ))
            NavigationLink {
                RoutePresetSettings(kind: .roadTrip, storage: $storedRouteDefaults, locale: locale)
                    .toolbar(.visible, for: .navigationBar)
            } label: {
                let hours = defaults.defaultRoadTripHours.formatted(.number.locale(locale))
                LabeledContent("Road Trip Time Between Stops") { Text("\(hours) h") }
            }
        }
    }
}

private struct RoutePresetSettings: View {
    enum Kind {
        case stopInterval, roadTrip

        var title: LocalizedStringKey { self == .stopInterval ? "Stop Interval" : "Road Trip Time Between Stops" }
        var unit: String { self == .stopInterval ? "m" : "h" }
        var values: WritableKeyPath<RouteBuilderDefaults, [Double]> {
            self == .stopInterval ? \.stopIntervals : \.roadTripHours
        }
        var defaultIndex: WritableKeyPath<RouteBuilderDefaults, Int> {
            self == .stopInterval ? \.defaultStopIndex : \.defaultRoadTripIndex
        }

        func label(for index: Int) -> String {
            self == .stopInterval ? RouteBuilderDefaults.StopPreset.allCases[index].title
                : String(localized: "Preset \(index + 1)")
        }
    }

    let kind: Kind
    let locale: Locale
    @Binding var storage: Data
    @Environment(\.dismiss) private var dismiss
    @State private var inputs: [String]
    @State private var defaultIndex: Int

    init(kind: Kind, storage: Binding<Data>, locale: Locale) {
        self.kind = kind
        self.locale = locale
        _storage = storage
        let defaults = RouteBuilderDefaults.load(storage.wrappedValue)
        let format = FloatingPointFormatStyle<Double>.number.locale(locale).grouping(.never)
            .precision(.fractionLength(0...16))
        _inputs = State(initialValue: defaults[keyPath: kind.values].map { $0.formatted(format) })
        _defaultIndex = State(initialValue: defaults[keyPath: kind.defaultIndex])
    }

    private var updatedDefaults: RouteBuilderDefaults? {
        let values = inputs.compactMap {
            Double($0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: "."))
        }
        guard values.count == inputs.count else { return nil }
        var defaults = RouteBuilderDefaults.load(storage)
        defaults[keyPath: kind.values] = values
        defaults[keyPath: kind.defaultIndex] = defaultIndex
        return defaults.isValid ? defaults : nil
    }

    var body: some View {
        Form {
            Section {
                ForEach(inputs.indices, id: \.self) { index in
                    LabeledContent(kind.label(for: index)) {
                        HStack(spacing: 4) {
                            TextField(kind.unit, text: $inputs[index])
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 100)
                                .accessibilityLabel(kind.label(for: index))
                            Text(kind.unit).foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("Default Preset", selection: $defaultIndex) {
                    ForEach(inputs.indices, id: \.self) { index in
                        let label = kind.label(for: index)
                        Text("\(label) · \(inputs[index]) \(kind.unit)").tag(index)
                    }
                }
            } footer: {
                Text(kind == .stopInterval
                     ? "Enter distances from 100 to 5,000 m, with each preset longer than the previous one."
                     : "Enter a time from 0.5 to 8 hours for each preset.")
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let defaults = updatedDefaults, let data = try? JSONEncoder().encode(defaults) else { return }
                    storage = data
                    dismiss()
                }
                .disabled(updatedDefaults == nil)
            }
        }
    }
}

private struct OSMCacheSettingsView: View {
    @State private var cache: OSMCache.Usage?
    @State private var cacheRevision = 0
    @State private var isConfirmingClear = false
    @State private var isClearing = false
    @State private var clearError: String?

    var body: some View {
        Form {
            Section("Storage") {
                LabeledContent("Storage used", value: cache.map { formattedBytes($0.storageBytes) } ?? "—")
                LabeledContent("Storage limit", value: formattedBytes(OSMCache.maximumStorageBytes))
                LabeledContent("Cached responses", value: cache.map { $0.responses.formatted() } ?? "—")
                LabeledContent("Cached areas", value: cache.map { $0.areaCells.formatted() } ?? "—")
                TimelineView(.periodic(from: .now, by: 60)) { time in
                    LabeledContent("Next expiry", value: expiry(at: time.date))
                }
                LabeledContent("Retention", value: "\(OSMCache.retentionDays) days")
                NavigationLink {
                    OSMCacheCoverageView()
                } label: {
                    Label("Cache Coverage", systemImage: "map")
                }
            }
            Section {
                LabeledContent("Mobile cache data in the last 24 hours", value: cache.map { formattedBytes($0.mobileBytes) } ?? "—")
                LabeledContent("Mobile download limit", value: formattedBytes(OSMCache.mobileDownloadLimit))
            } header: {
                Text("Automatic Downloads")
            } footer: {
                Text("Nearby OpenStreetMap data downloads when you open the app, starting with areas closest to you and extending up to 20 km. Automatic downloads pause on mobile data when they reach the limit.")
            }
            Section {
                Button("Clear Cache", systemImage: "trash", role: .destructive) { isConfirmingClear = true }
                    .disabled(isClearing)
            }
        }
        .navigationTitle("OpenStreetMap Cache")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Clear OpenStreetMap cache?", isPresented: $isConfirmingClear, titleVisibility: .visible) {
            Button("Clear Cache", role: .destructive) {
                isClearing = true
                Task {
                    defer { isClearing = false }
                    do { try await OSMCachePrefetcher.shared.clear() }
                    catch { clearError = error.localizedDescription }
                }
            }
        } message: {
            Text("This removes downloaded OpenStreetMap data. Nearby downloads will resume the next time you open the app.")
        }
        .alert("Could Not Clear Cache", isPresented: Binding(get: { clearError != nil }, set: { if !$0 { clearError = nil } })) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(clearError ?? "")
        }
        .task(id: cacheRevision) {
            let usage = await Task.detached(priority: .utility) { OSMCache.usage() }.value
            if !Task.isCancelled { cache = usage }
        }
        .onReceive(NotificationCenter.default.publisher(for: OSMCachePrefetcher.cacheChanged)) { _ in
            cacheRevision += 1
        }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }

    private func expiry(at date: Date) -> String {
        guard let cache else { return "—" }
        guard let expiry = cache.nextExpiry else { return String(localized: "No active cache") }
        let seconds = expiry.timeIntervalSince(date)
        guard seconds > 0 else { return String(localized: "Due now") }
        if seconds < 86_400 { return String(localized: "Less than 1 day") }
        let days = Int(ceil(seconds / 86_400))
        return days == 1 ? String(localized: "In 1 day") : String(localized: "In \(days) days")
    }
}

private struct OSMCacheCoverageView: View {
    @State private var coverage: [OSMCache.Coverage] = []
    @State private var camera: MapCameraPosition = .automatic
    @State private var selection: String?
    @State private var revision = 0
    @State private var loaded = false

    var body: some View {
        List {
            if coverage.isEmpty {
                if loaded {
                    ContentUnavailableView("No Cached Areas", systemImage: "map",
                                           description: Text("Nearby areas will appear here after an automatic download."))
                } else {
                    ProgressView()
                }
            } else {
                Section {
                    Map(position: $camera, interactionModes: [.pan, .zoom]) {
                        ForEach(coverage) { area in
                            let color = area.id == selection ? Color.accentColor : .teal
                            MapPolygon(coordinates: area.cell.coverageMapCorners)
                                .foregroundStyle(color.opacity(area.id == selection ? 0.35 : 0.16))
                                .stroke(color, lineWidth: area.id == selection ? 2.5 : 1)
                        }
                    }
                    .frame(height: 250)
                    .accessibilityLabel("Map of cached OpenStreetMap areas")
                    .listRowInsets(EdgeInsets())
                    Button("Show All Areas", systemImage: "arrow.up.left.and.arrow.down.right") {
                        selection = nil
                        camera = .automatic
                    }
                }
                Section("Cached Areas") {
                    ForEach(coverage) { area in
                        Button {
                            selection = area.id
                            camera = .region(region(for: area.cell))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(area.isRoadTrip ? "\(title(for: area.cell)) · Road Trip" : title(for: area.cell))
                                Text("Expires \(area.expiresAt.formatted(date: .abbreviated, time: .omitted)) · \(ByteCountFormatter.string(fromByteCount: area.bytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection == area.id ? .isSelected : [])
                    }
                }
            }
            Section {
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                Link("OpenPlanetData", destination: URL(string: "https://openplanetdata.com/")!)
            }
        }
        .navigationTitle("Cache Coverage")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: revision) {
            let areas = await Task.detached(priority: .utility) { OSMCache.coverage() }.value
            guard !Task.isCancelled else { return }
            coverage = areas
            loaded = true
        }
        .onReceive(NotificationCenter.default.publisher(for: OSMCachePrefetcher.cacheChanged)) { _ in
            revision += 1
        }
    }

    private func region(for cell: OSMAreaCell) -> MKCoordinateRegion {
        let sw = cell.southwest
        let ne = cell.northeast
        return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: (sw.latitude + ne.latitude) / 2,
                                                                  longitude: (sw.longitude + ne.longitude) / 2),
                                  span: MKCoordinateSpan(latitudeDelta: (ne.latitude - sw.latitude) * 1.5,
                                                         longitudeDelta: (ne.longitude - sw.longitude) * 1.5))
    }

    private func title(for cell: OSMAreaCell) -> String {
        let center = region(for: cell).center
        let latitude = abs(center.latitude).formatted(.number.precision(.fractionLength(2)))
        let longitude = abs(center.longitude).formatted(.number.precision(.fractionLength(2)))
        return "\(latitude)° \(center.latitude < 0 ? "S" : "N"), \(longitude)° \(center.longitude < 0 ? "W" : "E")"
    }
}

private struct AnnouncementSettingsView: View {
    @AppStorage(DrivePreferences.orderKey) private var order: AnnouncementOrder = .automatic

    @AppStorage(DrivePreferences.customLanguagesKey) private var customLanguages: String?
    @AppStorage(DrivePreferences.bilingualNamesKey) private var bilingualNames = true

    private var selected: [AnnouncementLanguage] { DrivePreferences.selectedLanguages(customLanguages, order: order) }
    private var includesCantonese: Bool { selected.contains(.yue) }
    private var orderSummary: String {
        let effective = DrivePreferences.effectiveOrder(order, languages: selected)
        return effective == .custom ? selected.map(\.title).joined(separator: " → ") : String(localized: String.LocalizationValue(effective.title))
    }

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    AnnouncementLanguageSettingsView()
                } label: {
                    LabeledContent("Language Order", value: orderSummary)
                }
            }
            Section {
                Toggle("Canadian Bilingual Names", isOn: $bilingualNames)
            } footer: {
                Text("Generate an English or French street name when a localized name is unavailable.")
            }
            Section("Automatic Messages") {
                ForEach(AnnouncementMessage.automatic) { message in
                    NavigationLink(message.localizedTitle) { AnnouncementEditor(message: message, includesCantonese: includesCantonese) }
                }
            }
            Section("Driver Presets") {
                ForEach(Array(AnnouncementMessage.presets.enumerated()), id: \.element.id) { index, message in
                    NavigationLink {
                        AnnouncementEditor(message: message, includesCantonese: includesCantonese)
                    } label: {
                        PresetTitle(message: message, number: index + 1)
                    }
                }
            }
        }
        .navigationTitle("Announcements")
    }
}

private struct AnnouncementLanguageSettingsView: View {
    @AppStorage(DrivePreferences.orderKey) private var order: AnnouncementOrder = .automatic
    @AppStorage(DrivePreferences.customLanguagesKey) private var customLanguages: String?

    var body: some View {
        Form {
            AnnouncementLanguageOptions(order: $order, customLanguages: $customLanguages)
        }
        .navigationTitle("Language Order")
    }
}

struct AnnouncementLanguageOptions: View {
    @Binding var order: AnnouncementOrder
    @Binding var customLanguages: String?
    var compact = false

    private var selected: [AnnouncementLanguage] { DrivePreferences.selectedLanguages(customLanguages, order: order) }
    private var effectiveOrder: AnnouncementOrder { DrivePreferences.effectiveOrder(order, languages: selected) }

    private func setLanguages(_ languages: [AnnouncementLanguage]) {
        customLanguages = languages.map(\.rawValue).joined(separator: ",")
        order = DrivePreferences.effectiveOrder(order, languages: languages)
    }

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: 9) {
                Text("Announcement Language").font(.headline)
                orderPicker.pickerStyle(.menu).labelsHidden()
                    .padding(.horizontal, 9)
                    .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
                Text("Automatic plays French first when your device is in Québec and English first elsewhere.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
                if effectiveOrder == .custom {
                    Text("Languages").font(.subheadline.bold()).padding(.top, 5)
                    languageToggles
                    Text("Custom Order").font(.subheadline.bold()).padding(.top, 5)
                    customOrderRows
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 17))
        } else {
            Section {
                orderPicker.pickerStyle(.inline).labelsHidden()
            } header: {
                Text("Order")
            } footer: {
                Text("Automatic plays French first when your device is in Québec and English first elsewhere.")
            }
            if effectiveOrder == .custom {
                Section("Languages") { languageToggles }
                Section("Custom Order") { customOrderRows }
            }
        }
    }

    private var languageToggles: some View {
        ForEach(AnnouncementLanguage.allCases) { language in
            Toggle(language.title, isOn: Binding(
                get: { selected.contains(language) },
                set: { enabled in
                    setLanguages(enabled ? selected + [language] : selected.filter { $0 != language })
                }
            ))
            .disabled(selected == [language])
        }
    }

    private var customOrderRows: some View {
        ForEach(Array(selected.enumerated()), id: \.element) { index, language in
            HStack {
                Text("\(index + 1). \(language.title)")
                Spacer()
                Button("Move \(language.title) up", systemImage: "arrow.up") {
                    var languages = selected
                    languages.swapAt(index - 1, index)
                    setLanguages(languages)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(index == 0)
            }
        }
    }

    private var orderPicker: some View {
        let title: LocalizedStringKey = compact ? "Announcement Language" : "Order"
        return Picker(title, selection: Binding(
            get: { effectiveOrder },
            set: { newOrder in
                let languages = newOrder == .cantoneseOnly && !selected.contains(.yue) ? selected + [.yue] : selected
                setLanguages(languages)
                order = newOrder
            }
        )) {
            ForEach(AnnouncementOrder.allCases.filter { compact || $0 != .cantoneseOnly || selected.contains(.yue) }) { option in
                Text(LocalizedStringKey(option.title)).tag(option)
            }
        }
    }
}

private struct PresetTitle: View {
    let number: Int
    @AppStorage private var title: String

    init(message: AnnouncementMessage, number: Int) {
        self.number = number
        _title = AppStorage(wrappedValue: message.localizedTitle, message.labelKey)
    }

    var body: some View { Text("\(number)  \(title)") }
}

private struct AnnouncementEditor: View {
    let message: AnnouncementMessage
    let includesCantonese: Bool
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DrivePreferences.companyKey) private var company = DrivePreferences.defaultCompany
    @State private var label: String
    @State private var english: String
    @State private var french: String
    @State private var cantonese: String
    @State private var language = "en"
    @State private var playback = AudioPlaybackController()
    @State private var previewFailed = false

    init(message: AnnouncementMessage, includesCantonese: Bool) {
        self.message = message
        self.includesCantonese = includesCantonese
        _label = State(initialValue: UserDefaults.standard.string(forKey: message.labelKey) ?? message.localizedTitle)
        _english = State(initialValue: message.template(language: "en"))
        _french = State(initialValue: message.template(language: "fr"))
        _cantonese = State(initialValue: message.template(language: "yue"))
    }

    private var isPreset: Bool { AnnouncementMessage.presets.contains(message) }
    private var template: Binding<String> {
        switch language {
        case "fr": $french
        case "yue": $cantonese
        default: $english
        }
    }

    private func validated(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 500 &&
            (message.requiredPlaceholder.map { trimmed.contains($0) } ?? true)
    }

    var body: some View {
        Form {
            if isPreset {
                Section("Button Name") { TextField(message.localizedTitle, text: $label) }
            }
            Section {
                Picker("Language", selection: $language) {
                    ForEach(AnnouncementLanguage.allCases.filter { $0 != .yue || includesCantonese }) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                TextEditor(text: template)
                    .frame(minHeight: 120)
                    .accessibilityLabel("Announcement text")
                if !message.placeholders.isEmpty {
                    Menu("Insert Placeholder") {
                        ForEach(message.placeholders, id: \.self) { token in
                            Button("{\(token)}") { template.wrappedValue += "{\(token)}" }
                        }
                    }
                }
                Button("Preview", systemImage: "speaker.wave.2", action: preview)
                    .disabled(!validated(template.wrappedValue))
            } footer: {
                if let required = message.requiredPlaceholder {
                    Text("Include \(required) in each language. The app fills it in during the drive.")
                } else {
                    Text("Messages can contain up to 500 characters.")
                }
            }
            Button("Restore Defaults") {
                playback.stop()
                label = message.localizedTitle
                english = message.defaultTemplate(language: "en")
                french = message.defaultTemplate(language: "fr")
                if includesCantonese { cantonese = message.defaultTemplate(language: "yue") }
            }
        }
        .navigationTitle(message.localizedTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(!validated(english) || !validated(french) || (includesCantonese && !validated(cantonese)))
            }
        }
        .onDisappear { playback.stop() }
        .alert("Preview unavailable", isPresented: $previewFailed) { Button("OK", role: .cancel) {} }
    }

    private func preview() {
        playback.stop()
        let trimmed = company.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = ["company": trimmed.isEmpty ? DrivePreferences.defaultCompany : trimmed,
                      "route": "42 Riverside", "origin": "Central Station",
                      "destination": "Harbour Terminal", "stop": "Market Square"]
        let part = SpeechPart(text: message.render(template.wrappedValue, values: values), voice: AnnouncementLanguage(rawValue: language)?.voice ?? "en-CA")
        do {
            try playback.play([part]) { _ in playback.releaseAudio() }
        } catch {
            previewFailed = true
        }
    }

    private func save() {
        let defaults = UserDefaults.standard
        let translations = [("en", english), ("fr", french)] + (includesCantonese ? [("yue", cantonese)] : [])
        for (language, text) in translations {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = message.textKey(language)
            if trimmed == message.defaultTemplate(language: language) {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(trimmed, forKey: key)
            }
        }
        if isPreset {
            let name = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            if name.isEmpty || name == message.title || name == message.localizedTitle {
                defaults.removeObject(forKey: message.labelKey)
            } else {
                defaults.set(name, forKey: message.labelKey)
            }
        }
        dismiss()
    }
}
