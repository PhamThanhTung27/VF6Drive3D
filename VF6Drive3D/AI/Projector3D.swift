import Foundation
import simd

/// Projects 2D image coordinates onto the flat road ground plane using an exact pinhole model,
/// optionally fuses monocular metric depth, and transforms coordinates into the VF6 vehicle frame.
struct Projector3D {
    /// VinFast VF6 Plus half-dimensions for computing real bumper/body clearance (meters).
    static let vf6HalfWidth: Float = 0.91   // 1.820m / 2
    static let vf6HalfLength: Float = 2.12  // 4.238m / 2

    struct ProjectedPoint {
        /// Lateral offset in VF6 vehicle frame (negative = left, positive = right)
        let xMeters: Float
        /// Longitudinal offset in VF6 vehicle frame (positive = ahead, negative = behind)
        let zMeters: Float
        /// Distance from the camera along its optical forward axis (meters)
        let cameraForwardMeters: Float
        /// Shortest clearance from VF6 bumper/body perimeter (meters)
        let clearanceMeters: Float
    }

    /// Projects normalized ROI coordinates (u: 0..1 left->right, v: 0..1 top->bottom) into VF6 3D space.
    /// If `fusedCameraDepthMeters` is provided (from DepthAnythingV2 calibrated online), it is fused
    /// with ground-plane IPM for much higher accuracy on slopes or occluded wheels.
    func projectToVehicleFrame(
        u: Float,
        v: Float,
        aspectRatio: Float,
        extrinsics: CameraExtrinsics,
        cameraHeightMeters: Float,
        pitchDownRadians: Float,
        fusedCameraDepthMeters: Float? = nil
    ) -> ProjectedPoint? {
        let hFovRad = extrinsics.horizontalFOVDegrees * .pi / 180.0
        let halfHFovTan = tan(hFovRad / 2.0)
        let halfVFovTan = halfHFovTan / max(0.5, aspectRatio)

        // Exact pinhole ray angles relative to optical center
        let yawCamRad = atan(2.0 * (u - 0.5) * halfHFovTan)
        let pitchRelRad = atan(2.0 * (v - 0.5) * halfVFovTan)
        let downAngle = pitchRelRad + pitchDownRadians

        let ipmZ: Float? = {
            guard downAngle > 0.018 else { return nil }
            let z = cameraHeightMeters / tan(downAngle)
            guard z.isFinite, z >= extrinsics.minRangeMeters, z <= extrinsics.maxRangeMeters else {
                return nil
            }
            return z
        }()

        let zCam: Float
        if let depthZ = fusedCameraDepthMeters,
           depthZ.isFinite,
           depthZ >= extrinsics.minRangeMeters,
           depthZ <= extrinsics.maxRangeMeters {
            if let ipmZ {
                // Near bottom edge of frame, wheels are often clipped -> trust Depth more
                let depthWeight: Float = (v >= 0.93) ? 0.85 : 0.60
                zCam = depthZ * depthWeight + ipmZ * (1.0 - depthWeight)
            } else {
                zCam = depthZ
            }
        } else if let ipmZ {
            zCam = ipmZ
        } else {
            return nil
        }

        let xCam = zCam * tan(yawCamRad)

        // Rotate camera-local (xCam, zCam) into VF6 vehicle frame using camera yaw
        let yawMountRad = extrinsics.yawDegrees * .pi / 180.0
        let cosY = cos(yawMountRad)
        let sinY = sin(yawMountRad)

        let xVehicle = xCam * cosY + zCam * sinY + extrinsics.offsetXMeters
        let zVehicle = -xCam * sinY + zCam * cosY + extrinsics.offsetZMeters
        let clearance = Self.bumperClearance(x: xVehicle, z: zVehicle)

        return ProjectedPoint(
            xMeters: xVehicle,
            zMeters: zVehicle,
            cameraForwardMeters: zCam,
            clearanceMeters: clearance
        )
    }

    /// Shortest Euclidean distance from point (x, z) to the VF6 vehicle body perimeter.
    static func bumperClearance(x: Float, z: Float) -> Float {
        let dx = max(0.0, abs(x) - vf6HalfWidth)
        let dz = max(0.0, abs(z) - vf6HalfLength)
        return hypot(dx, dz)
    }
}

/// 1-to-1 greedy nearest-neighbor tracker with Exponential Moving Average (EMA) smoothing
/// and short-TTL multi-camera fusion so alternating lenses (Wide + Ultra Wide or 4-cam 360°)
/// merge seamlessly without flickering or duplicate UUID collisions.
final class ObjectTracker {
    private struct TrackState {
        var object: TrackedObject3D
        var source: CameraMountPosition
        var lastSeen: CFTimeInterval
    }

    private var tracks: [UUID: TrackState] = [:]
    private let alpha: Float = 0.38
    private let matchThresholdMeters: Float = 2.8
    /// Keeps objects from other lenses alive briefly while lenses alternate (~30 FPS total).
    private let crossLensTTL: CFTimeInterval = 0.40

    func update(
        with detections: [TrackedObject3D],
        source: CameraMountPosition,
        timestamp: CFTimeInterval
    ) -> [TrackedObject3D] {
        // Expire stale tracks from all cameras
        tracks = tracks.filter { (_, state) in
            let maxAge = (state.source == source) ? 0.20 : crossLensTTL
            return (timestamp - state.lastSeen) <= maxAge
        }

        // Build all candidate (detectionIndex, trackID, distance) pairs and greedily assign 1-to-1
        var candidates: [(detIdx: Int, trackID: UUID, dist: Float)] = []
        for (idx, det) in detections.enumerated() {
            for (trackID, state) in tracks where state.object.kind == det.kind {
                let d = distance(state.object, det)
                if d < matchThresholdMeters {
                    candidates.append((idx, trackID, d))
                }
            }
        }
        candidates.sort { $0.dist < $1.dist }

        var matchedDetIndices = Set<Int>()
        var matchedTrackIDs = Set<UUID>()

        for pair in candidates {
            guard !matchedDetIndices.contains(pair.detIdx),
                  !matchedTrackIDs.contains(pair.trackID),
                  let existing = tracks[pair.trackID]
            else { continue }

            matchedDetIndices.insert(pair.detIdx)
            matchedTrackIDs.insert(pair.trackID)

            let det = detections[pair.detIdx]
            let smoothX = existing.object.xMeters * (1 - alpha) + det.xMeters * alpha
            let smoothZ = existing.object.zMeters * (1 - alpha) + det.zMeters * alpha
            let clearance = Projector3D.bumperClearance(x: smoothX, z: smoothZ)

            let updated = TrackedObject3D(
                id: existing.object.id,
                kind: det.kind,
                xMeters: smoothX,
                zMeters: smoothZ,
                clearanceMeters: clearance,
                confidence: det.confidence,
                source: source
            )
            tracks[pair.trackID] = TrackState(object: updated, source: source, lastSeen: timestamp)
        }

        // Create new tracks for unmatched detections
        for (idx, det) in detections.enumerated() where !matchedDetIndices.contains(idx) {
            tracks[det.id] = TrackState(object: det, source: source, lastSeen: timestamp)
        }

        // Drop tracks belonging to this same camera that were missed for > 0.18s
        tracks = tracks.filter { (id, state) in
            if state.source == source && !matchedTrackIDs.contains(id) {
                return (timestamp - state.lastSeen) <= 0.18
            }
            return true
        }

        return tracks.values
            .map(\.object)
            .sorted { $0.clearanceMeters < $1.clearanceMeters }
    }

    private func distance(_ a: TrackedObject3D, _ b: TrackedObject3D) -> Float {
        hypot(a.xMeters - b.xMeters, a.zMeters - b.zMeters)
    }
}
