import SwiftUI

struct DriveActivityBadge: View {
    let attributes: DriveActivityAttributes
    var arrived = false
    var nameLocale: Locale? = nil

    var body: some View {
        Text(arrived ? "NA" : attributes.routeNumber.flatMap { $0.isEmpty ? nil : $0 } ?? routeLabel)
            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(.white)
            .background(arrived ? Color.gray : Color(red: attributes.red, green: attributes.green, blue: attributes.blue),
                        in: RoundedRectangle(cornerRadius: 4))
    }

    private var routeLabel: String {
        activityString("Route", locale: nameLocale)
    }
}

struct DriveActivityArrivedDestination: View {
    let destination: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Destination reached", systemImage: "flag.checkered")
                .font(.headline)
                .minimumScaleFactor(0.8)
            Text(destination).font(.caption).lineLimit(1)
        }
    }
}

struct DriveActivityMinutes: View {
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool
    var numberFont: Font = .headline.bold()
    var unitFont: Font = .caption2
    var body: some View {
        if let departure = state.stopoverDeparture {
            StopoverCountdown(departure: departure)
                .font(numberFont)
                .fixedSize(horizontal: true, vertical: false)
        } else if !isStale, !state.estimated, state.status != .held,
           let eta = state.arrival {
            DriveActivityMinuteCountdown(arrival: eta, numberFont: numberFont, unitFont: unitFont)
        } else if !isStale, state.status == .held, let eta = state.arrival {
            DriveActivityMinuteCountdown(arrival: eta, frozenAt: state.updated,
                            numberFont: numberFont, unitFont: unitFont)
                .accessibilityLabel("Last confirmed estimate")
        } else if !isStale, state.status == .offRoute {
            Text("—").accessibilityLabel("Next-stop countdown paused until route is rejoined")
        } else {
            Text("—").accessibilityLabel("Estimate unavailable")
        }
    }
}

struct DriveActivityMinuteCountdown: View {
    let arrival: Date
    var frozenAt: Date? = nil
    var numberFont: Font = .headline.bold()
    var unitFont: Font = .caption2

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            let reference = frozenAt ?? timeline.date
            let minutes = max(0, Int(ceil(arrival.timeIntervalSince(reference) / 60)))
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(minutes)")
                    .font(numberFont)
                    .monospacedDigit()
                Text("min")
                    .font(unitFont)
                    .fontWeight(.medium)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(minutes) min")
        }
    }
}

struct DriveActivityCard: View {
    @Environment(\.locale) private var interfaceLocale
    let attributes: DriveActivityAttributes
    let state: DriveActivityAttributes.ContentState
    let isStale: Bool
    let small: Bool
    private var delayed: Bool { !isStale && !state.estimated && (state.deviation ?? 0) >= 60 }
    private var nameLocale: Locale? { small ? state.compactNameLocale : nil }
    private var status: String {
        if isStale { return activityString("Stale · last known", locale: nameLocale) }
        if state.status == .held { return activityString("No GPS", locale: nameLocale) }
        if let nameLocale { return state.status.localizedTitle(in: nameLocale) }
        return state.status.localizedTitle
    }

    var body: some View {
        Group {
            if state.status == .arrived {
                ViewThatFits(in: .vertical) {
                    arrivedCard(showConnections: small)
                    arrivedCard(showConnections: false)
                }
            } else if small {
                ViewThatFits(in: .vertical) {
                    compactLayout(tight: false, showConnections: true)
                    compactLayout(tight: true, showConnections: true)
                    compactLayout(tight: false, showConnections: false)
                    compactLayout(tight: true, showConnections: false)
                }
                .environment(\.locale, nameLocale ?? interfaceLocale)
            } else {
                lockScreenCard
            }
        }
        .padding(small ? 3 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func arrivedCard(showConnections: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                DriveActivityBadge(attributes: attributes, arrived: true)
                Text("Out of Service").font(.caption.weight(.semibold))
            }
            DriveActivityArrivedDestination(destination: attributes.destination)
            if showConnections { connectionChips }
        }
    }

    private func compactLayout(tight: Bool, showConnections: Bool) -> some View {
        VStack(alignment: .leading, spacing: tight ? 0 : 1) {
            HStack(spacing: 3) {
                DriveActivityBadge(attributes: attributes, nameLocale: nameLocale)
                Text(tight && (isStale || state.status != .onRoute) ? status : attributes.routeName)
                    .font(.caption2).lineLimit(1)
            }
            HStack(alignment: .center, spacing: 4) {
                VStack(alignment: .leading, spacing: tight ? 0 : 1) {
                    Text(state.compactNextName ?? status)
                        .font(.headline.bold())
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if showConnections { connectionChips }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                DriveActivityMinutes(state: state, isStale: isStale, numberFont: tight ? .title3.bold() : .title2.bold())
                    .foregroundStyle(delayed ? Color.red : Color.primary)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
            compactDestination
            compactStatusAndDelay(tight: tight)
        }
    }

    @ViewBuilder private var connectionChips: some View {
        if let routes = state.connectingRoutes, !routes.isEmpty {
            ViewThatFits(in: .horizontal) {
                if routes.count >= 4 { connectionRow(routes.prefix(4)) }
                if routes.count >= 3 { connectionRow(routes.prefix(3)) }
                if routes.count >= 2 { connectionRow(routes.prefix(2)) }
                connectionRow(routes.prefix(1))
                Color.clear.frame(width: 0, height: 0)
            }
        }
    }

    private func connectionRow(_ routes: ArraySlice<DriveActivityAttributes.ConnectionChip>) -> some View {
        HStack(spacing: 3) {
            ForEach(routes) { route in
                let luminance = 0.2126 * linear(route.red) + 0.7152 * linear(route.green) + 0.0722 * linear(route.blue)
                Text(verbatim: route.number)
                    .font(.caption2.bold().monospacedDigit())
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .foregroundStyle(luminance > 0.179 ? Color.black : Color.white)
                    .background(Color(red: route.red, green: route.green, blue: route.blue),
                                in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connecting routes")
        .accessibilityValue(routes.map(\.number).joined(separator: ", "))
    }

    private func linear(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private var compactTimeLocale: Locale {
        var components = Locale.Components(locale: nameLocale ?? .autoupdatingCurrent)
        components.hourCycle = .zeroToTwentyThree
        return Locale(components: components)
    }

    private func compactETA(_ time: String) -> Text {
        Text(LocalizedStringResource("carplay.eta", defaultValue: "ETA \(time)"))
    }

    private var compactDestination: some View {
        HStack(spacing: 4) {
            Text(attributes.destination)
                .lineLimit(1)
                .accessibilityLabel("Destination: \(attributes.destination)")
            Spacer(minLength: 2)
            Group {
                if let eta = state.destinationArrival ?? state.lastDestinationArrival {
                    let time = state.destinationETATime(eta, locale: compactTimeLocale)
                    if isStale || state.status == .held || state.destinationArrival == nil {
                        Text("Last ETA \(time)")
                    } else {
                        compactETA(time).bold()
                    }
                } else {
                    compactETA("—").accessibilityLabel("Destination ETA unavailable")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption2)
        .monospacedDigit()
        .lineLimit(1)
    }

    private var lockScreenCard: some View {
        ViewThatFits(in: .vertical) {
            lockScreenLayout
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    DriveActivityBadge(attributes: attributes)
                    Text(attributes.routeName).font(.caption2).lineLimit(1)
                }
                HStack(spacing: 3) {
                    Text(state.compactNextName ?? status)
                        .font(.headline.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 1)
                    VStack(alignment: .trailing, spacing: 0) {
                        DriveActivityMinutes(state: state, isStale: isStale, numberFont: .title2.bold(), unitFont: .caption2)
                            .foregroundStyle(delayed ? Color.red : Color.primary)
                    }
                }
            }
        }
    }

    private var lockScreenLayout: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                DriveActivityBadge(attributes: attributes)
                Text(attributes.routeName).font(.caption.bold()).lineLimit(1)
            }
            HStack {
                Text(state.status == .stopover ? "LAYOVER" : (state.status == .offRoute ? "NEXT IF REJOINING HERE" : "NEXT STOP"))
                    .font(.caption2.bold()).foregroundStyle(.secondary)
                Spacer(minLength: 1)
                if delayed, let scheduled = state.scheduled {
                    scheduledMinutes(scheduled, font: .caption2)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 76, alignment: .trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .bottom, spacing: 4) {
                Text(state.compactNextName ?? (state.status == .arrived ? state.status.localizedTitle : status))
                    .font(.title2.bold())
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 1)
                if state.status != .arrived {
                    DriveActivityMinutes(state: state, isStale: isStale, numberFont: .title2.bold(), unitFont: .caption2)
                        .foregroundStyle(delayed ? Color.red : Color.primary)
                        .frame(width: 76, alignment: .trailing)
                        .multilineTextAlignment(.trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text("\(Text("Destination:").bold()) \(attributes.destination)").lineLimit(1)
                Spacer(minLength: 2)
                if !isStale, let eta = state.destinationArrival {
                    VStack(alignment: .trailing, spacing: 0) {
                        if let deviation = state.deviation, abs(deviation) >= 30 {
                            Text("ETA \(state.destinationETATime(eta.addingTimeInterval(-deviation)))")
                                .strikethrough().font(.caption2)
                        }
                        Text("ETA \(state.destinationETATime(eta))")
                            .font((state.deviation.map { abs($0) >= 30 } ?? false) ? .caption.bold() : .caption2)
                    }.fixedSize()
                }
            }.font(.caption2)
            if !isStale, let progress = state.progress {
                ProgressView(value: progress).accessibilityLabel("Journey progress")
            }
            HStack {
                Circle().fill(navigationStatusColor).frame(width: 6, height: 6)
                Text(status)
                if !isStale, let speed = state.speedKPH {
                    Text("\(Int(speed.rounded())) km/h")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 1)
                if !isStale, let deviation = state.deviation {
                    HStack(spacing: 4) {
                        Circle().fill(deviationColor(deviation)).frame(width: 6, height: 6)
                        Text(driveActivityDeviationLabel(deviation))
                    }
                }
            }.font(.caption2)
        }
    }

    private func compactStatusAndDelay(tight: Bool) -> some View {
        HStack(spacing: 3) {
            if !tight {
                Circle().fill(navigationStatusColor).frame(width: 6, height: 6)
                Text(status).lineLimit(1).minimumScaleFactor(0.7)
                if !isStale, let speed = state.speedKPH {
                    Text("\(Int(speed.rounded())) km/h")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer(minLength: 2)
            smallDelay
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption2)
    }

    private var smallDelay: some View {
        Text(smallDelayLabel)
            .font(.caption2.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .foregroundStyle(smallDelayColor)
    }

    private var smallDelayLabel: String {
        guard !isStale,
              (!state.estimated || state.status == .offRoute),
              let deviation = state.deviation else {
            return nameLocale == nil ? "Delay unavailable" : activityString("Delay unavailable", locale: nameLocale)
        }
        return driveActivityDeviationLabel(deviation, locale: nameLocale)
    }

    private var smallDelayColor: Color {
        guard !isStale,
              (!state.estimated || state.status == .offRoute),
              let deviation = state.deviation else { return .secondary }
        return deviationColor(deviation)
    }

    private func scheduledMinutes(_ scheduled: Date, font: Font) -> some View {
        DriveActivityMinuteCountdown(
            arrival: scheduled,
            frozenAt: scheduled <= state.updated ? state.updated : nil,
            numberFont: font,
            unitFont: font
        )
        .strikethrough()
    }

    private var navigationStatusColor: Color {
        switch state.status {
        case .onRoute: .green
        case .stopover: .blue
        case .offRoute: .orange
        case .gpsUnavailable, .held, .acquiring, .uncertain: .gray
        case .arrived: .green
        }
    }

    private func deviationColor(_ deviation: Double) -> Color {
        if deviation > 30 { return .red }
        if deviation < -30 { return .blue }
        return .green
    }
}

func driveActivityDeviationLabel(_ deviation: Double, locale: Locale? = nil) -> String {
    let minutes = Int((deviation / 60).rounded())
    if minutes == 0 { return activityString("On time", locale: locale) }
    return minutes > 0 ? activityString("Delay +\(minutes) min", locale: locale)
        : activityString("Early \(minutes) min", locale: locale)
}

private func activityString(_ key: String.LocalizationValue, locale: Locale?) -> String {
    guard let locale else { return String(localized: key) }
    return String(localized: LocalizedStringResource(key, locale: locale))
}
