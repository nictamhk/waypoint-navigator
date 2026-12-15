import ActivityKit
import SwiftUI
import WidgetKit

private typealias Journey = ActivityViewContext<DriveActivityAttributes>

private struct Badge: View {
    let attributes: DriveActivityAttributes
    var arrived = false

    var body: some View {
        Text(arrived ? "NA" : attributes.routeNumber.flatMap { $0.isEmpty ? nil : $0 } ?? "Route")
            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(.white)
            .background(arrived ? Color.gray : Color(red: attributes.red, green: attributes.green, blue: attributes.blue),
                        in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct ArrivedDestination: View {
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

private struct Minutes: View {
    let context: Journey
    var numberFont: Font = .headline.bold()
    var unitFont: Font = .caption2
    var body: some View {
        if let departure = context.state.stopoverDeparture {
            StopoverCountdown(departure: departure)
                .font(numberFont)
                .fixedSize(horizontal: true, vertical: false)
        } else if !context.isStale, !context.state.estimated, context.state.status != .held,
           let eta = context.state.arrival {
            MinuteCountdown(arrival: eta, numberFont: numberFont, unitFont: unitFont)
        } else if !context.isStale, context.state.status == .held, let eta = context.state.arrival {
            MinuteCountdown(arrival: eta, frozenAt: context.state.updated,
                            numberFont: numberFont, unitFont: unitFont)
                .accessibilityLabel("Last confirmed estimate")
        } else if !context.isStale, context.state.status == .offRoute {
            Text("—").accessibilityLabel("Next-stop countdown paused until route is rejoined")
        } else {
            Text("—").accessibilityLabel("Estimate unavailable")
        }
    }
}

private struct MinuteCountdown: View {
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

private struct JourneyCard: View {
    @Environment(\.activityFamily) private var family
    let context: Journey
    private var state: DriveActivityAttributes.ContentState { context.state }
    private var small: Bool { family == .small }
    private var delayed: Bool { !context.isStale && !state.estimated && (state.deviation ?? 0) >= 60 }
    private var status: String {
        if context.isStale { return "Stale · last known" }
        return state.status == .held ? "No GPS" : state.status.rawValue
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
                Badge(attributes: context.attributes, arrived: true)
                Text("Out of Service").font(.caption.weight(.semibold))
            }
            ArrivedDestination(destination: context.attributes.destination)
            if showConnections { connectionChips }
        }
    }

    private func compactLayout(tight: Bool, showConnections: Bool) -> some View {
        VStack(alignment: .leading, spacing: tight ? 0 : 1) {
            HStack(spacing: 3) {
                Badge(attributes: context.attributes)
                Text(tight && (context.isStale || state.status != .onRoute) ? status : context.attributes.routeName)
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
                Minutes(context: context, numberFont: tight ? .title3.bold() : .title2.bold())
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

    private var compactDestination: some View {
        HStack(spacing: 4) {
            Text(context.attributes.destination)
                .lineLimit(1)
                .accessibilityLabel("Destination: \(context.attributes.destination)")
            Spacer(minLength: 2)
            Group {
                if let eta = state.destinationArrival ?? state.lastDestinationArrival {
                    if context.isStale || state.status == .held || state.destinationArrival == nil {
                        Text("Last ETA \(state.destinationETATime(eta))")
                    } else {
                        Text("ETA \(state.destinationETATime(eta))").bold()
                    }
                } else {
                    Text("ETA —").accessibilityLabel("Destination ETA unavailable")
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
                    Badge(attributes: context.attributes)
                    Text(context.attributes.routeName).font(.caption2).lineLimit(1)
                }
                HStack(spacing: 3) {
                    Text(state.compactNextName ?? status)
                        .font(.headline.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 1)
                    VStack(alignment: .trailing, spacing: 0) {
                        Minutes(context: context, numberFont: .title2.bold(), unitFont: .caption2)
                            .foregroundStyle(delayed ? Color.red : Color.primary)
                    }
                }
            }
        }
    }

    private var lockScreenLayout: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Badge(attributes: context.attributes)
                Text(context.attributes.routeName).font(.caption.bold()).lineLimit(1)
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
                Text(state.compactNextName ?? (state.status == .arrived ? "Terminus reached" : status))
                    .font(.title2.bold())
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 1)
                if state.status != .arrived {
                    Minutes(context: context, numberFont: .title2.bold(), unitFont: .caption2)
                        .foregroundStyle(delayed ? Color.red : Color.primary)
                        .frame(width: 76, alignment: .trailing)
                        .multilineTextAlignment(.trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text("\(Text("Destination:").bold()) \(context.attributes.destination)").lineLimit(1)
                Spacer(minLength: 2)
                if !context.isStale, let eta = state.destinationArrival {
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
            if !context.isStale, let progress = state.progress {
                ProgressView(value: progress).accessibilityLabel("Journey progress")
            }
            HStack {
                Circle().fill(navigationStatusColor).frame(width: 6, height: 6)
                Text(status)
                if !context.isStale, let speed = state.speedKPH {
                    Text("\(Int(speed.rounded())) km/h")
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 1)
                if !context.isStale, let deviation = state.deviation {
                    HStack(spacing: 4) {
                        Circle().fill(deviationColor(deviation)).frame(width: 6, height: 6)
                        Text(deviationLabel(deviation))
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
                if !context.isStale, let speed = state.speedKPH {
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
        guard !context.isStale,
              (!state.estimated || state.status == .offRoute),
              let deviation = state.deviation else {
            return "Delay unavailable"
        }
        return deviationLabel(deviation)
    }

    private var smallDelayColor: Color {
        guard !context.isStale,
              (!state.estimated || state.status == .offRoute),
              let deviation = state.deviation else { return .secondary }
        return deviationColor(deviation)
    }

    private func scheduledMinutes(_ scheduled: Date, font: Font) -> some View {
        MinuteCountdown(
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

private func deviationLabel(_ deviation: Double) -> String {
    let minutes = Int((deviation / 60).rounded())
    if minutes == 0 { return "On time" }
    return minutes > 0 ? "Delay +\(minutes) min" : "Early \(minutes) min"
}

@main
struct DriveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DriveActivityAttributes.self) { context in
            JourneyCard(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    HStack(spacing: 3) {
                        Badge(attributes: context.attributes, arrived: context.state.status == .arrived)
                        Text(context.state.status == .arrived ? "Out of Service" : context.attributes.routeName)
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.status == .arrived {
                        ArrivedDestination(destination: context.attributes.destination)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 1) {
                                GridRow(alignment: .firstTextBaseline) {
                                    Text(context.state.status == .stopover ? "Layover" : (context.state.status == .offRoute ? "Next if rejoining" : "Next Stop"))
                                        .font(.caption2.bold())
                                        .foregroundStyle(.secondary)
                                    if !context.isStale, !context.state.estimated,
                                       let delta = context.state.deviation, delta >= 60,
                                       let planned = context.state.scheduled {
                                        MinuteCountdown(arrival: planned,
                                                        frozenAt: planned <= context.state.updated ? context.state.updated : nil,
                                                        numberFont: .caption2, unitFont: .caption2)
                                            .strikethrough()
                                            .multilineTextAlignment(.trailing)
                                            .frame(width: 76, alignment: .trailing)
                                    }
                                }
                                GridRow(alignment: .firstTextBaseline) {
                                    Text(context.state.compactNextName ?? context.state.status.rawValue)
                                        .font(.headline.bold())
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Minutes(context: context, numberFont: .headline.bold(), unitFont: .caption2)
                                        .foregroundStyle((context.state.deviation ?? 0) >= 60 ? Color.red : Color.primary)
                                        .multilineTextAlignment(.trailing)
                                        .frame(width: 76, alignment: .trailing)
                                        .gridColumnAlignment(.trailing)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 4) {
                                Text(context.isStale ? "Stale · last known" : context.state.status.rawValue)
                                    .lineLimit(1)
                                if !context.isStale, let speed = context.state.speedKPH {
                                    Text("\(Int(speed.rounded())) km/h")
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 1)
                                if !context.isStale,
                                   (!context.state.estimated || context.state.status == .offRoute),
                                   let deviation = context.state.deviation {
                                    Text(deviationLabel(deviation)).bold()
                                        .foregroundStyle(deviation >= 30 ? Color.red : (deviation <= -30 ? .cyan : .green))
                                        .lineLimit(1)
                                }
                            }
                            HStack {
                                Text(context.attributes.destination)
                                Spacer()
                                if !context.isStale, let eta = context.state.destinationArrival {
                                    Text("ETA \(context.state.destinationETATime(eta))")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } compactLeading: {
                Badge(attributes: context.attributes, arrived: context.state.status == .arrived)
            } compactTrailing: {
                if context.state.status == .arrived {
                    Image(systemName: "flag.checkered").accessibilityLabel("Destination reached")
                } else {
                    Minutes(context: context)
                }
            } minimal: {
                if context.state.stopoverDeparture == nil && (context.state.estimated || context.isStale || context.state.status == .arrived) {
                    Image(systemName: context.state.status == .arrived ? "flag.checkered" : "location.slash")
                } else {
                    Minutes(context: context, numberFont: .caption2.bold(), unitFont: .caption2)
                }
            }
        }
        .supplementalActivityFamilies([.small])
    }
}
