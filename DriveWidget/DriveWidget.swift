import ActivityKit
import SwiftUI
import WidgetKit

private typealias Journey = ActivityViewContext<DriveActivityAttributes>

private struct WidgetJourneyCard: View {
    @Environment(\.activityFamily) private var family
    let context: Journey

    var body: some View {
        DriveActivityCard(attributes: context.attributes, state: context.state, isStale: context.isStale,
                          small: family == .small)
    }
}

@main
struct DriveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DriveActivityAttributes.self) { context in
            WidgetJourneyCard(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    HStack(spacing: 3) {
                        DriveActivityBadge(attributes: context.attributes, arrived: context.state.status == .arrived)
                        Text(context.state.status == .arrived ? String(localized: "Out of Service") : context.attributes.routeName)
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.status == .arrived {
                        DriveActivityArrivedDestination(destination: context.attributes.destination)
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
                                        DriveActivityMinuteCountdown(arrival: planned,
                                                        frozenAt: planned <= context.state.updated ? context.state.updated : nil,
                                                        numberFont: .caption2, unitFont: .caption2)
                                            .strikethrough()
                                            .multilineTextAlignment(.trailing)
                                            .frame(width: 76, alignment: .trailing)
                                    }
                                }
                                GridRow(alignment: .firstTextBaseline) {
                                    Text(context.state.compactNextName ?? context.state.status.localizedTitle)
                                        .font(.headline.bold())
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    DriveActivityMinutes(state: context.state, isStale: context.isStale, numberFont: .headline.bold(), unitFont: .caption2)
                                        .foregroundStyle((context.state.deviation ?? 0) >= 60 ? Color.red : Color.primary)
                                        .multilineTextAlignment(.trailing)
                                        .frame(width: 76, alignment: .trailing)
                                        .gridColumnAlignment(.trailing)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 4) {
                                Text(context.isStale ? String(localized: "Stale · last known") : context.state.status.localizedTitle)
                                    .lineLimit(1)
                                if !context.isStale, let speed = context.state.speedKPH {
                                    Text("\(Int(speed.rounded())) km/h")
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 1)
                                if !context.isStale,
                                   (!context.state.estimated || context.state.status == .offRoute),
                                   let deviation = context.state.deviation {
                                    Text(driveActivityDeviationLabel(deviation)).bold()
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
                DriveActivityBadge(attributes: context.attributes, arrived: context.state.status == .arrived)
            } compactTrailing: {
                if context.state.status == .arrived {
                    Image(systemName: "flag.checkered").accessibilityLabel("Destination reached")
                } else {
                    DriveActivityMinutes(state: context.state, isStale: context.isStale)
                }
            } minimal: {
                if context.state.stopoverDeparture == nil && (context.state.estimated || context.isStale || context.state.status == .arrived) {
                    Image(systemName: context.state.status == .arrived ? "flag.checkered" : "location.slash")
                } else {
                    DriveActivityMinutes(state: context.state, isStale: context.isStale, numberFont: .caption2.bold(), unitFont: .caption2)
                }
            }
        }
        .supplementalActivityFamilies([.small])
    }
}
