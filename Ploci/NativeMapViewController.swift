import CoreLocation
import MapKit
import UIKit

final class MapPlaceAnnotation: NSObject, MKAnnotation {
    let placeId: String
    let title: String?
    let coordinate: CLLocationCoordinate2D

    init(placeId: String, name: String, coordinate: CLLocationCoordinate2D) {
        self.placeId = placeId
        self.title = name
        self.coordinate = coordinate
    }
}

final class NativeMapViewController: UIViewController, MKMapViewDelegate, CLLocationManagerDelegate {
    static let defaultCentre = CLLocationCoordinate2D(latitude: 40.7308, longitude: -73.9973)

    private let mapView = MKMapView()
    private let locationManager = CLLocationManager()
    private let centre: CLLocationCoordinate2D
    private let places: [MapPlaceAnnotation]
    private var locating = false
    var onFinish: ((String?) -> Void)?

    init(centre: CLLocationCoordinate2D, places: [MapPlaceAnnotation]) {
        self.centre = centre
        self.places = places
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        mapView.translatesAutoresizingMaskIntoConstraints = false
        mapView.delegate = self
        locationManager.delegate = self
        view.addSubview(mapView)
        mapView.setRegion(MKCoordinateRegion(center: centre, latitudinalMeters: 1700, longitudinalMeters: 1700), animated: false)
        mapView.addAnnotations(places)

        let close = control("Close", action: #selector(closeMap))
        let locate = control("Locate me", action: #selector(locateMe))
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: view.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            locate.topAnchor.constraint(equalTo: close.topAnchor),
            locate.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
        ])
    }

    private func control(_ title: String, action: Selector) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        configuration.baseBackgroundColor = .systemBackground
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        let button = UIButton(configuration: configuration)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.addTarget(self, action: action, for: .touchUpInside)
        view.addSubview(button)
        return button
    }

    @objc private func closeMap() { onFinish?(nil) }

    @objc private func locateMe() {
        guard !locating else { return }
        locating = true
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else {
            locateIfAuthorized()
        }
    }

    private func locateIfAuthorized() {
        switch locationManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            locationManager.requestLocation()
        case .notDetermined:
            break
        default:
            showLocationError("Allow location access in Settings to centre the map on your location.")
        }
    }

    private func showLocationError(_ message: String) {
        locating = false
        guard !isBeingDismissed, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Location unavailable", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if locating { locateIfAuthorized() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        locating = false
        guard let coordinate = locations.last?.coordinate else { return }
        mapView.setCenter(coordinate, animated: true)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        showLocationError("Your location could not be found. Try again.")
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard let place = annotation as? MapPlaceAnnotation else { return nil }
        let identifier = "PlociPlace"
        let marker = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
            ?? MKMarkerAnnotationView(annotation: place, reuseIdentifier: identifier)
        marker.annotation = place
        marker.accessibilityIdentifier = "ploci-map-place-\(place.placeId)"
        marker.accessibilityLabel = place.title
        marker.canShowCallout = true
        let detail = UIButton(type: .detailDisclosure)
        detail.accessibilityLabel = "Open place details"
        marker.rightCalloutAccessoryView = detail
        return marker
    }

    func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
        guard let place = view.annotation as? MapPlaceAnnotation else { return }
        onFinish?(place.placeId)
    }
}
