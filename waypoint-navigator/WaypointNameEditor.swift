import SwiftUI
import Foundation

/// Edits a draft of the stop's display name and localized overrides.
struct WaypointNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var names: [String: String]
    private let languages: [String]
    private let onSave: (String, [String: String]) -> Void

    init(waypoint: MapWaypoint, onSave: @escaping (String, [String: String]) -> Void) {
        _title = State(initialValue: waypoint.title ?? waypoint.names["default"] ?? "")
        _names = State(initialValue: waypoint.names.filter { $0.key != "default" })
        languages = ["en", "fr"] + waypoint.names.keys.filter {
            !["default", "en", "fr"].contains($0)
        }.sorted()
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
                    Text("Used on the route builder and when a localized name is unavailable.")
                }

                Section {
                    ForEach(languages, id: \.self) { language in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(languageLabel(language))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("Use default name", text: Binding(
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
                    Text("English and French names are used in the Passenger View and announcements. Leave a language blank to remove its override.")
                }
            }
            .navigationTitle("Edit stop names")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        // Include empty fields so clearing an existing override is persisted.
                        let overrides = Dictionary(uniqueKeysWithValues: languages.map { ($0, names[$0] ?? "") })
                        onSave(title, overrides)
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
