import MapKit
import NavigationCore
import SwiftUI
import UIKit

struct TripSharePayload: Identifiable {
    let id = UUID()
    let image: UIImage
    let caption: String

    static func make(detail: TripHistoryDetail, route: [CLLocationCoordinate2D],
                     stops: [TripMapWaypoints]) async throws -> Self {
        let validRoute = route.filter(CLLocationCoordinate2DIsValid)
        let coordinates = validRoute + stops.map { $0.id.clCoordinate }
        let size = CGSize(width: 600, height: 600)
        let options = MKMapSnapshotter.Options()
        options.size = size
        options.mapRect = try shareMapRect(coordinates)
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = .dark
            traits.displayScale = 2
        }
        let snapshot = try await MKMapSnapshotter(options: options).start()
        let routePoints = validRoute.map { snapshot.point(for: $0) }
        let stopPoints = stops.map { snapshot.point(for: $0.id.clCoordinate) }
        let stats = TripShareStatistics(detail: detail)
        let card = TripShareCard(
            map: snapshot.image, routePoints: routePoints, stops: stops, stopPoints: stopPoints,
            trip: detail.summary, statistics: stats, size: size
        )
        let renderer = ImageRenderer(content: card.environment(\.colorScheme, .dark).dynamicTypeSize(.large))
        renderer.scale = 2
        guard let image = renderer.uiImage else { throw TripShareError.imageUnavailable }
        return Self(image: image, caption: stats.caption)
    }

    private static func shareMapRect(_ coordinates: [CLLocationCoordinate2D]) throws -> MKMapRect {
        let points = coordinates.filter(CLLocationCoordinate2DIsValid).map(MKMapPoint.init)
        guard let first = points.first else { throw TripShareError.mapUnavailable }
        let bounds = points.reduce(MKMapRect(x: first.x, y: first.y, width: 0, height: 0)) { bounds, point in
            bounds.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
        }
        let minimumSpan = 650 * MKMapPointsPerMeterAtLatitude(first.coordinate.latitude)
        // Reserve space above and below the route for the wordmark and trip statistics.
        let side = max(minimumSpan, bounds.width / 0.8, bounds.height / 0.56)
        return MKMapRect(x: bounds.midX - side / 2, y: bounds.midY - side * 0.43, width: side, height: side)
    }
}

struct TripShareSheet: UIViewControllerRepresentable {
    let payload: TripSharePayload

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [payload.image, payload.caption], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private enum TripShareError: LocalizedError {
    case mapUnavailable
    case imageUnavailable

    var errorDescription: String? {
        switch self {
        case .mapUnavailable: String(localized: "No route map is available for this trip.")
        case .imageUnavailable: String(localized: "The trip image could not be created.")
        }
    }
}

private struct TripShareStatistics {
    let elapsed: TimeInterval
    let stops: Int
    let onTime: String?
    let route: String

    init(detail: TripHistoryDetail) {
        let trip = detail.summary
        let end = trip.endedAt ?? trip.lastConfirmedAt ?? trip.startedAt
        elapsed = max(0, end.timeIntervalSince(trip.startedAt))
        stops = detail.recordedStopCount
        onTime = trip.onTimePerformance?.formatted(.percent.precision(.fractionLength(0)))
        route = trip.number.isEmpty ? (trip.name.isEmpty ? String(localized: "Drive") : trip.name) : trip.number
    }

    var caption: String {
        let minutes = Int((elapsed / 60).rounded()).formatted()
        let count = stops.formatted()
        let site = "https://stopsalong.nictam.com"
        if let onTime {
            return String(localized: "I have just driven on Route \(route) for \(minutes) mins, making \(count) stops with an on-time performance of \(onTime). Drive your transit route with Stops Along! \(site)")
        }
        return String(localized: "I have just driven on Route \(route) for \(minutes) mins, making \(count) stops. Drive your transit route with Stops Along! \(site)")
    }
}

private struct TripShareCard: View {
    let map: UIImage
    let routePoints: [CGPoint]
    let stops: [TripMapWaypoints]
    let stopPoints: [CGPoint]
    let trip: TripHistorySummary
    let statistics: TripShareStatistics
    let size: CGSize

    private let inset: CGFloat = 24
    private let footerWidth: CGFloat = 422

    var body: some View {
        let footerY: CGFloat = size.height - 171
        let footerOnLeft = prefersLeft(width: footerWidth, y: footerY, height: 139)
        let legendY: CGFloat = size.height - 254
        let legendOnLeft = prefersLeft(width: 150, y: legendY - 53, height: 106)
        ZStack {
            Image(uiImage: map).resizable()
            Canvas { context, _ in
                guard routePoints.count >= 2 else { return }
                var path = Path()
                path.addLines(routePoints)
                context.stroke(path, with: .color(trip.color.swiftUIColor),
                               style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            ForEach(Array(stops.enumerated()), id: \.element.id) { index, group in
                HStack(spacing: 0) {
                    ForEach(group.entries) { entry in
                        tripMapMarker(entry, clustered: group.entries.count > 1)
                    }
                }
                .scaleEffect(1.25)
                .position(stopPoints[index])
            }
            wordmark
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(inset)
            VStack(alignment: .leading, spacing: 6) {
                TripTimingLegendEntries()
            }
            .font(.system(size: 13, weight: .medium))
            .padding(11)
            .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 11))
            .frame(width: size.width - 2 * inset, alignment: legendOnLeft ? .leading : .trailing)
            .position(x: size.width / 2, y: legendY)
            footer
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: footerOnLeft ? .bottomLeading : .bottomTrailing)
                .padding(.horizontal, inset)
                .padding(.bottom, 32)
        }
        .foregroundStyle(.white)
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var wordmark: some View {
        HStack(spacing: 10) {
            Image("OnboardingIcon")
                .resizable()
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(verbatim: "Stops Along")
                .font(.system(size: 28, weight: .bold))
                .shadow(color: .black.opacity(0.85), radius: 4, y: 1)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                if !trip.number.isEmpty {
                    RouteNumberChip(number: trip.number, color: trip.color)
                        .dynamicTypeSize(.accessibility1)
                }
                Text(trip.name.isEmpty ? String(localized: "Drive") : trip.name)
                    .font(.system(size: 26, weight: .bold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.65)
            }
            Rectangle().fill(.white.opacity(0.22)).frame(height: 1)
            HStack(alignment: .top, spacing: 7) {
                stat("Trip duration", value: tripDuration(statistics.elapsed), icon: "clock")
                stat("Stops served", value: statistics.stops.formatted(), icon: "bus.fill")
                stat("On-time performance", value: statistics.onTime ?? "—", icon: "checkmark.circle")
            }
        }
        .padding(14)
        .frame(width: footerWidth, alignment: .leading)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 16))
    }

    private func stat(_ title: LocalizedStringKey, value: String, icon: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.system(size: 18, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prefersLeft(width: CGFloat, y: CGFloat, height: CGFloat) -> Bool {
        func occupancy(x: CGFloat) -> Int {
            let bounds = CGRect(x: x, y: y, width: width, height: height).insetBy(dx: -10, dy: -10)
            let stopCount = stopPoints.count { bounds.contains($0) }
            let segmentCount = zip(routePoints, routePoints.dropFirst()).count { start, end in
                let span = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: max(abs(start.x - end.x), 1), height: max(abs(start.y - end.y), 1))
                return span.intersects(bounds)
            }
            return stopCount * 2 + segmentCount
        }
        return occupancy(x: inset) <= occupancy(x: size.width - width - inset)
    }
}
