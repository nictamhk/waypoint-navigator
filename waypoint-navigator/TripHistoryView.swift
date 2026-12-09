import MapKit
import NavigationCore
import SwiftUI

struct TripHistoryView: View {
    private enum Period: String, CaseIterable, Identifiable {
        case all = "Any date"
        case week = "Past 7 days"
        case month = "Past 30 days"

        var id: Self { self }

        var start: Date? {
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: .now)
            switch self {
            case .all: return nil
            case .week: return calendar.date(byAdding: .day, value: -6, to: today)
            case .month: return calendar.date(byAdding: .day, value: -29, to: today)
            }
        }
    }

    private struct Filters: Equatable {
        var routeID: UUID?
        var period = Period.all
        var status: TripHistoryStatus?
    }

    let navigation: AppNavigation
    let request: TripHistoryRequest
    @Environment(\.dismiss) private var dismiss
    @State private var filters: Filters
    @State private var routes: [TripHistoryRoute] = []
    @State private var trips: [TripHistorySummary] = []
    @State private var hasMore = false
    @State private var loaded = false
    @State private var loadError: String?
    @State private var tripPendingDeletion: TripHistorySummary?

    init(navigation: AppNavigation, request: TripHistoryRequest) {
        self.navigation = navigation
        self.request = request
        _filters = State(initialValue: Filters(routeID: request.route?.id))
    }

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    ProgressView()
                } else if trips.isEmpty {
                    if let loadError {
                        ContentUnavailableView("Trip history unavailable", systemImage: "exclamationmark.triangle",
                                               description: Text(loadError))
                        Button("Retry") { reload() }
                    } else if filters == Filters() {
                        ContentUnavailableView("No trips yet", systemImage: "clock.arrow.circlepath",
                                               description: Text("Your recorded drives will appear here."))
                    } else {
                        ContentUnavailableView("No matching trips", systemImage: "line.3.horizontal.decrease")
                        Button("Clear filters") { filters = Filters() }
                    }
                } else {
                    ForEach(groupedDays, id: \.day) { group in
                        Section {
                            ForEach(group.trips) { trip in
                                NavigationLink {
                                    TripHistoryDetailView(navigation: navigation, id: trip.id, onDeletion: reload)
                                } label: {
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
            .safeAreaInset(edge: .top, spacing: 0) {
                filterBar
            }
            .navigationTitle("Trip History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: filters) { reload() }
            .onChange(of: navigation.activeHistoryTripID) { _, _ in reload() }
            .refreshable { reload() }
            .modifier(ConfirmTripDeletion(trip: $tripPendingDeletion, navigation: navigation, onDeletion: reload))
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                filterMenu(routes.first { $0.id == filters.routeID }?.label ?? requestLabel ?? "All routes",
                           active: filters.routeID != nil) {
                    Picker("Route", selection: $filters.routeID) {
                        Text("All routes").tag(nil as UUID?)
                        ForEach(routes) { route in
                            Text(route.label.isEmpty ? "Unnamed route" : route.label).tag(Optional(route.id))
                        }
                    }
                }
                filterMenu(filters.period.rawValue, active: filters.period != .all) {
                    Picker("Date", selection: $filters.period) {
                        ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                filterMenu(filters.status?.rawValue ?? "Any outcome", active: filters.status != nil) {
                    Picker("Outcome", selection: $filters.status) {
                        Text("Any outcome").tag(nil as TripHistoryStatus?)
                        ForEach(TripHistoryStatus.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .background(.bar)
    }

    private var requestLabel: String? {
        guard let route = request.route, filters.routeID == route.id else { return nil }
        return route.label.isEmpty ? "Unnamed route" : route.label
    }

    private func filterMenu<Content: View>(_ title: String, active: Bool,
                                          @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            Label(title, systemImage: "chevron.down")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(active ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.10), in: Capsule())
        }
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if !trip.number.isEmpty { RouteNumberChip(number: trip.number, color: trip.color) }
                Text(trip.name.isEmpty ? trip.destination ?? "Drive" : trip.name)
                    .font(.headline)
            }
            if let destination = trip.destination, !trip.name.isEmpty, destination != trip.name {
                Text("Toward \(destination)").font(.subheadline)
            }
            HStack {
                Text(trip.startedAt, style: .time)
                if let end = trip.endedAt { Text("· \(tripDuration(from: trip.startedAt, to: end))") }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            TripOutcomeLabel(status: trip.status(activeTripID: navigation.activeHistoryTripID))
        }
        .padding(.vertical, 3)
    }

    private func reload() {
        trips = []
        hasMore = false
        loadError = nil
        defer { loaded = true }
        let selected = routes.first { $0.id == filters.routeID }
        do {
            routes = try TripHistoryStore.local.routes()
            for route in [request.route, selected].compactMap({ $0 }) {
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
                                                        status: filters.status, activeTripID: navigation.activeHistoryTripID,
                                                        after: trip)
            hasMore = page.count > TripHistoryStore.pageSize
            trips.append(contentsOf: page.prefix(TripHistoryStore.pageSize))
        } catch {
            loadError = error.localizedDescription
        }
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

private struct TripDetailWaypoint: Identifiable {
    enum Kind { case origin, intermediate, destination }

    let id: Int
    let waypoint: Waypoint?
    let visit: TripHistoryDetail.Visit?
    let kind: Kind

    var title: String {
        if let name = visit?.name ?? waypoint?.name.historyDisplayName, !name.isEmpty { return name }
        switch kind {
        case .origin: return "Origin"
        case .destination: return "Destination"
        case .intermediate: return "Waypoint \(id + 1)"
        }
    }

    var timing: TripWaypointTiming { TripWaypointTiming(visit: visit) }
}

private struct TripHistoryDetailView: View {
    let navigation: AppNavigation
    let id: UUID
    let onDeletion: () -> Void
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
        .toolbar {
            if let trip = detail?.summary, trip.id != navigation.activeHistoryTripID {
                ToolbarItem(placement: .primaryAction) {
                    Menu("Trip actions", systemImage: "ellipsis.circle") {
                        Button("Delete Trip", systemImage: "trash", role: .destructive) { tripPendingDeletion = trip }
                    }
                }
            }
        }
        .modifier(ConfirmTripDeletion(trip: $tripPendingDeletion, navigation: navigation) {
            dismiss()
            onDeletion()
        })
        .task(id: navigation.activeHistoryTripID) { reload() }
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

    private struct MapWaypoints: Identifiable {
        let id: GeoCoordinate
        let entries: [TripDetailWaypoint]
    }

    private var mapWaypoints: [MapWaypoints] {
        // Put dots for repeated visits next to one another so each stays tappable.
        let grouped = Dictionary(grouping: waypoints.filter { entry in
            guard let coordinate = entry.waypoint?.coordinate.clCoordinate else { return false }
            return CLLocationCoordinate2DIsValid(coordinate)
        }) { $0.waypoint?.coordinate }
        return grouped.compactMap { key, entries in
            key.map { MapWaypoints(id: $0, entries: entries) }
        }.sorted { ($0.entries.first?.id ?? 0) < ($1.entries.first?.id ?? 0) }
    }

    private func reload() {
        do {
            detail = try TripHistoryStore.local.detail(id: id)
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
                Text(trip.name.isEmpty ? "Drive" : trip.name)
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
                                    mapMarker(entry, clustered: group.entries.count > 1)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(entry.title)
                                .accessibilityValue(entry.timing.rawValue)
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

    private func mapMarker(_ entry: TripDetailWaypoint, clustered: Bool) -> some View {
        let isSelected = selectedWaypointID == entry.id
        return ZStack {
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
                timingDot(entry.timing, size: isSelected ? 13 : 9)
            }
        }
        .frame(width: clustered ? 27 : 36, height: 36)
        .contentShape(Rectangle())
    }

    private var timingLegend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 11) { legendEntries }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)], alignment: .leading) {
                legendEntries
            }
        }
        .font(.caption2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Waypoint timing legend")
    }

    private var legendEntries: some View {
        ForEach(TripWaypointTiming.allCases, id: \.self) { timing in
            HStack(spacing: 4) {
                timingDot(timing, size: 9)
                Text(timing.rawValue)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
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
                timingDot(timing, size: 10).padding(.top, 5)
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

    private func timingDot(_ timing: TripWaypointTiming, size: CGFloat) -> some View {
        let color: Color
        switch timing {
        case .onTime: color = .green
        case .early: color = .blue
        case .late: color = .red
        case .skipped: color = .gray
        case .unconfirmed: color = .white
        }
        return Circle()
            .fill(color)
            .overlay {
                Circle().strokeBorder(timing == .unconfirmed ? Color.secondary : .white, lineWidth: 1)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private func visitLabel(_ status: String, isActive: Bool) -> String {
        switch status {
        case "skipped": "Skipped"
        case "not_reached": "Not reached"
        case "pending" where isActive: "Pending"
        default: "Unconfirmed"
        }
    }

    private func interruptionReason(_ reason: String?) -> String? {
        switch reason {
        case "location_denied": "Location permission was denied."
        case "location_unavailable": "Location was unavailable."
        case "location_stream_ended": "Location updates ended."
        default: nil
        }
    }

    private func scheduleDifference(_ seconds: TimeInterval) -> String {
        let minutes = (abs(seconds) / 60).rounded()
        guard minutes >= 1 else { return "On time" }
        let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return seconds > 0 ? "\(duration) late" : "\(duration) early"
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
        Label(status.rawValue, systemImage: icon)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(status == .completed ? Color.green : Color.secondary)
    }
}

private func tripDuration(from start: Date, to end: Date) -> String {
    tripDuration(end.timeIntervalSince(start))
}

private func tripDuration(_ duration: TimeInterval) -> String {
    let seconds = max(0, duration)
    let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
    return Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated))
}
