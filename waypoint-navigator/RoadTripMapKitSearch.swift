import MapKit
import NavigationCore

/// Searches stop windows along the baseline. StopPlacementService projects and ranks the results.
@MainActor
struct RoadTripMapKitSearch {
    private static let services: [MKPointOfInterestCategory] = [.gasStation, .evCharger, .cafe, .restaurant]
    private static let attractions: [MKPointOfInterestCategory] = [
        .landmark, .nationalMonument, .nationalPark, .museum, .castle, .fortress, .amusementPark, .zoo, .aquarium
    ]

    func features(along geometry: RouteGeometry, in range: ClosedRange<Double>) async throws -> [StopFeature] {
        let segments = max(1, Int(ceil((range.upperBound - range.lowerBound) / 20_000)))
        let span = (range.upperBound - range.lowerBound) / Double(segments)
        var features: [StopFeature] = []
        for index in 0..<segments {
            let centre = range.lowerBound + (Double(index) + 0.5) * span
            let coordinate = geometry.coordinate(atChainage: centre).clCoordinate
            let region = MKCoordinateRegion(center: coordinate, latitudinalMeters: span + 20_000,
                                            longitudinalMeters: span + 20_000)
            let request = MKLocalPointsOfInterestRequest(coordinateRegion: region)
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: Self.services + Self.attractions)
            for item in try await results(MKLocalSearch(request: request)) {
                guard let category = item.pointOfInterestCategory else { continue }
                let kind: StopFeatureKind = Self.services.contains(category) ? .roadsideStop : .landmark
                if let feature = feature(item, kind: kind) { features.append(feature) }
            }
        }

        let centre = geometry.coordinate(atChainage: (range.lowerBound + range.upperBound) / 2).clCoordinate
        let size = range.upperBound - range.lowerBound + 20_000
        let region = MKCoordinateRegion(center: centre, latitudinalMeters: size, longitudinalMeters: size)
        let restAreas = MKLocalSearch.Request(naturalLanguageQuery: "Rest areas", region: region)
        restAreas.resultTypes = .pointOfInterest
        restAreas.regionPriority = .required
        for item in try await results(MKLocalSearch(request: restAreas)) {
            let name = item.name ?? ""
            let descriptions = ["rest area", "rest stop", "service centre", "service center", "halte routière", "aire de repos"]
            guard item.pointOfInterestCategory.map(Self.services.contains) == true
                || descriptions.contains(where: { name.localizedCaseInsensitiveContains($0) }) else { continue }
            if let feature = feature(item, kind: .roadsideStop) { features.append(feature) }
        }

        let towns = MKLocalSearch.Request(naturalLanguageQuery: "Towns and cities", region: region)
        towns.resultTypes = .address
        towns.regionPriority = .required
        for item in try await results(MKLocalSearch(request: towns)) {
            guard let locality = item.addressRepresentations?.cityName, item.name == locality else { continue }
            if let feature = feature(item, kind: .place) { features.append(feature) }
        }
        return features
    }

    private func feature(_ item: MKMapItem, kind: StopFeatureKind) -> StopFeature? {
        let coordinate = item.location.coordinate
        guard CLLocationCoordinate2DIsValid(coordinate), let name = item.name, !name.isEmpty else { return nil }
        let key = "\(kind.rawValue):\(name):\(coordinate.latitude):\(coordinate.longitude)"
        let municipality = MultilingualStopName(names: [:], defaultTitle: item.addressRepresentations?.cityName)
        return StopFeature(id: key, coordinate: GeoCoordinate(coordinate), kind: kind, name: name, municipality: municipality)
    }

    private func results(_ search: MKLocalSearch) async throws -> [MKMapItem] {
        try Task.checkCancellation()
        do {
            let response = try await search.start()
            try Task.checkCancellation()
            return response.mapItems
        } catch {
            try Task.checkCancellation()
            // A failed or empty search must not prevent routing through the other windows.
            return []
        }
    }
}
