import SwiftUI
import Foundation

/// Edits a draft of the stop's display name and localized overrides.
struct WaypointNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var names: [String: String]
    @State private var dwellMinutes: Int
    private let allowsDwell: Bool
    @State private var managedWaypointID: UUID?
    @State private var nearby: [NearbyWaypoint] = []
    private let waypoint: MapWaypoint
    private let languages: [String]
    private let onSave: (String, [String: String], Int?, UUID?) -> Void

    init(waypoint: MapWaypoint, allowsDwell: Bool, onSave: @escaping (String, [String: String], Int?, UUID?) -> Void) {
        _title = State(initialValue: waypoint.title ?? waypoint.names["default"] ?? "")
        _names = State(initialValue: waypoint.names.filter { $0.key != "default" })
        languages = ["en", "fr"] + waypoint.names.keys.filter {
            !["default", "en", "fr"].contains($0)
        }.sorted()
        _dwellMinutes = State(initialValue: waypoint.plannedDwellSeconds / 60)
        self.allowsDwell = allowsDwell
        self.waypoint = waypoint
        _managedWaypointID = State(initialValue: waypoint.managedWaypointID)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Default stop name", text: $title)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("Default name")
                } footer: {
                    Text("Shown on the route builder. Also used as a fallback when no suitable localized name is available.")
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
                            ))
                            .textInputAutocapitalization(.words)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Localized names")
                } footer: {
                    Text("English and French names are used in the Passenger View and announcements. Leave a language blank to remove its override; the other available name will be used as a fallback.")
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
                        Stepper("Duration · \(dwellMinutes) min", value: $dwellMinutes, in: 0...1440)
                    }
                }
            }
            .task {
                nearby = (try? RouteDatabase.local.nearbyWaypoints(at: waypoint.coordinate)) ?? []
            }
            .navigationTitle("Edit waypoint")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        // Include empty fields so clearing an existing override is persisted.
                        let overrides = Dictionary(uniqueKeysWithValues: languages.map { ($0, names[$0] ?? "") })
                        onSave(title, overrides, allowsDwell ? dwellMinutes * 60 : nil, managedWaypointID)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func languageLabel(_ language: String) -> String {
        switch language {
        case "en": return "English"
        case "fr": return "Français"
        default: return Locale.current.localizedString(forIdentifier: language) ?? language
        }
    }
}
