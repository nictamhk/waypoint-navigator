import SwiftUI

struct LibraryRouteQuery: Equatable {
    enum Mode: String, CaseIterable, Identifiable {
        case name = "Name"
        case number = "Number"
        var id: Self { self }
    }

    var mode = Mode.name
    var name = ""
    var digits = ""
    var prefix: String?
    var suffix: String?

    func matches(_ route: SavedRoute) -> Bool {
        switch mode {
        case .name:
            let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty || route.name.localizedStandardContains(query) ||
                route.names.values.contains { $0.localizedStandardContains(query) }
        case .number:
            let number = RouteNumberParts(route.routeNumber)
            return (prefix == nil || prefix == number.prefix) &&
                (digits.isEmpty || number.digits.hasPrefix(digits)) &&
                (suffix == nil || suffix == number.suffix)
        }
    }

    var formattedNumber: String { "\(prefix ?? "")\(digits)\(suffix ?? "")" }

    mutating func clearNumber() {
        digits = ""
        prefix = nil
        suffix = nil
    }
}

struct LibrarySearch: View {
    let routes: [SavedRoute]
    @Binding var query: LibraryRouteQuery
    @Binding var showsNumberPad: Bool
    @FocusState private var nameFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Picker("Search routes by", selection: $query.mode) {
                ForEach(LibraryRouteQuery.Mode.allCases) { mode in
                    Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                }
            }
            .pickerStyle(.menu)

            if query.mode == .name {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search route names", text: $query.name)
                        .focused($nameFocused)
                        .submitLabel(.search)
                        .onSubmit { nameFocused = false }
                        .autocorrectionDisabled()
                    if !query.name.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query.name = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 9))
            } else {
                LibraryRouteNumberField(routes: routes, query: $query, showsNumberPad: $showsNumberPad)
            }
        }
        .onChange(of: query.mode) { _, mode in
            nameFocused = false
            showsNumberPad = mode == .number
        }
    }
}

struct LibraryRouteNumberField: View {
    let routes: [SavedRoute]
    @Binding var query: LibraryRouteQuery
    @Binding var showsNumberPad: Bool

    var body: some View {
        HStack {
            Button {
                showsNumberPad.toggle()
            } label: {
                HStack {
                    Image(systemName: "number")
                    Text(query.formattedNumber.isEmpty ? String(localized: "Search route numbers") : query.formattedNumber)
                        .monospacedDigit()
                    Spacer()
                    Image(systemName: showsNumberPad ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(showsNumberPad ? "Hides number pad" : "Shows number pad")
            if !query.formattedNumber.isEmpty {
                Button("Clear number", systemImage: "xmark.circle.fill") { query.clearNumber() }
                    .labelStyle(.iconOnly)
                    .padding(.trailing, 8)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 9))
        .onChange(of: routes.map(\.routeNumber), initial: true) { _, numbers in
            let parts = numbers.map(RouteNumberParts.init)
            if let prefix = query.prefix, !parts.contains(where: { $0.prefix == prefix }) { query.prefix = nil }
            if let suffix = query.suffix, !parts.contains(where: { $0.suffix == suffix }) { query.suffix = nil }
        }
    }
}

struct LibraryNumberPad: View {
    let routes: [SavedRoute]
    @Binding var query: LibraryRouteQuery
    let onDone: () -> Void

    var body: some View {
        let parts = routes.map { RouteNumberParts($0.routeNumber) }
        let prefixes = Set(parts.map(\.prefix).filter { !$0.isEmpty }).sorted()
        let suffixes = Set(parts.map(\.suffix).filter { !$0.isEmpty }).sorted()
        VStack(spacing: 3) {
            if !prefixes.isEmpty { affixes("Prefix", choices: prefixes, selection: $query.prefix) }
            if !suffixes.isEmpty { affixes(nil, choices: suffixes, selection: $query.suffix) }
            Grid(horizontalSpacing: 6, verticalSpacing: 3) {
                ForEach([["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]], id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { digit in digitButton(digit) }
                    }
                }
                GridRow {
                    Button {
                        query.clearNumber()
                    } label: {
                        Text("Clear")
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    digitButton("0")
                    Button {
                        if !query.digits.isEmpty { query.digits.removeLast() }
                    } label: {
                        Label("Backspace", systemImage: "delete.left")
                            .labelStyle(.iconOnly)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .disabled(query.digits.isEmpty)
                }
            }
            .buttonStyle(.borderedProminent)

            Button(action: onDone) {
                Text("Done")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint("Hides the number pad")
        }
        .font(.body)
        .controlSize(.small)
        .padding(6)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1)
        }
    }

    private func digitButton(_ digit: String) -> some View {
        Button {
            if query.digits.count < 16 { query.digits += digit }
        } label: {
            Text(digit)
                .font(.title2.weight(.semibold).monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private func affixes(_ title: String?, choices: [String], selection: Binding<String?>) -> some View {
        HStack(spacing: 8) {
            if let title {
                Text(title).foregroundStyle(.secondary)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(choices, id: \.self) { choice in
                        Button(choice) { selection.wrappedValue = selection.wrappedValue == choice ? nil : choice }
                            .tint(selection.wrappedValue == choice ? Color.accentColor : .secondary)
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 36)
                            .accessibilityAddTraits(selection.wrappedValue == choice ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}
