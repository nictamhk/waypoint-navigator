import MapKit
import NavigationCore
import SwiftUI

struct SettingsView: View {
    @AppStorage(DrivePreferences.driverKey) private var driver = DrivePreferences.defaultDriver
    @AppStorage(DrivePreferences.companyKey) private var company = DrivePreferences.defaultCompany

    var body: some View {
        NavigationStack {
            Form {
                Section("Drive Profile") {
                    LabeledContent("Driver name") {
                        TextField("Driver name", text: $driver, prompt: Text(DrivePreferences.defaultDriver))
                            .textInputAutocapitalization(.words)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Transportation company") {
                        TextField("Transportation company", text: $company, prompt: Text(DrivePreferences.defaultCompany))
                            .textInputAutocapitalization(.words)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section {
                    NavigationLink {
                        OSMCacheSettingsView()
                    } label: {
                        Label("OpenStreetMap Cache", systemImage: "externaldrive")
                    }
                }
                Section("Audio") {
                    NavigationLink("Announcements") { AnnouncementSettingsView() }
                }
            }
            .navigationTitle("Settings")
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
        guard let expiry = cache.nextExpiry else { return "No active cache" }
        let seconds = expiry.timeIntervalSince(date)
        guard seconds > 0 else { return "Due now" }
        if seconds < 86_400 { return "Less than 1 day" }
        let days = Int(ceil(seconds / 86_400))
        return days == 1 ? "In 1 day" : "In \(days) days"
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
                            MapPolygon(coordinates: corners(of: area.cell))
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

    private func corners(of cell: OSMAreaCell) -> [CLLocationCoordinate2D] {
        let sw = cell.southwest
        let ne = cell.northeast
        return [CLLocationCoordinate2D(latitude: sw.latitude, longitude: sw.longitude),
                CLLocationCoordinate2D(latitude: sw.latitude, longitude: ne.longitude),
                CLLocationCoordinate2D(latitude: ne.latitude, longitude: ne.longitude),
                CLLocationCoordinate2D(latitude: ne.latitude, longitude: sw.longitude)]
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

    var body: some View {
        Form {
            Section {
                Picker("Language order", selection: $order) {
                    ForEach(AnnouncementOrder.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.navigationLink)
            } header: {
                Text("Languages")
            } footer: {
                Text("Automatic plays French first in Québec and English first elsewhere.")
            }
            Section("Automatic Messages") {
                ForEach(AnnouncementMessage.automatic) { message in
                    NavigationLink(message.title) { AnnouncementEditor(message: message) }
                }
            }
            Section("Driver Presets") {
                ForEach(Array(AnnouncementMessage.presets.enumerated()), id: \.element.id) { index, message in
                    NavigationLink {
                        AnnouncementEditor(message: message)
                    } label: {
                        PresetTitle(message: message, number: index + 1)
                    }
                }
            }
        }
        .navigationTitle("Announcements")
    }
}

private struct PresetTitle: View {
    let number: Int
    @AppStorage private var title: String

    init(message: AnnouncementMessage, number: Int) {
        self.number = number
        _title = AppStorage(wrappedValue: message.title, message.labelKey)
    }

    var body: some View { Text("\(number)  \(title)") }
}

private struct AnnouncementEditor: View {
    let message: AnnouncementMessage
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DrivePreferences.companyKey) private var company = DrivePreferences.defaultCompany
    @State private var label: String
    @State private var english: String
    @State private var french: String
    @State private var language = "en"
    @State private var playback = AudioPlaybackController()
    @State private var previewFailed = false

    init(message: AnnouncementMessage) {
        self.message = message
        _label = State(initialValue: UserDefaults.standard.string(forKey: message.labelKey) ?? message.title)
        _english = State(initialValue: message.template(language: "en"))
        _french = State(initialValue: message.template(language: "fr"))
    }

    private var isPreset: Bool { AnnouncementMessage.presets.contains(message) }
    private var template: Binding<String> { language == "en" ? $english : $french }

    private func validated(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 500 &&
            (message.requiredPlaceholder.map { trimmed.contains($0) } ?? true)
    }

    var body: some View {
        Form {
            if isPreset {
                Section("Button Name") { TextField(message.title, text: $label) }
            }
            Section {
                Picker("Language", selection: $language) {
                    Text("English").tag("en")
                    Text("Français").tag("fr")
                }
                .pickerStyle(.segmented)
                TextEditor(text: template)
                    .frame(minHeight: 120)
                    .accessibilityLabel(language == "en" ? "English announcement" : "French announcement")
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
                    Text("Include \(required) in both languages. The app fills it in during the drive.")
                } else {
                    Text("Messages can contain up to 500 characters.")
                }
            }
            Button("Restore Defaults") {
                playback.stop()
                label = message.title
                english = message.defaultTemplate(language: "en")
                french = message.defaultTemplate(language: "fr")
            }
        }
        .navigationTitle(message.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(!validated(english) || !validated(french))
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
        let part = SpeechPart(text: message.render(template.wrappedValue, values: values), voice: "\(language)-CA")
        do {
            try playback.play([part]) { _ in playback.releaseAudio() }
        } catch {
            previewFailed = true
        }
    }

    private func save() {
        let defaults = UserDefaults.standard
        for (language, text) in [("en", english), ("fr", french)] {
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
            if name.isEmpty || name == message.title { defaults.removeObject(forKey: message.labelKey) }
            else { defaults.set(name, forKey: message.labelKey) }
        }
        dismiss()
    }
}
