import NavigationCore
import SwiftUI

struct OnboardingDriveDemo: View {
    @Binding var soundEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var usesVoiceOver
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var trip = SampleTrip()
    @State private var session = DriveSessionModel()
    @State private var playback = AudioPlaybackController()
    @State private var stop = 1
    @State private var segmentStarted = Date.now
    @State private var playbackFailed = false

    private static let segmentDuration = 8.0 / 1.2
    private var animatesDrive: Bool { scenePhase == .active && !reduceMotion && !usesVoiceOver }

    private var language: AnnouncementLanguage {
        switch locale.language.languageCode?.identifier {
        case "fr": .fr
        case "zh", "yue": .yue
        default: .en
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        OnboardingHeading("Follow the Drive", symbol: "bus.fill",
                                          description: "Hear the next stop announced automatically as you drive.")
                            .font(.subheadline)
                        if viewport.size.width >= 620 && !dynamicTypeSize.isAccessibilitySize {
                            HStack(alignment: .top, spacing: 12) {
                                passengerPreview(upcomingStops: 2)
                                carPlayPreview
                            }
                        } else {
                            let hasRoomForTwoStops = viewport.size.height >= 460 && !dynamicTypeSize.isAccessibilitySize
                            passengerPreview(upcomingStops: hasRoomForTwoStops ? 2 : 1)
                            carPlayPreview
                        }
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                }
            }
            VStack(spacing: 0) {
                vehicleProgress
                HStack {
                    nextStopButton
                    Spacer()
                    soundToggle
                }
            }
            .frame(maxWidth: 640)
            .padding(.horizontal, 20)
        }
        .task(id: scenePhase) {
            if scenePhase == .active, soundEnabled { playAnnouncement() }
        }
        .task(id: animatesDrive) {
            guard animatesDrive else { return }
            segmentStarted = .now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.segmentDuration)) } catch { return }
                guard !Task.isCancelled else { return }
                advance()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { playback.stop() }
        }
        .onChange(of: soundEnabled) { _, enabled in
            if enabled { playAnnouncement() } else { playback.stop() }
        }
        .onDisappear { playback.stop() }
        .alert("Could Not Play the Sample", isPresented: $playbackFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func passengerPreview(upcomingStops: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Passenger View", systemImage: "display").font(.subheadline.weight(.semibold))
            PassengerPanel(snapshot: trip.snapshot, session: session, progress: trip.progress(before: stop),
                           deviation: 0, referenceTime: trip.referenceTime(at: stop, started: segmentStarted),
                           language: language.rawValue, isOffRoute: false, hasProvisionalNextStop: false,
                           interchange: trip.interchange, isPreview: true, previewStopLimit: upcomingStops)
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .environment(\.colorScheme, .dark)
        }
    }

    private var carPlayPreview: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("CarPlay", systemImage: "car.side.fill").font(.subheadline.weight(.semibold))
            carPlayScreen
        }
    }

    private var carPlayScreen: some View {
        HStack(spacing: 10) {
            VStack(spacing: 12) {
                Image(systemName: "location.fill").foregroundStyle(.blue)
                Image(systemName: "music.note").foregroundStyle(.pink)
                Image(systemName: "square.grid.2x2.fill").foregroundStyle(.secondary)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 5)
            .accessibilityHidden(true)
            DriveActivityCard(attributes: trip.attributes, state: trip.activity(at: stop, started: segmentStarted),
                              isStale: false, small: true)
                .padding(9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 21)
                .fill(Color(white: 0.08))
                .strokeBorder(.white.opacity(0.25), lineWidth: 2)
        }
        .environment(\.colorScheme, .dark)
    }

    private var nextStopButton: some View {
        Button("Next Sample Stop", systemImage: "arrow.forward", action: advance)
            .font(.caption.weight(.semibold))
            .frame(minHeight: 44)
    }

    private var soundToggle: some View {
        Toggle(isOn: $soundEnabled) {
            Label("Play Sample Announcements", systemImage: soundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .labelStyle(.iconOnly)
                .font(.caption.weight(.semibold))
                .foregroundStyle(soundEnabled ? .mint : .white.opacity(0.85))
                .frame(width: 28, height: 25)
                .background(.black.opacity(0.2), in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .toggleStyle(.button)
        .buttonStyle(.plain)
    }

    private var vehicleProgress: some View {
        TimelineView(.animation(minimumInterval: 0.05, paused: !animatesDrive)) { time in
            let fraction = animatesDrive ? min(1, max(0, time.date.timeIntervalSince(segmentStarted) / Self.segmentDuration)) : 0
            let count = trip.snapshot.stops.count
            GeometryReader { geometry in
                let width = max(0, geometry.size.width - 24)
                let travelled = width * (Double(stop - 1) + fraction) / Double(count - 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.4)).frame(width: width, height: 3).offset(x: 12)
                    Capsule().fill(.mint).frame(width: travelled, height: 3).offset(x: 12)
                    ForEach(0..<count, id: \.self) { index in
                        Circle().fill(.white).frame(width: 7, height: 7)
                            .offset(x: 8.5 + width * CGFloat(index) / CGFloat(count - 1))
                    }
                    Image(systemName: "bus.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(width: 24, height: 24)
                        .background(.mint, in: Circle())
                        .offset(x: travelled)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(height: 26)
        .accessibilityHidden(true)
    }

    private func advance() {
        stop = stop % (trip.snapshot.stops.count - 1) + 1
        segmentStarted = .now
        if soundEnabled { playAnnouncement() }
    }

    private func playAnnouncement() {
        let sampleStop = trip.snapshot.waypoints[stop].name.values["default"] ?? ""
        let next = AnnouncementMessage.next
        let speech = next.render(next.defaultTemplate(language: language.rawValue), values: ["stop": sampleStop])
        playback.stop()
        do {
            try playback.play([SpeechPart(text: speech, voice: language.voice)]) { _ in playback.releaseAudio() }
        } catch {
            soundEnabled = false
            playbackFailed = true
        }
    }

    private struct SampleTrip {
        let snapshot: RouteSnapshot
        let attributes: DriveActivityAttributes
        let interchange: [UUID: [SavedRoute]]
        private static let minutesBetweenStops = 3.0

        init() {
            let names = [String(localized: "Harbourfront"), String(localized: "Market Square"), String(localized: "Central Station")]
            let origin = GeoCoordinate(latitude: 45, longitude: -75)
            let departure = Date.now
            let waypoints = (0...names.count).map { index in
                Waypoint(coordinate: origin.offset(eastMeters: Double(index * 600), northMeters: 0),
                         name: LocalizedText(index == 0 ? "" : names[index - 1], language: "default"),
                         source: index == 0 ? .origin : (index == names.count ? .destination : .generated))
            }
            let geometry = RouteGeometry(vertices: waypoints.map(\.coordinate), legEndVertexIndices: Array(1...names.count))
            let stops = waypoints.enumerated().map { index, waypoint in
                let offset = Double(index) * Self.minutesBetweenStops * 60
                return StopPlan(waypointID: waypoint.id, index: index, chainage: geometry.cumulativeDistance[index],
                                baselineOffset: offset, baselineArrival: departure.addingTimeInterval(offset))
            }
            snapshot = RouteSnapshot(plannedDeparture: departure, waypoints: waypoints, legs: [], geometry: geometry,
                                     stops: stops, warnings: [])
            attributes = DriveActivityAttributes(sessionID: UUID(), routeID: nil, routeNumber: "12",
                                                 routeName: String(localized: "Harbourfront"), destination: names[2],
                                                 red: 0.04, green: 0.42, blue: 0.77)
            let green = SavedRouteColor(red: 0.08, green: 0.52, blue: 0.31, alpha: 1)
            let orange = SavedRouteColor(red: 0.92, green: 0.55, blue: 0.10, alpha: 1)
            let connector = SavedRoute(routeNumber: "7", name: "", color: green, waypoints: [], polyline: [])
            let express = SavedRoute(routeNumber: "24", name: "", color: orange, waypoints: [], polyline: [])
            interchange = [stops[1].id: [connector], stops[2].id: [connector, express], stops[3].id: [express]]
        }

        func progress(before stop: Int) -> Double { snapshot.stops[stop - 1].chainage }

        func referenceTime(at stop: Int, started: Date) -> Date {
            snapshot.stops[stop - 1].baselineArrival.addingTimeInterval(max(0, Date.now.timeIntervalSince(started)))
        }

        func activity(at stop: Int, started: Date) -> DriveActivityAttributes.ContentState {
            let next = snapshot.stops[stop]
            let connections = interchange[next.id]?.map {
                DriveActivityAttributes.ConnectionChip(number: $0.routeNumber, red: $0.color.red,
                                                       green: $0.color.green, blue: $0.color.blue)
            }
            let eta = started.addingTimeInterval(Self.minutesBetweenStops * 60)
            return .init(status: .onRoute, updated: started, totalStops: snapshot.stops.count - 1,
                         stopID: next.id, occurrence: stop, nextName: snapshot.waypoints[stop].name.values["default"],
                         connectingRoutes: connections, arrival: eta,
                         destinationArrival: eta.addingTimeInterval(Double(snapshot.stops.count - stop - 1) * Self.minutesBetweenStops * 60),
                         deviation: 0, progress: progress(before: stop) / snapshot.geometry.totalLength, speedKPH: 32)
        }
    }
}
