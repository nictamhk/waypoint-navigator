import CoreLocation
import Foundation
import NavigationCore
import SwiftUI

struct PassengerPanel: View {
    let snapshot: RouteSnapshot
    let session: DriveSessionModel
    let progress: Double?
    let deviation: TimeInterval?
    let referenceTime: Date?
    let language: String
    private var isFrench: Bool { language == "fr" }
    let isOffRoute: Bool
    let hasProvisionalNextStop: Bool
    let interchange: [UUID: [SavedRoute]]
    var isPreview = false
    var previewStopLimit = 2

    @State private var weather: PassengerWeather?

    var body: some View {
        if session.state == .arrived {
            VStack(alignment: .leading, spacing: 8) {
                Label(isFrench ? "Terminus atteint" : "Destination reached", systemImage: "flag.checkered")
                    .font(.title.bold())
                if let name = snapshot.waypoints.last.flatMap({ session.displayName($0, language: language) }) {
                    Text(name).font(.title2)
                }
                if let id = snapshot.waypoints.last?.id { connectingRoutes(at: id) }
                if let arrivedAt = session.arrivedAt {
                    Text(arrivalTime(arrivedAt, atDestination: true))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            tripTimeline
        }
    }

    @ViewBuilder private var tripTimeline: some View {
        if isPreview {
            timelineContent
        } else {
            GeometryReader { viewport in
                ScrollView {
                    timelineContent
                        .frame(minHeight: viewport.size.height, alignment: .top)
                        .padding(.horizontal)
                }
            }
            .task { await refreshWeather() }
        }
    }

    private var timelineContent: some View {
        let stopover = session.stopoverDeparture == nil ? nil : session.activeStopover
        let upcoming = snapshot.stops.filter {
            let ahead = $0.chainage > (progress ?? 0) + 1
            let awaitingArrival = $0.index == snapshot.waypoints.count - 1 && session.isDriving
            return $0.index > 0 && $0.id != stopover?.id
                && (ahead || awaitingArrival) && !session.skippedStopIDs.contains($0.id)
        }
        let firstThree = Array(upcoming.prefix(3))
        let visible = isPreview ? Array(upcoming.prefix(previewStopLimit))
            : (upcoming.count > 3 ? firstThree + upcoming.suffix(1) : firstThree)
        return VStack(alignment: .leading, spacing: isPreview ? 5 : 12) {
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                HStack(alignment: .firstTextBaseline) {
                    dateLabel(clock.date)
                    Spacer(minLength: 8)
                    if let speed = vehicleSpeed {
                        HStack(spacing: 4) {
                            Image(systemName: "speedometer")
                            Text(speed)
                        }
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .accessibilityElement(children: .combine)
                    }
                    if let weather = isPreview ? PassengerWeather(temperature: "18°C", symbol: "cloud.sun.fill") : weather {
                        HStack(spacing: 4) {
                            Image(systemName: weather.symbol)
                            Text(weather.temperature)
                        }
                        .font((isPreview ? Font.caption : .subheadline).weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if let stopover, let departure = session.stopoverDeparture {
                stopoverCard(stopover, departure: departure)
            }
            if visible.isEmpty && stopover == nil {
                Text("Terminus reached").font(.title.bold())
            } else if !visible.isEmpty {
                VStack(alignment: .leading, spacing: isPreview ? 4 : 8) {
                    ForEach(visible) { stop in
                        if stop.id != visible.first?.id {
                            connector(omittedStops: !isPreview && stop.id == visible.last?.id ? upcoming.count - visible.count : 0)
                        }
                        stopRow(stop, next: stop.id == visible.first?.id)
                    }
                }
                .padding(.all, isPreview ? 8 : nil)
                .background(.background, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func stopoverCard(_ stop: StopPlan, departure: Date) -> some View {
        let name = session.displayName(snapshot.waypoints[stop.index], language: language)
        return VStack(alignment: .leading, spacing: 4) {
            Text(isFrench ? "Escale" : "Layover").font(.subheadline.bold()).foregroundStyle(.tint)
            if let name { Text(name).font(.title2.bold()) }
            connectingRoutes(at: stop.id)
            HStack {
                Text(isFrench ? "Départ dans" : "Departs in")
                StopoverCountdown(departure: departure)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.title2.bold())
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    /// A long connector fills spare height only when the timeline elides stops.
    private func connector(omittedStops: Int) -> some View {
        Canvas { context, size in
            let x = size.width / 2
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: size.height))
            let count = omittedStops > 0 ? max(3, Int(size.height / 24)) : 2
            for index in 1...count {
                let y = size.height * CGFloat(index) / CGFloat(count)
                path.move(to: CGPoint(x: x - 4, y: y - 4))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + 4, y: y - 4))
            }
            context.stroke(path, with: .color(.accentColor), lineWidth: 2)
        }
        .frame(width: 20)
        .frame(minHeight: omittedStops > 0 ? 64 : (isPreview ? 13 : 24),
               maxHeight: omittedStops > 0 ? .infinity : (isPreview ? 13 : 24))
        .accessibilityHidden(true)
    }

    private func dateLabel(_ date: Date) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "clock")
            Text(date.formatted(date: .omitted, time: .shortened))
                .font((isPreview ? Font.caption : .headline).weight(.bold))
                .monospacedDigit()
        }
    }

    @MainActor private func refreshWeather() async {
        while !Task.isCancelled {
            if let coordinate = session.rawFix?.coordinate ?? snapshot.waypoints.first?.coordinate,
               var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast") {
                components.queryItems = [
                    URLQueryItem(name: "latitude", value: String(coordinate.latitude)),
                    URLQueryItem(name: "longitude", value: String(coordinate.longitude)),
                    URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
                    URLQueryItem(name: "temperature_unit", value: "celsius"),
                    URLQueryItem(name: "timezone", value: "auto")
                ]
                if let url = components.url {
                    do {
                        let (data, _) = try await URLSession.shared.data(from: url)
                        let response = try JSONDecoder().decode(OpenMeteoResponse.self, from: data)
                        weather = PassengerWeather(
                            temperature: "\(Int(response.current.temperature.rounded()))°C",
                            symbol: Self.symbol(for: response.current.weatherCode)
                        )
                    } catch {
                        weather = nil
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(600)) }
            catch { return }
        }
    }

    private static func symbol(for code: Int) -> String {
        switch code {
        case 0: "sun.max.fill"
        case 1, 2: "cloud.sun.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...67, 80...82: "cloud.drizzle.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }

    private func stopRow(_ stop: StopPlan, next: Bool) -> some View {
        let terminus = stop.index == snapshot.waypoints.count - 1
        let font: Font = next ? (isPreview ? .title3.bold() : .largeTitle.bold())
            : (terminus ? (isPreview ? .headline : .title2.bold()) : .body)
        let adjustment = deviation ?? 0
        let baseline = session.calibratedArrival(stop.baselineArrival)
        let adjusted = baseline.addingTimeInterval(adjustment)
        let changed = abs(adjustment) >= 30
        let tint: Color = changed ? (adjustment > 0 ? .red : .blue) : .primary
        return VStack(alignment: .leading, spacing: isPreview ? 2 : 4) {
            if next {
                Text(nextStopLabel)
                    .font((isPreview ? Font.caption2 : .subheadline).bold()).foregroundStyle(.tint)
                    .padding(.leading, 28)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "circle.inset.filled").frame(width: 20).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.displayName(snapshot.waypoints[stop.index], language: language)
                         ?? (isFrench ? "Arrêt" : "Stop")).font(font)
                        .lineLimit(next ? 4 : nil)
                        .fixedSize(horizontal: false, vertical: next)
                    connectingRoutes(at: stop.id)
                }
                Spacer(minLength: 0)
                if next && isOffRoute {
                    Text("—")
                        .accessibilityLabel(isFrench ? "Estimation suspendue jusqu’au retour sur le circuit" : "Estimate paused until route rejoined")
                } else if let referenceTime, deviation != nil {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(minutes(adjusted, from: referenceTime))
                            .font(isPreview ? .subheadline.bold() : (next ? .title.bold() : .headline.bold())).foregroundStyle(tint)
                        if changed {
                            Text(minutes(baseline, from: referenceTime))
                                .strikethrough().foregroundStyle(.secondary).font(.caption)
                        }
                    }
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text("—").accessibilityLabel("Estimate unavailable")
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                if terminus { Text("Terminus").font(.caption.bold()) }
                if next && isOffRoute {
                    Text("ETA —")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if next || terminus {
                    let scheduledTime = arrivalTime(baseline, atDestination: terminus)
                    if changed {
                        Text("ETA \(scheduledTime)")
                            .strikethrough().font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(deviation == nil
                         ? "Scheduled \(scheduledTime)"
                         : "ETA \(arrivalTime(adjusted, atDestination: terminus))")
                        .font(isPreview ? .caption.weight(.semibold) : (next ? .title2.bold() : .headline)).foregroundStyle(tint)
                }
            }
            .padding(.leading, 28)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func connectingRoutes(at id: UUID) -> some View {
        if let routes = interchange[id], !routes.isEmpty {
            StopRouteChips(routes: routes)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(isFrench ? "Correspondances" : "Connecting routes")
                .accessibilityValue(routes.map(\.routeNumber).joined(separator: ", "))
        }
    }

    private func arrivalTime(_ date: Date, atDestination: Bool) -> String {
        if atDestination {
            return DestinationETATime.format(date, in: session.destinationTimeZone, relativeTo: session.originTimeZone)
        }
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func minutes(_ arrival: Date, from reference: Date) -> String {
        String(localized: "\(Int(max(0, arrival.timeIntervalSince(reference) / 60).rounded())) min")
    }

    private var nextStopLabel: String {
        if isOffRoute {
            if hasProvisionalNextStop {
                return isFrench ? "PROCHAIN ARRÊT SI REJOINT" : String(localized: "NEXT IF REJOINING HERE")
            }
            return isFrench ? "DERNIER PROCHAIN ARRÊT CONFIRMÉ" : String(localized: "LAST CONFIRMED NEXT STOP")
        }
        if isPreview { return String(localized: "NEXT STOP") }
        return isFrench ? "PROCHAIN ARRÊT" : String(localized: "NEXT STOP")
    }

    private var vehicleSpeed: String? {
        if isPreview { return "32 km/h" }
        guard session.signal == .good,
              let observation = session.latest,
              observation.signal == .good,
              observation.verdict == .good,
              let speed = observation.fix.speed,
              speed.isFinite, (0...70).contains(speed),
              let accuracy = observation.fix.speedAccuracy,
              accuracy.isFinite, (0...2).contains(accuracy) else { return nil }
        return String(localized: "\(Int((speed * 3.6).rounded())) km/h")
    }
}

private struct PassengerWeather {
    let temperature: String
    let symbol: String
}

private struct OpenMeteoResponse: Decodable {
    struct Current: Decodable {
        let temperature: Double
        let weatherCode: Int

        enum CodingKeys: String, CodingKey {
            case temperature = "temperature_2m"
            case weatherCode = "weather_code"
        }
    }

    let current: Current
}
