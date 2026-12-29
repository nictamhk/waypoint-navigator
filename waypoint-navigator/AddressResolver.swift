import CoreLocation
import Foundation
import MapKit
import NavigationCore

enum ReverseGeocodingOrder {
    case streetFirst
    case municipalityFirst
}

struct PlaceInfo {
    let streetAddress: String?
    let genericName: String?
    let sublocality: String?
    let locality: String?
    let subAdministrativeArea: String?
    let timeZone: TimeZone?

    var neighbourhood: String? { sublocality }
}

/// Reverse-geocodes coordinates one at a time. Apple throttles geocoding, so requests are spaced
/// at least 1.2 s apart, and successful placemark components are remembered for the life of the app.
/// Callers choose the naming order so Regular and Road Trip stops can share the same cache.
actor AddressResolver {
    static let shared = AddressResolver()

    private var cache: [String: PlaceInfo] = [:]
    private var timeZones: [GeoCoordinate: TimeZone] = [:]
    private var quebecStatus: [String: Bool] = [:]
    private var nextSlot = Date.distantPast
    private let minimumGap: TimeInterval = 1.2

    func address(at coordinate: CLLocationCoordinate2D,
                 order: ReverseGeocodingOrder = .streetFirst) async -> String? {
        guard let info = await placeInfo(at: coordinate) else { return nil }
        return Self.name(
            streetAddress: info.streetAddress,
            genericName: info.genericName,
            sublocality: info.sublocality,
            locality: info.locality,
            subAdministrativeArea: info.subAdministrativeArea,
            order: order
        )
    }

    /// Request the same geographic point independently in Canadian English and French.
    /// Failed or unavailable locales are left absent, not manufactured from another result.
    func addresses(at coordinate: CLLocationCoordinate2D,
                   order: ReverseGeocodingOrder = .streetFirst) async -> MultilingualStopName? {
        var values: [String: String] = [:]
        var foundStreet = false
        for language in ["en", "fr"] {
            guard !Task.isCancelled else { return nil }
            let locale = Locale(identifier: language + "_CA")
            guard let info = await placeInfo(at: coordinate, locale: locale) else { continue }
            let name = Self.name(streetAddress: info.streetAddress,
                genericName: info.genericName, sublocality: info.sublocality,
                locality: info.locality, subAdministrativeArea: info.subAdministrativeArea, order: order)
            values[language] = name
            if let name, name == info.streetAddress { foundStreet = true }
        }
        if foundStreet, let name = values["en"], name == values["fr"],
           let source = StreetNameNormalizer.streetLanguage(of: name) {
            values[source == "en" ? "fr" : "en"] = nil
        }
        return StopNaming.label(names: foundStreet || values.isEmpty ? values : StreetNameNormalizer.markingNonStreet(values))
    }

    func neighbourhood(at coordinate: CLLocationCoordinate2D) async -> String? {
        await placeInfo(at: coordinate)?.neighbourhood
    }

    func isInQuebec(at coordinate: GeoCoordinate) async -> Bool? {
        let key = Self.coordinateKey(coordinate.clCoordinate)
        if let result = quebecStatus[key] { return result }
        _ = await placeInfo(at: coordinate.clCoordinate)
        return quebecStatus[key]
    }

    private static func isInQuebec(countryCode: String?, administrativeArea: String?) -> Bool? {
        guard let countryCode = cleaned(countryCode) else { return nil }
        guard countryCode.uppercased() == "CA" else { return false }
        guard let province = cleaned(administrativeArea) else { return nil }
        let name = province.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_CA")).uppercased()
        return name == "QC" || name == "QUEBEC"
    }

    func timeZone(at coordinate: GeoCoordinate) async -> TimeZone? {
        if let zone = timeZones[coordinate] { return zone }
        guard CLLocationCoordinate2DIsValid(coordinate.clCoordinate), !Task.isCancelled else { return nil }
        let zone: TimeZone?
        if let mapZone = await Self.mapTimeZone(at: coordinate) {
            zone = mapZone
        } else if !Task.isCancelled {
            zone = await placeInfo(at: coordinate.clCoordinate)?.timeZone
        } else {
            return nil
        }
        timeZones[coordinate] = zone
        return zone
    }

    @MainActor
    private static func mapTimeZone(at coordinate: GeoCoordinate) async -> TimeZone? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location),
              let items = try? await request.mapItems else { return nil }
        return items.lazy.compactMap(\.timeZone).first
    }

    func placeInfo(at coordinate: CLLocationCoordinate2D, locale: Locale? = nil) async -> PlaceInfo? {
        let position = Self.coordinateKey(coordinate)
        let key = position + "|" + (locale?.identifier ?? Locale.current.identifier)
        if let cached = cache[key] { return cached }

        // Reserve a time slot before waiting, so overlapping callers still end up spaced apart.
        let now = Date()
        let slot = max(now, nextSlot)
        nextSlot = slot.addingTimeInterval(minimumGap)
        let wait = slot.timeIntervalSince(now)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        if Task.isCancelled { return nil }

        do {
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(
                CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), preferredLocale: locale)
            guard let placemark = placemarks.first else { return nil }
            let street = [placemark.subThoroughfare, placemark.thoroughfare]
                .compactMap(Self.cleaned)
                .joined(separator: " ")
            let info = PlaceInfo(
                streetAddress: street.isEmpty ? nil : street,
                genericName: Self.cleaned(placemark.name),
                sublocality: Self.cleaned(placemark.subLocality),
                locality: Self.cleaned(placemark.locality),
                subAdministrativeArea: Self.cleaned(placemark.subAdministrativeArea),
                timeZone: placemark.timeZone
            )
            cache[key] = info
            if let inQuebec = Self.isInQuebec(countryCode: placemark.isoCountryCode, administrativeArea: placemark.administrativeArea) {
                quebecStatus[position] = inQuebec
            }
            return info
        } catch {
            return nil
        }
    }

    private static func coordinateKey(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f,%.5f", coordinate.latitude, coordinate.longitude)
    }

    static func name(streetAddress: String?,
                     genericName: String?,
                     sublocality: String?,
                     locality: String?,
                     subAdministrativeArea: String?,
                     order: ReverseGeocodingOrder) -> String? {
        let streetAddress = cleaned(streetAddress)
        let genericName = cleaned(genericName)
        let sublocality = cleaned(sublocality)
        let locality = cleaned(locality)
        let subAdministrativeArea = cleaned(subAdministrativeArea)

        switch order {
        case .streetFirst:
            return streetAddress ?? genericName ?? sublocality ?? locality ?? subAdministrativeArea
        case .municipalityFirst:
            return locality ?? subAdministrativeArea ?? streetAddress ?? genericName ?? sublocality
        }
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}
