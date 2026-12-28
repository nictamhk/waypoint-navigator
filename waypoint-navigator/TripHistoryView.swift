import MapKit
import NavigationCore
import SwiftUI

struct TripHistoryView: View {
    private enum Period: Equatable {
        case all
        case week
        case month
        case custom(ClosedRange<Date>)

        var title: String {
            switch self {
            case .all: return String(localized: "Any date")
            case .week: return String(localized: "Past 7 days")
            case .month: return String(localized: "Past 30 days")
            case .custom(let range):
                let formatter = DateIntervalFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .none
                return formatter.string(from: range.lowerBound, to: range.upperBound)
            }
        }

        var start: Date? {
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: .now)
            switch self {
            case .all: return nil
            case .week: return calendar.date(byAdding: .day, value: -6, to: today)
            case .month: return calendar.date(byAdding: .day, value: -29, to: today)
            case .custom(let range): return calendar.startOfDay(for: range.lowerBound)
            }
        }

        var endExclusive: Date? {
            guard case .custom(let range) = self else { return nil }
            let calendar = Calendar.current
            return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: range.upperBound))
        }

        var calendarSelection: ClosedRange<Date> {
            if case .custom(let range) = self { return range }
            let today = Calendar.current.startOfDay(for: .now)
            return (start ?? today)...today
        }
    }

    private struct Filters: Equatable {
        var routeID: UUID?
        var period = Period.all
        var status: TripHistoryStatus?
    }

    let navigation: AppNavigation
    private let requestedRoute: TripHistoryRoute?
    private var journalTiming = JournalTimingPreferences()
    @State private var tripPath: [UUID]
    @State private var filters: Filters
    @State private var routes: [TripHistoryRoute] = []
    @State private var trips: [TripHistorySummary] = []
    @State private var metrics: JournalMetrics?
    @State private var hasMore = false
    @State private var loaded = false
    @State private var loadError: String?
    @State private var tripPendingDeletion: TripHistorySummary?
    @State private var showsRouteFilter = false
    @State private var showsCustomDates = false

    init(navigation: AppNavigation, request: TripHistoryRequest?) {
        self.navigation = navigation
        switch request?.destination {
        case .route(let route):
            requestedRoute = route
            _tripPath = State(initialValue: [])
            _filters = State(initialValue: Filters(routeID: route.id))
        case .trip(let id):
            requestedRoute = nil
            _tripPath = State(initialValue: [id])
            _filters = State(initialValue: Filters())
        case nil:
            requestedRoute = nil
            _tripPath = State(initialValue: [])
            _filters = State(initialValue: Filters())
        }
    }

    var body: some View {
        NavigationStack(path: $tripPath) {
            VStack(spacing: 0) {
                journalHeader
                tripList
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in
                TripHistoryDetailView(navigation: navigation, id: id, onDeletion: reload)
            }
            .task(id: filters) { reload() }
            .onChange(of: journalTiming.window) { _, _ in reload() }
            .onChange(of: navigation.activeHistoryTripID) { _, _ in reload() }
            .onChange(of: navigation.libraryRevision) { _, _ in reload() }
            .sheet(isPresented: $showsCustomDates) {
                JournalDateRangePicker(range: filters.period.calendarSelection) { range in
                    filters.period = .custom(range)
                }
            }
            .modifier(ConfirmTripDeletion(trip: $tripPendingDeletion, navigation: navigation, onDeletion: reload))
        }
    }

    private var journalHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppPageTitle("Trip Journal")
            if filters.routeID != nil {
                Button("All trips", systemImage: "arrow.left") { filters = Filters() }
                    .font(.subheadline.weight(.semibold))
            }
            filterBar
            if case .custom = filters.period {
                Text(filters.period.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var tripList: some View {
        List {
            metricsGrid
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            if !loaded {
                ProgressView()
            } else if trips.isEmpty {
                if let loadError {
                    ContentUnavailableView("Trip history unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text(loadError))
                    Button("Retry") { reload() }
                } else if filters == Filters() {
                    ContentUnavailableView("No timed trips", systemImage: "clock.arrow.circlepath",
                                           description: Text("Drives appear here once a stop has recorded timing."))
                } else {
                    ContentUnavailableView("No matching trips", systemImage: "line.3.horizontal.decrease")
                    Button("Clear filters") { filters = Filters() }
                }
            } else {
                ForEach(groupedDays, id: \.day) { group in
                    Section {
                        ForEach(group.trips) { trip in
                            NavigationLink(value: trip.id) {
                                tripRow(trip)
                            }
                            .swipeActions(allowsFullSwipe: false) {
                                if trip.id != navigation.activeHistoryTripID {
                                    Button("Delete", systemImage: "trash") {
                                        tripPendingDeletion = trip
                                    }
                                    .tint(.red)
                                }
                            }
                        }
                    } header: {
                        Text(group.day, format: .dateTime.weekday(.wide).day().month(.abbreviated).year())
                    }
                }
                if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.secondary)
                }
                if hasMore {
                    Button(loadError == nil ? "Load more trips" : "Retry loading more") { loadPage(after: trips.last) }
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .refreshable { reload() }
    }

    private var metricsGrid: some View {
        let delay = ScheduleDeviationStyle(seconds: metrics?.accumulatedDelay)
        let window = journalTiming.window
        let performance = performanceColors
        let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            metric("Distance Driven", value: metrics.map {
                Text("\(($0.plannedDistance / 1_000).formatted(.number.precision(.fractionLength(0...1)))) km")
            } ?? Text("—"))
            metric("Time Driven", value: Text(metrics.map { tripDuration($0.elapsedDuration) } ?? "—"))
            metric("On-Time Performance", value: Text(formattedPerformance(metrics?.onTimePerformance)),
                   note: Text("\(window.earlyMinutes) min early to \(window.lateMinutes) min late"),
                   foreground: performance.foreground, background: performance.background)
            metric("Accumulated Delay", value: Text(delay.label), note: Text("Last timed stop per trip"),
                   foreground: delay.foreground, background: delay.background)
        }
    }

    private var performanceColors: (foreground: Color, background: Color) {
        switch metrics?.performanceBand {
        case .low: return (.white, ScheduleDeviationStyle.delayedTint)
        case .moderate: return (Color(red: 0.15, green: 0.10, blue: 0.02), Color(red: 0.99, green: 0.82, blue: 0.32))
        case .good: return (.white, ScheduleDeviationStyle.earlyTint)
        case .excellent: return (.white, Color(red: 0.09, green: 0.38, blue: 0.22))
        case nil: return (.primary, Color(uiColor: .secondarySystemGroupedBackground))
        }
    }

    private func metric(_ title: LocalizedStringKey, value: Text, note: Text? = nil,
                        foreground: Color = .primary, background: Color = Color(uiColor: .secondarySystemGroupedBackground)) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            value.font(.title3.bold().monospacedDigit())
            if let note { note.font(.caption2) }
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .topLeading)
        .padding(10)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(background, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            routeFilter
            filterMenu(dateFilterTitle, active: filters.period != .all) {
                periodOption("Any date", period: .all)
                periodOption("Past 7 days", period: .week)
                periodOption("Past 30 days", period: .month)
                Divider()
                Button("Custom date range…", systemImage: "calendar") {
                    showsCustomDates = true
                }
            }
            .accessibilityLabel("Date filter")
            .accessibilityValue(filters.period.title)
            filterMenu(filters.status?.localizedTitle ?? String(localized: "Any outcome"), active: filters.status != nil) {
                Picker("Outcome", selection: $filters.status) {
                    Text("Any outcome").tag(nil as TripHistoryStatus?)
                    ForEach(TripHistoryStatus.allCases) { Text($0.localizedTitle).tag(Optional($0)) }
                }
            }
            .accessibilityLabel("Outcome filter")
            .accessibilityValue(filters.status?.localizedTitle ?? String(localized: "Any outcome"))
        }
    }

    private var dateFilterTitle: String {
        if case .custom = filters.period { return String(localized: "Custom dates") }
        return filters.period.title
    }

    private var selectedRoute: TripHistoryRoute? {
        guard let id = filters.routeID else { return nil }
        return routes.first { $0.id == id } ?? (requestedRoute?.id == id ? requestedRoute : nil)
    }

    private var routeFilter: some View {
        Button {
            showsRouteFilter = true
        } label: {
            filterChip(active: filters.routeID != nil) {
                if let route = selectedRoute {
                    RouteNumberChip(number: route.number, color: route.color, compact: true)
                    Text(route.name.isEmpty ? String(localized: "Unnamed route") : route.name)
                } else {
                    Text("All routes")
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Route filter")
        .accessibilityValue(selectedRoute?.label ?? "All routes")
        .popover(isPresented: $showsRouteFilter, arrowEdge: .top) {
            JournalRouteFilter(routes: routes, routeID: $filters.routeID)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func periodOption(_ title: LocalizedStringKey, period: Period) -> some View {
        Button {
            filters.period = period
        } label: {
            if filters.period == period { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func filterMenu<Content: View>(_ title: String, active: Bool,
                                          @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            filterChip(active: active) { Text(title) }
        }
    }

    private func filterChip<Content: View>(active: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 5) {
            content()
            Image(systemName: "chevron.down")
                .fixedSize()
        }
        .font(.subheadline.weight(.medium))
        .lineLimit(1)
        .minimumScaleFactor(0.78)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(active ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.10), in: Capsule())
        .contentShape(Capsule())
    }

    private var groupedDays: [(day: Date, trips: [TripHistorySummary])] {
        var groups: [(day: Date, trips: [TripHistorySummary])] = []
        for trip in trips {
            let day = Calendar.current.startOfDay(for: trip.startedAt)
            if groups.last?.day == day {
                groups[groups.count - 1].trips.append(trip)
            } else {
                groups.append((day, [trip]))
            }
        }
        return groups
    }

    private func tripRow(_ trip: TripHistorySummary) -> some View {
        let delay = ScheduleDeviationStyle(seconds: trip.lastStopDelay)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if !trip.number.isEmpty { RouteNumberChip(number: trip.number, color: trip.color) }
                Text(trip.name.isEmpty ? trip.destination ?? String(localized: "Drive") : trip.name)
                    .font(.headline)
            }
            if let destination = trip.destination, !trip.name.isEmpty, destination != trip.name {
                Text("Towards \(destination)").font(.subheadline)
            }
            HStack {
                Text(trip.startedAt, style: .time)
                if let end = trip.endedAt { Text("· \(tripDuration(from: trip.startedAt, to: end))") }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            TripOutcomeLabel(status: trip.status(activeTripID: navigation.activeHistoryTripID))
            HStack(alignment: .top, spacing: 12) {
                tripTimingValue("Last stop delay") {
                    Text(delay.label)
                        .foregroundStyle(delay.foreground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(delay.background, in: RoundedRectangle(cornerRadius: 5))
                }
                tripTimingValue("On-time performance") {
                    Text(formattedPerformance(trip.onTimePerformance))
                        .foregroundStyle(.primary)
                        .padding(.vertical, 2)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func tripTimingValue<Value: View>(_ title: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value().font(.subheadline.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func formattedPerformance(_ performance: Double?) -> String {
        performance?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—"
    }

    private func reload() {
        trips = []
        hasMore = false
        loadError = nil
        defer { loaded = true }
        metrics = try? TripHistoryStore.local.journalMetrics(routeID: filters.routeID, since: filters.period.start,
                                                              until: filters.period.endExclusive,
                                                              status: filters.status, activeTripID: navigation.activeHistoryTripID,
                                                              onTimeWindow: journalTiming.window)
        let selected = routes.first { $0.id == filters.routeID }
        do {
            routes = try TripHistoryStore.local.routes()
            for route in [requestedRoute, selected].compactMap({ $0 }) {
                if !routes.contains(where: { $0.id == route.id }) { routes.insert(route, at: 0) }
            }
            loadPage(after: nil)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func loadPage(after trip: TripHistorySummary?) {
        loadError = nil
        do {
            let page = try TripHistoryStore.local.trips(routeID: filters.routeID, since: filters.period.start,
                                                        until: filters.period.endExclusive,
                                                        status: filters.status, activeTripID: navigation.activeHistoryTripID,
                                                        after: trip, onTimeWindow: journalTiming.window)
            hasMore = page.count > TripHistoryStore.pageSize
            trips.append(contentsOf: page.prefix(TripHistoryStore.pageSize))
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct JournalRouteFilter: View {
    let routes: [TripHistoryRoute]
    @Binding var routeID: UUID?
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric private var rowHeight = 44.0

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                option(nil)
                ForEach(routes) { route in
                    Divider()
                    option(route)
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(idealWidth: 285, maxWidth: 310)
        .frame(height: min(rowHeight * CGFloat(routes.count + 1) + CGFloat(routes.count), 340))
    }

    private func option(_ route: TripHistoryRoute?) -> some View {
        let selected = route?.id == routeID
        return Button {
            routeID = route?.id
            dismiss()
        } label: {
            HStack(spacing: 8) {
                if let route {
                    RouteNumberChip(number: route.number, color: route.color, compact: true)
                        .layoutPriority(1)
                    Text(route.name.isEmpty ? String(localized: "Unnamed route") : route.name)
                } else {
                    Text("All routes")
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .font(.subheadline)
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct JournalDateRangePicker: View {
    let apply: (ClosedRange<Date>) -> Void
    @Environment(\.calendar) private var calendar
    @Environment(\.dismiss) private var dismiss
    @State private var start: Date
    @State private var end: Date

    init(range: ClosedRange<Date>, apply: @escaping (ClosedRange<Date>) -> Void) {
        _start = State(initialValue: range.lowerBound)
        _end = State(initialValue: range.upperBound)
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Start date", selection: $start, displayedComponents: .date)
                    DatePicker("End date", selection: $end, displayedComponents: .date)
                } footer: {
                    if selectedRange == nil {
                        Text("End date must be on or after the start date.")
                            .foregroundStyle(.red)
                    }
                }
            }
            .datePickerStyle(.compact)
            .navigationTitle("Custom Date Range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard let selectedRange else { return }
                        apply(selectedRange)
                        dismiss()
                    }
                    .disabled(selectedRange == nil)
                }
            }
        }
    }

    private var selectedRange: ClosedRange<Date>? {
        let firstDay = calendar.startOfDay(for: start)
        let lastDay = calendar.startOfDay(for: end)
        return firstDay <= lastDay ? firstDay...lastDay : nil
    }
}

private struct ConfirmTripDeletion: ViewModifier {
    @Binding var trip: TripHistorySummary?
    let navigation: AppNavigation
    let onDeletion: () -> Void
    @State private var showsError = false
    @State private var errorText = ""

    func body(content: Content) -> some View {
        content
            .alert("Delete trip?", isPresented: Binding(
                get: { trip != nil },
                set: { if !$0 { trip = nil } }
            ), presenting: trip) { trip in
                Button("Delete", role: .destructive) {
                    do {
                        try TripHistoryStore.local.delete(id: trip.id, activeTripID: navigation.activeHistoryTripID)
                        onDeletion()
                    } catch {
                        errorText = error.localizedDescription
                        showsError = true
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { trip in
                Text("This will permanently remove the drive from \(trip.startedAt.formatted(date: .abbreviated, time: .shortened)) and its waypoint history.")
            }
            .alert("Could not delete trip", isPresented: $showsError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorText)
            }
    }
}

struct TripDetailWaypoint: Identifiable {
    enum Kind { case origin, intermediate, destination }

    let id: Int
    let waypoint: Waypoint?
    let visit: TripHistoryDetail.Visit?
    let kind: Kind

    var title: String {
        if let name = visit?.name ?? waypoint?.name.historyDisplayName, !name.isEmpty { return name }
        switch kind {
        case .origin: return String(localized: "Origin")
        case .destination: return String(localized: "Destination")
        case .intermediate: return String(localized: "Waypoint \(id + 1)")
        }
    }

    var timing: TripWaypointTiming { TripWaypointTiming(visit: visit) }
}

struct TripMapWaypoints: Identifiable {
    let id: GeoCoordinate
    let entries: [TripDetailWaypoint]
}

struct TripHistoryDetailView: View {
    let navigation: AppNavigation
    let id: UUID
    let onDeletion: () -> Void
    let onClose: (() -> Void)?
    private var journalTiming = JournalTimingPreferences()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var detail: TripHistoryDetail?
    @State private var loadError: String?
    @State private var tripPendingDeletion: TripHistorySummary?
    @State private var selectedWaypointID: Int?
    @State private var routeCoordinates: [CLLocationCoordinate2D]?
    @State private var mapError: String?
    @State private var camera: MapCameraPosition = .automatic
    @State private var visibleMapRect: MKMapRect?
    @State private var mapSpan: MKCoordinateSpan?
    @State private var isPreparingShare = false
    @State private var sharePayload: TripSharePayload?
    @State private var shareError: String?

    init(navigation: AppNavigation, id: UUID, onDeletion: @escaping () -> Void,
         onClose: (() -> Void)? = nil) {
        self.navigation = navigation
        self.id = id
        self.onDeletion = onDeletion
        self.onClose = onClose
    }

    var body: some View {
        ScrollViewReader { timeline in
            List {
                if let detail {
                    tripSummary(detail)
                    Section("Waypoints") {
                        if waypoints.isEmpty { Text("No waypoints were recorded.").foregroundStyle(.secondary) }
                        ForEach(waypoints) { entry in
                            waypointRow(entry, offset: detail.summary.scheduleOffset, isActive: id == navigation.activeHistoryTripID)
                                .id(entry.id)
                        }
                    }
                }
                if let loadError {
                    ContentUnavailableView("Trip unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
                    Button("Retry") { reload() }
                } else if detail == nil {
                    ProgressView()
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let detail, !mapWaypoints.isEmpty || (routeCoordinates?.count ?? 0) >= 2 {
                    mapPanel(detail) { waypoint in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedWaypointID = waypoint.id
                            timeline.scrollTo(waypoint.id, anchor: .top)
                        }
                    }
                }
            }
        }
        .navigationTitle("Trip Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: onClose) }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let trip = detail?.summary, trip.id != navigation.activeHistoryTripID {
                    Menu("Trip actions", systemImage: "ellipsis.circle") {
                        Button("Delete Trip", systemImage: "trash", role: .destructive) { tripPendingDeletion = trip }
                    }
                }
                if isPreparingShare {
                    ProgressView().accessibilityLabel("Preparing trip image")
                } else {
                    Button("Share Trip", systemImage: "square.and.arrow.up", action: shareTrip)
                        .labelStyle(.iconOnly)
                        .disabled(detail == nil || (mapWaypoints.isEmpty && (routeCoordinates?.count ?? 0) < 2))
                }
            }
        }
        .modifier(ConfirmTripDeletion(trip: $tripPendingDeletion, navigation: navigation) {
            if let onClose { onClose() } else { dismiss() }
            onDeletion()
        })
        .sheet(item: $sharePayload) { TripShareSheet(payload: $0) }
        .alert("Could not share trip", isPresented: Binding(
            get: { shareError != nil }, set: { if !$0 { shareError = nil } }
        )) {
            Button("OK", role: .cancel) { shareError = nil }
        } message: {
            Text(shareError ?? "")
        }
        .task(id: navigation.activeHistoryTripID) { reload() }
        .onChange(of: journalTiming.window) { _, _ in reload() }
        .onChange(of: navigation.libraryRevision) { _, _ in reload() }
        .refreshable { reload() }
    }

    private var waypoints: [TripDetailWaypoint] {
        guard let detail else { return [] }
        let visitsByIndex = Dictionary(uniqueKeysWithValues: detail.visits.map { ($0.id, $0) })
        return Set(detail.waypoints.indices).union(visitsByIndex.keys).sorted().map { index in
            let waypoint = detail.waypoints.indices.contains(index) ? detail.waypoints[index] : nil
            let kind: TripDetailWaypoint.Kind
            if index == 0 { kind = .origin }
            else if index == detail.waypoints.count - 1 { kind = .destination }
            else { kind = .intermediate }
            return TripDetailWaypoint(id: index, waypoint: waypoint, visit: visitsByIndex[index], kind: kind)
        }
    }

    private func shareTrip() {
        guard let detail, !isPreparingShare else { return }
        let waypoints = mapWaypoints
        let coordinates = routeCoordinates ?? []
        isPreparingShare = true
        Task {
            defer { isPreparingShare = false }
            do {
                sharePayload = try await TripSharePayload.make(detail: detail, route: coordinates, stops: waypoints)
            } catch {
                shareError = error.localizedDescription
            }
        }
    }

    private var mapWaypoints: [TripMapWaypoints] {
        // Put dots for repeated visits next to one another so each stays tappable.
        let grouped = Dictionary(grouping: waypoints.filter { entry in
            guard let coordinate = entry.waypoint?.coordinate.clCoordinate else { return false }
            return CLLocationCoordinate2DIsValid(coordinate)
        }) { $0.waypoint?.coordinate }
        return grouped.compactMap { key, entries in
            key.map { TripMapWaypoints(id: $0, entries: entries) }
        }.sorted { ($0.entries.first?.id ?? 0) < ($1.entries.first?.id ?? 0) }
    }

    private func reload() {
        do {
            detail = try TripHistoryStore.local.detail(id: id, onTimeWindow: journalTiming.window)
            loadError = nil
            if routeCoordinates == nil { loadMap() }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func tripSummary(_ detail: TripHistoryDetail) -> some View {
        let trip = detail.summary
        let destination = detail.waypoints.last?.name.historyDisplayName ?? trip.destination
        let status = trip.status(activeTripID: navigation.activeHistoryTripID)
        return Section {
            HStack {
                if !trip.number.isEmpty { RouteNumberChip(number: trip.number, color: trip.color) }
                Text(trip.name.isEmpty ? String(localized: "Drive") : trip.name)
                    .font(.headline)
            }
            if let destination { LabeledContent("Direction", value: destination) }
            TripOutcomeLabel(status: status)
            if let reason = interruptionReason(trip.reason), status == .interrupted {
                Text(reason).foregroundStyle(.secondary)
            }
            LabeledContent("Started", value: trip.startedAt.formatted(date: .abbreviated, time: .shortened))
            if let endedAt = trip.endedAt {
                LabeledContent("Ended", value: endedAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Elapsed duration", value: tripDuration(from: trip.startedAt, to: endedAt))
            } else if let last = trip.lastConfirmedAt {
                LabeledContent("Last confirmed", value: last.formatted(date: .abbreviated, time: .shortened))
            }
            if let plannedDuration = detail.plannedDuration {
                LabeledContent("Planned duration", value: tripDuration(plannedDuration))
            }
            if detail.plannedStopoverDuration > 0 {
                LabeledContent("Included stopovers", value: tripDuration(detail.plannedStopoverDuration))
            }
            if trip.scheduleOffset != 0 {
                Text("Scheduled times reflect where this drive joined the route.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadMap() {
        do {
            routeCoordinates = try TripHistoryStore.local.plannedRoute(id: id).map(\.clCoordinate)
            mapError = nil
        } catch {
            mapError = error.localizedDescription
        }
    }

    private func mapPanel(_ detail: TripHistoryDetail, onSelect: @escaping (TripDetailWaypoint) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Planned route").font(.subheadline.weight(.semibold))
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                if let routeCoordinates, routeCoordinates.count >= 2 {
                    MapPolyline(coordinates: routeCoordinates)
                        .stroke(detail.summary.color.swiftUIColor, lineWidth: 4)
                }
                ForEach(mapWaypoints) { group in
                    Annotation("", coordinate: group.id.clCoordinate, anchor: .center) {
                        HStack(spacing: 0) {
                            ForEach(group.entries) { entry in
                                Button { onSelect(entry) } label: {
                                    tripMapMarker(entry, clustered: group.entries.count > 1,
                                                  isSelected: selectedWaypointID == entry.id)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(entry.title)
                                .accessibilityValue(entry.timing.localizedTitle)
                                .accessibilityAddTraits(selectedWaypointID == entry.id ? .isSelected : [])
                            }
                        }
                    }
                }
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleMapRect = context.rect
                mapSpan = context.region.span
            }
            .frame(height: verticalSizeClass == .compact ? 120 : 205)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityLabel("Planned route map")
            if let mapError {
                Button("Retry route line", systemImage: "arrow.clockwise") { loadMap() }
                    .font(.caption)
                    .accessibilityHint(mapError)
            }
            timingLegend
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var timingLegend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 11) { TripTimingLegendEntries() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)], alignment: .leading) {
                TripTimingLegendEntries()
            }
        }
        .font(.caption2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Waypoint timing legend")
    }

    private func waypointRow(_ entry: TripDetailWaypoint, offset: TimeInterval, isActive: Bool) -> some View {
        let isSelected = selectedWaypointID == entry.id
        let timing = entry.timing
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selectedWaypointID = entry.id
                if let coordinate = entry.waypoint?.coordinate.clCoordinate, CLLocationCoordinate2DIsValid(coordinate),
                   let visibleMapRect, !visibleMapRect.contains(MKMapPoint(coordinate)), let mapSpan {
                    camera = .region(MKCoordinateRegion(center: coordinate, span: mapSpan))
                }
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                tripTimingDot(timing, size: 10).padding(.top, 5)
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.title).font(.headline).foregroundStyle(.primary)
                    if let visit = entry.visit {
                        visitDetails(visit, timing: timing, offset: offset, isActive: isActive)
                    } else {
                        timingStatus("Unconfirmed", timing: timing)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Highlights this waypoint on the map")
    }

    @ViewBuilder
    private func visitDetails(_ visit: TripHistoryDetail.Visit, timing: TripWaypointTiming,
                              offset: TimeInterval, isActive: Bool) -> some View {
        let dwell = visit.plannedDwell
        let arrival = visit.plannedArrival.addingTimeInterval(offset)
        let departure = visit.plannedDeparture.addingTimeInterval(offset)
        if dwell > 0 {
            Text("\(tripDuration(from: visit.plannedArrival, to: visit.plannedDeparture)) planned stopover")
            Text("Scheduled arrival \(arrival, style: .time) · departure \(departure, style: .time)")
        } else {
            Text("Scheduled \(arrival, style: .time)")
        }
        if let time = visit.observedAt, visit.status == "passed" {
            if dwell > 0 { Text("Recorded departure \(time, style: .time)") }
            else { Text("Recorded passage \(time, style: .time)") }
            if let delay = visit.delay, delay.isFinite {
                timingStatus(scheduleDifference(delay), timing: timing)
            } else {
                timingStatus("No timing", timing: timing)
            }
        } else {
            timingStatus(visitLabel(visit.status, isActive: isActive), timing: timing)
        }
    }

    private func timingStatus(_ label: String, timing: TripWaypointTiming) -> some View {
        Text(label)
            .fontWeight(.semibold)
            .foregroundStyle(timingTextColor(timing))
    }

    private func timingTextColor(_ timing: TripWaypointTiming) -> Color {
        let dark = colorScheme == .dark
        // Text needs stronger contrast against list backgrounds than the map dots.
        switch timing {
        case .onTime:
            return dark ? Color(red: 0.51, green: 0.86, blue: 0.63) : Color(red: 0.09, green: 0.38, blue: 0.22)
        case .early:
            return dark ? Color(red: 0.55, green: 0.74, blue: 1.00) : Color(red: 0.09, green: 0.30, blue: 0.65)
        case .late:
            return dark ? Color(red: 1.00, green: 0.61, blue: 0.59) : Color(red: 0.65, green: 0.15, blue: 0.13)
        case .skipped, .unconfirmed:
            return dark ? Color(red: 0.73, green: 0.76, blue: 0.79) : Color(red: 0.32, green: 0.35, blue: 0.40)
        }
    }

    private func visitLabel(_ status: String, isActive: Bool) -> String {
        switch status {
        case "skipped": String(localized: "Skipped")
        case "not_reached": String(localized: "Not reached")
        case "pending" where isActive: String(localized: "Pending")
        default: String(localized: "Unconfirmed")
        }
    }

    private func interruptionReason(_ reason: String?) -> String? {
        switch reason {
        case "location_denied": String(localized: "Location permission was denied.")
        case "location_unavailable": String(localized: "Location was unavailable.")
        case "location_stream_ended": String(localized: "Location updates ended.")
        default: nil
        }
    }

    private func scheduleDifference(_ seconds: TimeInterval) -> String {
        let minutes = (abs(seconds) / 60).rounded()
        guard minutes >= 1 else { return String(localized: "On time") }
        let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return seconds > 0 ? String(localized: "\(duration) late") : String(localized: "\(duration) early")
    }
}

private struct TripOutcomeLabel: View {
    let status: TripHistoryStatus

    private var icon: String {
        switch status {
        case .completed: "checkmark.circle"
        case .endedEarly: "stop.circle"
        case .interrupted: "exclamationmark.circle"
        case .inProgress: "clock"
        case .endNotRecorded: "questionmark.circle"
        }
    }

    var body: some View {
        Label(status.localizedTitle, systemImage: icon)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(status == .completed ? Color.green : Color.secondary)
    }
}

func tripMapMarker(_ entry: TripDetailWaypoint, clustered: Bool, isSelected: Bool = false) -> some View {
    ZStack {
        if isSelected {
            Circle().strokeBorder(.white, lineWidth: 4).frame(width: 25, height: 25)
            Circle().strokeBorder(Color.primary, lineWidth: 1.5).frame(width: 26, height: 26)
        }
        switch entry.kind {
        case .origin, .destination:
            Image(systemName: entry.kind == .origin ? "play.fill" : "flag.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 17, height: 17)
                .background(.black, in: Circle())
        case .intermediate:
            tripTimingDot(entry.timing, size: isSelected ? 13 : 9)
        }
    }
    .frame(width: clustered ? 27 : 36, height: 36)
    .contentShape(Rectangle())
}

struct TripTimingLegendEntries: View {
    var body: some View {
        ForEach(TripWaypointTiming.allCases, id: \.self) { timing in
            HStack(spacing: 4) {
                tripTimingDot(timing, size: 9)
                Text(timing.localizedTitle)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private func tripTimingDot(_ timing: TripWaypointTiming, size: CGFloat) -> some View {
    let color: Color
    switch timing {
    case .onTime: color = .green
    case .early: color = .blue
    case .late: color = .red
    case .skipped: color = .gray
    case .unconfirmed: color = .white
    }
    return Circle().fill(color)
        .overlay { Circle().strokeBorder(timing == .unconfirmed ? Color.secondary : .white, lineWidth: 1) }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
}

private func tripDuration(from start: Date, to end: Date) -> String {
    tripDuration(end.timeIntervalSince(start))
}

func tripDuration(_ duration: TimeInterval) -> String {
    let seconds = max(0, duration)
    let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
    return Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated))
}
