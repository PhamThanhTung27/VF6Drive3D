import Combine
import CoreLocation
import CoreMotion
import Foundation

/// Immutable thread-safe snapshot of live vehicle telemetry for off-main-thread AI queues.
struct TelemetrySnapshot {
    let speedMetersPerSec: Float
    let headingDegrees: Double
    let pitchRadians: Float
    let yawRateRadPerSec: Float
}

/// Reads real-time vehicle speed, GPS coordinate/heading, and device pitch/yaw rate (IMU)
/// directly from iPhone/iPad without requiring OBD-II.
final class TelemetryManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var speedKmh: Int = 0
    @Published var headingDegrees: Double = 0
    @Published var coordinate: CLLocationCoordinate2D?
    @Published var pitchRadians: Float = 0
    @Published var yawRateRadPerSec: Float = 0

    /// True when vehicle is in low-speed 360° maneuvering zone (<= 30 km/h).
    var isLowSpeedZone: Bool { speedKmh <= 30 }

    private let locationManager = CLLocationManager()
    private let motionManager = CMMotionManager()
    private let lock = NSLock()

    private var _snapshot = TelemetrySnapshot(
        speedMetersPerSec: 0,
        headingDegrees: 0,
        pitchRadians: 0,
        yawRateRadPerSec: 0
    )
    private var smoothedYawRate: Float = 0

    var snapshot: TelemetrySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
    }

    func start() {
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
        locationManager.startUpdatingHeading()

        if motionManager.isDeviceMotionAvailable {
            motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
            motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }

                // Compute camera downward tilt from gravity vector when mounted upright/landscape
                // on a dashboard holder: gravity.z ≈ 0 when vertical, negative when back camera tilts downward.
                let g = motion.gravity
                let planarMag = max(0.001, hypot(g.x, g.y))
                let cameraPitchDown = Float(atan2(-g.z, planarMag))

                // Vehicle yaw rate around the world vertical axis = dot(rotationRate, -gravity)
                let rr = motion.rotationRate
                let worldYawRate = Float(-(rr.x * g.x + rr.y * g.y + rr.z * g.z))
                self.smoothedYawRate = self.smoothedYawRate * 0.80 + worldYawRate * 0.20

                self.pitchRadians = cameraPitchDown
                self.yawRateRadPerSec = self.smoothedYawRate

                self.lock.lock()
                self._snapshot = TelemetrySnapshot(
                    speedMetersPerSec: self._snapshot.speedMetersPerSec,
                    headingDegrees: self._snapshot.headingDegrees,
                    pitchRadians: cameraPitchDown,
                    yawRateRadPerSec: self.smoothedYawRate
                )
                self.lock.unlock()
            }
        }
    }

    func stop() {
        locationManager.stopUpdatingLocation()
        locationManager.stopUpdatingHeading()
        motionManager.stopDeviceMotionUpdates()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        coordinate = latest.coordinate

        let speedMps = max(0.0, latest.speed)
        let kmh = Int((speedMps * 3.6).rounded())
        speedKmh = kmh

        // Prefer GPS course when moving > 4 km/h because magnetic compass can drift inside car cabins
        if latest.course >= 0, speedMps > 1.1 {
            headingDegrees = latest.course
        }

        lock.lock()
        _snapshot = TelemetrySnapshot(
            speedMetersPerSec: Float(speedMps),
            headingDegrees: headingDegrees,
            pitchRadians: _snapshot.pitchRadians,
            yawRateRadPerSec: _snapshot.yawRateRadPerSec
        )
        lock.unlock()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.trueHeading >= 0 else { return }
        // Use compass heading when stationary or crawling (< 4 km/h)
        if speedKmh < 4 {
            headingDegrees = newHeading.trueHeading
            lock.lock()
            _snapshot = TelemetrySnapshot(
                speedMetersPerSec: _snapshot.speedMetersPerSec,
                headingDegrees: newHeading.trueHeading,
                pitchRadians: _snapshot.pitchRadians,
                yawRateRadPerSec: _snapshot.yawRateRadPerSec
            )
            lock.unlock()
        }
    }
}
