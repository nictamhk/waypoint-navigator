import CoreLocation
import NavigationCore
import SwiftUI
#if ENABLE_APPLE_WEATHER
import WeatherKit
#endif

struct PassengerPanel: View {
    let snapshot: RouteSnapshot
    let session: DriveSessionModel
    let progress: Double?
    let deviation: TimeInterval?
    let referenceTime: Date?

    #if ENABLE_APPLE_WEATHER
    @State private var weather: CurrentWeather?
    @State private var attribution: WeatherAttribution?
    @State private var fetching = true
    #endif

    var body: some View {
        let upcoming = snapshot.stops.filter {
            $0.index > 0 && $0.chainage > (progress ?? 0) + 1 && !session.skippedStopIDs.contains($0.id)
        }
        let firstThree = Array(upcoming.prefix(3))
        let visible = upcoming.count > 3 ? firstThree + upcoming.suffix(1) : firstThree
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TimelineView(.periodic(from: .now, by: 60)) { clock in
                        #if ENABLE_APPLE_WEATHER
                        ViewThatFits(in: .horizontal) {
                            HStack { weatherLabel; Spacer(); dateLabel(clock.date) }
                            VStack(alignment: .leading) { weatherLabel; dateLabel(clock.date) }
                        }
                        .font(.subheadline)
                        #else
                        dateLabel(clock.date).font(.subheadline)
                        #endif
                    }
                    if visible.isEmpty {
                        Text("Terminus reached").font(.title.bold())
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(visible) { stop in
                                if stop.id != visible.first?.id {
                                    connector(omittedStops: stop.id == visible.last?.id ? upcoming.count - visible.count : 0)
                                }
                                stopRow(stop, next: stop.id == visible.first?.id)
                            }
                        }
                        .padding()
                        .background(.background, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .frame(minHeight: viewport.size.height, alignment: .top)
                .padding(.horizontal)
            }
        }
        #if ENABLE_APPLE_WEATHER
        .task { await refreshWeather() }
        #endif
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
        .frame(minHeight: omittedStops > 0 ? 64 : 24, maxHeight: omittedStops > 0 ? .infinity : 24)
        .accessibilityHidden(true)
    }

    private func dateLabel(_ date: Date) -> some View {
        Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
    }

    #if ENABLE_APPLE_WEATHER
    @ViewBuilder private var weatherLabel: some View {
        if let weather {
            HStack(spacing: 4) {
                Image(systemName: weather.symbolName).symbolRenderingMode(.multicolor)
                Text(weather.temperature.formatted(.measurement(width: .narrow, usage: .weather)))
                Text(weather.condition.description)
                if let attribution {
                    Link(destination: attribution.legalPageURL) { Image(systemName: "info.circle") }
                        .accessibilityLabel("Weather data sources")
                }
            }
        } else {
            Text(fetching ? "Loading weather…" : "Weather unavailable").foregroundStyle(.secondary)
        }
    }

    @MainActor private func refreshWeather() async {
        while !Task.isCancelled {
            guard let coordinate = session.rawFix?.coordinate ?? snapshot.waypoints.first?.coordinate else { return }
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            do {
                let service = WeatherService.shared
                let current = try await service.weather(for: location, including: .current)
                let credit = try await service.attribution
                try Task.checkCancellation()
                weather = current
                attribution = credit
            } catch {
                guard !Task.isCancelled else { return }
                weather = nil
            }
            fetching = false
            do { try await Task.sleep(for: .seconds(weather == nil ? 60 : 600)) }
            catch { return }
        }
    }

    #endif

    private func stopRow(_ stop: StopPlan, next: Bool) -> some View {
        let terminus = stop.index == snapshot.waypoints.count - 1
        let font: Font = next ? .largeTitle.bold() : (terminus ? .title2.bold() : .body)
        let adjustment = deviation ?? 0
        let adjusted = stop.baselineArrival.addingTimeInterval(adjustment)
        let changed = abs(adjustment) >= 30
        let tint: Color = changed ? (adjustment > 0 ? .red : .blue) : .primary
        return VStack(alignment: .leading, spacing: 4) {
            if next {
                Text("NEXT STOP").font(.caption.bold()).foregroundStyle(.tint)
                    .padding(.leading, 28)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "circle.inset.filled").frame(width: 20).foregroundStyle(.tint)
                Text(snapshot.waypoints[stop.index].name.resolved(preferring: ["en"]) ?? "Stop").font(font)
                Spacer(minLength: 0)
                if let referenceTime, deviation != nil {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(minutes(adjusted, from: referenceTime))
                            .font(next ? .title.bold() : .headline.bold()).foregroundStyle(tint)
                        if changed {
                            Text(minutes(stop.baselineArrival, from: referenceTime))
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
                if next || terminus {
                    if changed {
                        Text("ETA \(stop.baselineArrival.formatted(date: .omitted, time: .shortened))")
                            .strikethrough().font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(deviation == nil
                         ? "Scheduled \(stop.baselineArrival.formatted(date: .omitted, time: .shortened))"
                         : "ETA \(adjusted.formatted(date: .omitted, time: .shortened))")
                        .font(next ? .title2.bold() : .headline).foregroundStyle(tint)
                }
            }
            .padding(.leading, 28)
        }
        .accessibilityElement(children: .combine)
    }

    private func minutes(_ arrival: Date, from reference: Date) -> String {
        "\(Int(max(0, arrival.timeIntervalSince(reference) / 60).rounded())) min"
    }
}
