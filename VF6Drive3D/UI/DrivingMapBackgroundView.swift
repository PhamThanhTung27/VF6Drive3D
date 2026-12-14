import CoreLocation
import MapKit
import QuartzCore
import SwiftUI

/// Dark-mode 3D city map background powered by Apple MapKit (iOS 18+),
/// automatically pitched and rotated to match live vehicle GPS coordinate and heading.
struct DrivingMapBackgroundView: View {
    let coordinate: CLLocationCoordinate2D?
    let headingDegrees: Double
    let speedKmh: Int

    var body: some View {
        ZStack {
            MapKit3DRepresentable(
                coordinate: coordinate,
                headingDegrees: headingDegrees,
                speedKmh: speedKmh
            )
            .ignoresSafeArea()

            // Subtle dark horizon & vignette overlay so 3D RealityKit vehicles and HUD pop cleanly
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.06, blue: 0.10).opacity(0.88),
                    Color(red: 0.04, green: 0.06, blue: 0.10).opacity(0.32),
                    Color(red: 0.04, green: 0.06, blue: 0.10).opacity(0.58),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

private struct MapKit3DRepresentable: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D?
    let headingDegrees: Double
    let speedKmh: Int

    /// Default fallback coordinate (Hanoi) before first GPS fix indoors.
    private static let fallbackCoordinate = CLLocationCoordinate2D(latitude: 21.0285, longitude: 105.8542)

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        let config = MKStandardMapConfiguration(elevationStyle: .realistic, emphasisStyle: .muted)
        config.pointOfInterestFilter = .excludingAll
        config.showsTraffic = true
        mapView.preferredConfiguration = config

        mapView.overrideUserInterfaceStyle = .dark
        mapView.isUserInteractionEnabled = false
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.showsUserLocation = false
        mapView.isPitchEnabled = true
        mapView.isRotateEnabled = true

        let initialCenter = coordinate ?? Self.fallbackCoordinate
        let cam = MKMapCamera(
            lookingAtCenter: initialCenter,
            fromDistance: 105,
            pitch: 65,
            heading: headingDegrees
        )
        mapView.setCamera(cam, animated: false)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        let center = coordinate ?? Self.fallbackCoordinate
        let distance: CLLocationDistance = speedKmh <= 30 ? 95 : 155

        // Throttle small jittery updates to keep 60 FPS butter-smooth
        guard context.coordinator.shouldUpdate(center: center, heading: headingDegrees, distance: distance) else {
            return
        }

        // Offset look-at target slightly ahead of the car along current heading so VF6 sits lower-center
        let lookAheadCenter = offsetCoordinate(center, distanceMeters: speedKmh <= 30 ? 22 : 40, bearingDegrees: headingDegrees)
        let camera = MKMapCamera(
            lookingAtCenter: lookAheadCenter,
            fromDistance: distance,
            pitch: 65,
            heading: headingDegrees
        )
        mapView.setCamera(camera, animated: true)
    }

    private func offsetCoordinate(
        _ origin: CLLocationCoordinate2D,
        distanceMeters: Double,
        bearingDegrees: Double
    ) -> CLLocationCoordinate2D {
        let earthRadius = 6_371_000.0
        let angularDist = distanceMeters / earthRadius
        let bearing = bearingDegrees * .pi / 180.0
        let lat1 = origin.latitude * .pi / 180.0
        let lon1 = origin.longitude * .pi / 180.0

        let lat2 = asin(sin(lat1) * cos(angularDist) + cos(lat1) * sin(angularDist) * cos(bearing))
        let lon2 = lon1 + atan2(
            sin(bearing) * sin(angularDist) * cos(lat1),
            cos(angularDist) - sin(lat1) * sin(lat2)
        )
        return CLLocationCoordinate2D(latitude: lat2 * 180.0 / .pi, longitude: lon2 * 180.0 / .pi)
    }

    final class Coordinator {
        private var lastUpdateTime: CFTimeInterval = 0
        private var lastHeading: Double = -999

        func shouldUpdate(center: CLLocationCoordinate2D, heading: Double, distance: CLLocationDistance) -> Bool {
            let now = CACurrentMediaTime()
            let headingDelta = abs(heading - lastHeading)
            guard (now - lastUpdateTime) >= 0.25 || headingDelta >= 2.0 else {
                return false
            }
            lastUpdateTime = now
            lastHeading = heading
            return true
        }
    }
}
