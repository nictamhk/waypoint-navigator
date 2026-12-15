import SwiftUI
import NavigationCore
import Foundation

/// Edits a draft of the stop's display name and localized overrides.
struct WaypointNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var names: [String: String]
    @State private var dwellInput: String
    @FocusState private var isDwellFocused: Bool
    private static let dwellRange = 0...1440
    private let allowsDwell: Bool
    @State private var managedWaypointID: UUID?
    @State private var nearby: [NearbyWaypoint] = []
    private let waypoint: MapWaypoint
    private let languages: [String]
    @AppStorage(DrivePreferences.bilingualNamesKey) private var bilingualNames = true
    private let previewRoutes: [SavedRoute]?
    private let canonicalImpact: ((String, [String: String]) -> Int)?
    private let onSave: (String, [String: String], Int?, UUID?) throws -> Void
    @State private var showingConfirmation = false
    @State private var saveError: String?

    init(stop: StopLibraryEntry, onSave: @escaping (String, [String: String]) throws -> Void) {
        let names = stop.identity.names
        let waypoint = MapWaypoint(coordinate: stop.identity.coordinate.clCoordinate,
                                   title: names["default"], names: names)
        self.init(waypoint: waypoint, allowsDwell: false, previewRoutes: stop.numberedRoutes, canonicalImpact: { title, translations in
            stop.affectedRoutes(by: stop.identity.renaming(title: title, translations: translations))
        }) { title, translations, _, _ in try onSave(title, translations) }
    }

    init(waypoint: MapWaypoint, allowsDwell: Bool, previewRoutes: [SavedRoute]? = nil,
         canonicalImpact: ((String, [String: String]) -> Int)? = nil,
         onSave: @escaping (String, [String: String], Int?, UUID?) throws -> Void) {
        _title = State(initialValue: waypoint.title ?? waypoint.names["default"] ?? "")
        _names = State(initialValue: waypoint.names.filter { $0.key != "default" })
        languages = ["en", "fr"] + (DrivePreferences.includesCantonese ? ["yue"] : []) + waypoint.names.keys.filter {
            !["default", "en", "fr", "yue"].contains($0) && !StreetNameNormalizer.isMetadata($0)
                && !$0.hasPrefix("yue-") && !$0.hasPrefix("zh-")
        }.sorted()
        let minutes = min(max(waypoint.plannedDwellSeconds / 60, Self.dwellRange.lowerBound), Self.dwellRange.upperBound)
        _dwellInput = State(initialValue: String(minutes))
        self.allowsDwell = allowsDwell
        self.waypoint = waypoint
        _managedWaypointID = State(initialValue: waypoint.managedWaypointID)
        self.previewRoutes = previewRoutes
        self.canonicalImpact = canonicalImpact
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                if let previewRoutes {
                    Section {
                        VStack(spacing: 8) {
                            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                            Text("🚏 \(name.isEmpty ? String(localized: "Unnamed stop") : name)")
                                .font(.title3.bold())
                                .multilineTextAlignment(.center)
                            if !previewRoutes.isEmpty {
                                StopRouteChips(routes: previewRoutes, centered: true)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("Routes serving this stop")
                                    .accessibilityValue(previewRoutes.map(\.routeNumber).joined(separator: ", "))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                }
                Section {
                    TextField("Default stop name", text: $title)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("Default name")
                } footer: {
                    if canonicalImpact == nil {
                        Text("Shown on the route builder. Also used as a fallback when no suitable localized name is available.")
                    } else {
                        Text("Shared by saved routes that use this stop.")
                    }
                }

                Section {
                    ForEach(languages, id: \.self) { language in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(languageLabel(language))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("Use fallback name", text: Binding(
                                get: { names[language] ?? "" },
                                set: { names[language] = $0 }
                            ), prompt: Text(fallbackName(for: language)))
                            .textInputAutocapitalization(.words)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Localized names")
                } footer: {
                    Text("Localized names are used in passenger displays and announcements. Leave a language blank to use its automatic fallback.")
                }
                if nearby.contains(where: { $0.waypointID != waypoint.managedWaypointID }) {
                    Picker("Shared waypoint", selection: $managedWaypointID) {
                        Text("Use current waypoint").tag(waypoint.managedWaypointID)
                        ForEach(nearby.filter { $0.waypointID != waypoint.managedWaypointID }) { candidate in
                            Text("\(candidate.name ?? "Unnamed waypoint") · \(Int(candidate.distance.rounded())) m")
                                .tag(Optional(candidate.waypointID))
                        }
                    }
                }
                if allowsDwell {
                    Section("Planned stopover") {
                        LabeledContent("Duration") {
                            HStack(spacing: 8) {
                                TextField("0", text: $dwellInput)
                                    .keyboardType(.numberPad)
                                    .focused($isDwellFocused)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 48)
                                    .accessibilityLabel("Stopover duration in minutes")
                                    .onChange(of: dwellInput) { _, input in
                                        let digits = input.compactMap(\.wholeNumberValue).filter { (0...9).contains($0) }
                                        let normalized = digits.map { String($0) }.joined()
                                        let maximum = Self.dwellRange.upperBound
                                        if !normalized.isEmpty, (Int(normalized) ?? Int.max) > maximum {
                                            dwellInput = String(maximum)
                                        } else if input != normalized {
                                            dwellInput = normalized
                                        }
                                    }
                                Text("min")
                                Stepper(value: Binding(
                                    get: { dwellMinutes },
                                    set: { dwellInput = String($0) }
                                ), in: Self.dwellRange) {
                                    Text("Adjust stopover duration")
                                }
                                .labelsHidden()
                            }
                        }
                    }
                }
            }
            .task {
                guard canonicalImpact == nil else { return }
                nearby = (try? RouteDatabase.local.nearbyWaypoints(at: waypoint.coordinate)) ?? []
            }
            .navigationTitle(canonicalImpact == nil ? "Edit waypoint" : "Edit stop names")
            .confirmationDialog("Save shared stop names?", isPresented: $showingConfirmation, titleVisibility: .visible) {
                Button("Save shared names", action: save)
                Button("Cancel", role: .cancel) {}
            } message: {
                if let canonicalImpact {
                    let count = canonicalImpact(title, editedTranslations)
                    Text("Names will update on \(count) saved routes. Route-specific overrides are kept.")
                }
            }
            .alert("Could not save stop names", isPresented: Binding(
                get: { saveError != nil }, set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if canonicalImpact == nil { save() }
                        else { showingConfirmation = true }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if isDwellFocused {
                        Spacer()
                        Button("Done") { isDwellFocused = false }
                    }
                }
            }
        }
    }

    private var editedTranslations: [String: String] {
        Dictionary(uniqueKeysWithValues: languages.map { ($0, names[$0] ?? "") })
    }

    private func save() {
        do {
            try onSave(title, editedTranslations, allowsDwell ? dwellMinutes * 60 : nil, managedWaypointID)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }

    private var dwellMinutes: Int { Int(dwellInput) ?? 0 }

    private func fallbackName(for language: String) -> String {
        let source = canonicalImpact == nil ? waypoint.names : names
        let values = source.filter {
            $0.key != language && $0.key != "default" &&
                (title == waypoint.title || !StreetNameNormalizer.isMetadata($0.key))
        }
        let original = canonicalImpact != nil && language == "fr" && names["en"]?.isEmpty == false
            ? names["en"] : title
        return StreetNameNormalizer.displayName(LocalizedText(values), original: original, language: language,
                                                translates: bilingualNames) ?? "Use fallback name"
    }

    private func languageLabel(_ language: String) -> String {
        switch language {
        case "en": return "English"
        case "fr": return "Français"
        case "yue": return "中文（廣東話）"
        default: return Locale.current.localizedString(forIdentifier: language) ?? language
        }
    }
}
