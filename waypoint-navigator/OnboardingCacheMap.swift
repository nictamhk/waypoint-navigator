import MapKit
import NavigationCore
import SwiftUI

struct OnboardingCacheMap: View {
    let coordinate: GeoCoordinate?
    let showsUserLocation: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera: MapCameraPosition = .automatic
    @State private var coverage: [OSMAreaCell] = []
    @State private var centeredAt: GeoCoordinate?
    @State private var cacheRevision = 0
    private struct Refresh: Equatable {
        let active: Bool
        let hasCoordinate: Bool
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Map(position: $camera, interactionModes: [.pan, .zoom]) {
                ForEach(coverage, id: \.identifier) { cell in
                    MapPolygon(coordinates: cell.coverageMapCorners)
                        .foregroundStyle(.teal.opacity(0.23))
                        .stroke(.teal, lineWidth: 1.2)
                }
                if showsUserLocation {
                    UserAnnotation()
                } else if let coordinate {
                    Marker("Selected City", coordinate: coordinate.clCoordinate)
                        .tint(.blue)
                }
            }
            .frame(height: 215)
            .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .strokeBorder(.white.opacity(0.55), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel("Map of cached OpenStreetMap areas")
            if coverage.isEmpty {
                Label("No Cached Areas", systemImage: "map")
                    .font(.caption)
            } else {
                Label {
                    Text("Cached Areas")
                } icon: {
                    RoundedRectangle(cornerRadius: 3).fill(.teal).strokeBorder(.white, lineWidth: 1)
                        .frame(width: 13, height: 13)
                }
                .font(.caption)
            }
        }
        .onChange(of: coordinate, initial: true) { _, coordinate in
            if let coordinate {
                guard centeredAt.map({ $0.distance(to: coordinate) >= 3_000 }) ?? true else { return }
                center(on: coordinate)
            } else {
                centeredAt = nil
                camera = .automatic
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: OSMCachePrefetcher.cacheChanged)) { _ in
            cacheRevision += 1
        }
        .task(id: Refresh(active: scenePhase == .active, hasCoordinate: coordinate != nil, revision: cacheRevision)) {
            guard scenePhase == .active else { return }
            repeat {
                let areas = await Task.detached(priority: .utility) { OSMCache.coverage() }.value
                guard !Task.isCancelled else { return }
                var seen = Set<OSMAreaCell>()
                coverage = areas.map(\.cell).filter { seen.insert($0).inserted }
                if centeredAt == nil, !camera.positionedByUser, let cell = coverage.first {
                    let sw = cell.southwest, ne = cell.northeast
                    center(on: GeoCoordinate(latitude: (sw.latitude + ne.latitude) / 2,
                                             longitude: (sw.longitude + ne.longitude) / 2))
                }
                // Cells are committed individually, before the download's final notification.
                if coordinate == nil { return }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private func center(on location: GeoCoordinate) {
        centeredAt = location
        camera = .region(MKCoordinateRegion(center: location.clCoordinate,
                                             latitudinalMeters: 44_000, longitudinalMeters: 44_000))
    }
}

extension OSMAreaCell {
    var coverageMapCorners: [CLLocationCoordinate2D] {
        let sw = southwest, ne = northeast
        return [CLLocationCoordinate2D(latitude: sw.latitude, longitude: sw.longitude),
                CLLocationCoordinate2D(latitude: sw.latitude, longitude: ne.longitude),
                CLLocationCoordinate2D(latitude: ne.latitude, longitude: ne.longitude),
                CLLocationCoordinate2D(latitude: ne.latitude, longitude: sw.longitude)]
    }
}
