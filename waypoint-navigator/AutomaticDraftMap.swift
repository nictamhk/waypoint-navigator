import MapKit
import SwiftUI
import UIKit

/// Automatic drafts need an endpoint annotation that MapKit always displays, even at a shared location.
struct AutomaticDraftMap: UIViewRepresentable {
    struct Pin: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let title: String
        let kind: MarkerKind?
        var mapLabel: String?
    }

    let pins: [Pin]
    let position: MapCameraPosition
    let onTap: (CLLocationCoordinate2D) -> Void
    let onRegionChanged: (MKCoordinateRegion) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, onRegionChanged: onRegionChanged) }

    func makeUIView(context: Context) -> DraftMapView {
        let map = DraftMapView()
        map.delegate = context.coordinator
        map.onLayout = { [weak coordinator = context.coordinator] map in
            coordinator?.layoutEndpointLabels(on: map)
        }
        map.showsUserLocation = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        map.addGestureRecognizer(tap)

        let locationButton = MKUserTrackingButton(mapView: map)
        locationButton.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(locationButton)
        NSLayoutConstraint.activate([
            locationButton.trailingAnchor.constraint(equalTo: map.trailingAnchor, constant: -8),
            locationButton.bottomAnchor.constraint(equalTo: map.bottomAnchor, constant: -8)
        ])
        return map
    }

    func updateUIView(_ map: DraftMapView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onRegionChanged = onRegionChanged
        context.coordinator.updatePins(pins, on: map)
        map.request(position)
    }

    final class DraftMapView: MKMapView {
        var onLayout: ((MKMapView) -> Void)?
        private var requestedPosition: MapCameraPosition?
        private var fittedSize: CGSize?

        func request(_ position: MapCameraPosition) {
            guard requestedPosition != position else { return }
            requestedPosition = position
            fittedSize = nil
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            defer { onLayout?(self) }
            guard bounds.width > 0, bounds.height > 0, let position = requestedPosition,
                  fittedSize == nil || (position.rect != nil && fittedSize != bounds.size) else { return }
            let isNewPosition = fittedSize == nil
            fittedSize = bounds.size
            if let rect = position.rect {
                if isNewPosition, userTrackingMode != .none { setUserTrackingMode(.none, animated: false) }
                let horizontal = min(24, bounds.width / 3)
                let vertical = min(22, (bounds.height - 1) / 2)
                setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: vertical, left: horizontal,
                                                                 bottom: vertical, right: horizontal), animated: false)
            } else if let region = position.region {
                setRegion(region, animated: false)
            }
        }
    }

    final class DraftAnnotation: MKPointAnnotation {
        let kind: MarkerKind?
        var nameLabel: EndpointLabel?

        init(_ pin: Pin) {
            kind = pin.kind
            super.init()
            coordinate = pin.coordinate
            title = pin.title
        }
    }

    final class EndpointLabel: UILabel {
        static let insets = UIEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)

        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.inset(by: Self.insets))
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var onTap: (CLLocationCoordinate2D) -> Void
        var onRegionChanged: (MKCoordinateRegion) -> Void
        private var annotations: [String: DraftAnnotation] = [:]

        init(onTap: @escaping (CLLocationCoordinate2D) -> Void, onRegionChanged: @escaping (MKCoordinateRegion) -> Void) {
            self.onTap = onTap
            self.onRegionChanged = onRegionChanged
        }

        func updatePins(_ pins: [Pin], on map: MKMapView) {
            let ids = Set(pins.map(\.id))
            for id in annotations.keys.filter({ !ids.contains($0) }) {
                if let annotation = annotations.removeValue(forKey: id) {
                    annotation.nameLabel?.removeFromSuperview()
                    map.removeAnnotation(annotation)
                }
            }
            for pin in pins {
                if let annotation = annotations[pin.id] {
                    if annotation.title != pin.title {
                        annotation.title = pin.title
                        map.view(for: annotation)?.accessibilityLabel = pin.title
                    }
                    if annotation.coordinate.latitude != pin.coordinate.latitude ||
                        annotation.coordinate.longitude != pin.coordinate.longitude {
                        annotation.coordinate = pin.coordinate
                    }
                } else {
                    let annotation = DraftAnnotation(pin)
                    annotations[pin.id] = annotation
                    map.addAnnotation(annotation)
                }
                if let annotation = annotations[pin.id] { updateNameLabel(pin.mapLabel, for: annotation, on: map) }
            }
            layoutEndpointLabels(on: map)
        }

        private func updateNameLabel(_ name: String?, for annotation: DraftAnnotation, on map: MKMapView) {
            guard let name else {
                annotation.nameLabel?.removeFromSuperview()
                annotation.nameLabel = nil
                return
            }
            if annotation.nameLabel == nil {
                let label = EndpointLabel()
                label.font = .preferredFont(forTextStyle: .caption2)
                label.adjustsFontForContentSizeCategory = true
                label.numberOfLines = 2
                label.lineBreakMode = .byWordWrapping
                label.textAlignment = .center
                label.backgroundColor = .secondarySystemBackground
                label.layer.cornerRadius = 7
                label.clipsToBounds = true
                label.isHidden = true
                label.isUserInteractionEnabled = false
                label.isAccessibilityElement = false
                map.addSubview(label)
                annotation.nameLabel = label
            }
            if annotation.nameLabel?.text != name { annotation.nameLabel?.text = name }
        }

        func layoutEndpointLabels(on map: MKMapView) {
            let endpoints = annotations.values.filter { $0.nameLabel != nil }
            guard !endpoints.isEmpty else { return }
            let viewport = map.bounds.insetBy(dx: 4, dy: 4)
            let maxWidth = min(160, viewport.width * 0.45)
            let markerFrames = annotations.mapValues { annotation in
                let center = map.convert(annotation.coordinate, toPointTo: map)
                let size = map.view(for: annotation)?.bounds.size ?? CGSize(width: 42, height: 42)
                return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                              width: size.width, height: size.height)
            }
            var occupied = Array(markerFrames.values)
            let controlX = viewport.maxX - 48
            occupied.append(CGRect(x: controlX, y: viewport.minY, width: 48, height: 48))
            occupied.append(CGRect(x: controlX, y: viewport.maxY - 48, width: 48, height: 48))
            for id in annotations.keys.sorted() {
                guard let label = annotations[id]?.nameLabel, let text = label.text,
                      let marker = markerFrames[id] else { continue }
                label.isHidden = true
                guard viewport.contains(CGPoint(x: marker.midX, y: marker.midY)), maxWidth > 20 else { continue }
                let insets = EndpointLabel.insets
                let font = label.font ?? .preferredFont(forTextStyle: .caption2)
                let measured = (text as NSString).boundingRect(
                    with: CGSize(width: maxWidth - insets.left - insets.right, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil
                )
                guard ceil(measured.height) <= ceil(font.lineHeight * 2) else { continue }
                let width = ceil(measured.width) + insets.left + insets.right
                let height = ceil(measured.height) + insets.top + insets.bottom
                let candidates = [
                    CGPoint(x: marker.maxX + 2, y: marker.midY - height / 2),
                    CGPoint(x: marker.minX - width - 2, y: marker.midY - height / 2),
                    CGPoint(x: marker.midX - width / 2, y: marker.maxY + 2),
                    CGPoint(x: marker.midX - width / 2, y: marker.minY - height - 2)
                ]
                let size = CGSize(width: width, height: height)
                guard let frame = candidates.map({ CGRect(origin: $0, size: size) })
                    .first(where: { frame in viewport.contains(frame) && !occupied.contains(where: { $0.intersects(frame) }) })
                else { continue }
                label.frame = frame
                label.isHidden = false
                map.bringSubviewToFront(label)
                occupied.append(frame)
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            guard let annotation = annotation as? DraftAnnotation else { return nil }
            guard let kind = annotation.kind else {
                let preview = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: nil)
                preview.markerTintColor = .systemBlue
                return preview
            }
            let view = MKAnnotationView(annotation: annotation, reuseIdentifier: nil)
            // Leave room for the antialiased edge and shadow in the annotation image.
            let renderer = ImageRenderer(content: WaypointMarker(kind: kind).padding(4))
            let scale = mapView.window?.windowScene?.screen.scale ?? mapView.traitCollection.displayScale
            renderer.scale = scale > 0 ? scale : 2
            view.image = renderer.uiImage
            view.isAccessibilityElement = true
            view.accessibilityLabel = annotation.title
            if case .end = kind {
                view.accessibilityIdentifier = "automaticRoute.destination"
                view.displayPriority = .required
                view.zPriority = .max
                view.collisionMode = .none
            }
            return view
        }

        @objc func tapped(_ sender: UITapGestureRecognizer) {
            guard let map = sender.view as? MKMapView else { return }
            onTap(map.convert(sender.location(in: map), toCoordinateFrom: map))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (otherGestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired == 1
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let region = mapView.region
            // MapKit can call its delegate synchronously while SwiftUI updates the view.
            DispatchQueue.main.async { [weak self] in self?.onRegionChanged(region) }
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            layoutEndpointLabels(on: mapView)
        }
    }
}
