import Combine
import CoreML
import CoreVideo
import Foundation
import QuartzCore
import Vision

enum RoadObjectKind: String {
    case car
    case motorbike
    case truck
    case person
}

struct TrackedObject3D: Identifiable {
    let id: UUID
    let kind: RoadObjectKind
    /// Lateral offset in VF6 vehicle frame (negative = left, positive = right)
    var xMeters: Float
    /// Longitudinal offset in VF6 vehicle frame (positive = ahead, negative = behind)
    var zMeters: Float
    /// Shortest distance from VF6 bumper/body perimeter (meters)
    var clearanceMeters: Float
    let confidence: Float
    let source: CameraMountPosition
}

/// Runs YOLOv11n and DepthAnythingV2SmallF16 asynchronously on Apple Neural Engine,
/// fusing monocular relative depth with online-calibrated ground-plane IPM.
final class VisionPipeline: ObservableObject {
    @Published var trackedObjects: [TrackedObject3D] = []
    @Published var inferenceFps: Int = 0
    @Published var isYoloModelLoaded: Bool = false
    @Published var isDepthModelLoaded: Bool = false

    // Calibration parameters adjustable from HUD & persisted across launches
    @Published var cameraHeightMeters: Float {
        didSet {
            lock.lock()
            lockedCameraHeightMeters = cameraHeightMeters
            lock.unlock()
            UserDefaults.standard.set(cameraHeightMeters, forKey: "vf6.cameraHeightMeters")
        }
    }

    @Published var pitchOffsetDegrees: Float {
        didSet {
            lock.lock()
            lockedPitchOffsetDegrees = pitchOffsetDegrees
            lock.unlock()
            UserDefaults.standard.set(pitchOffsetDegrees, forKey: "vf6.pitchOffsetDegrees")
        }
    }

    private let inferenceQueue = DispatchQueue(label: "vf6.coreml.queue", qos: .userInitiated)
    private let lock = NSLock()
    private var _isBusy = false
    private var lockedCameraHeightMeters: Float
    private var lockedPitchOffsetDegrees: Float

    private var yoloRequest: VNCoreMLRequest?
    private var depthRequest: VNCoreMLRequest?
    private let projector = Projector3D()
    private let tracker = ObjectTracker()

    /// Online-calibrated scale factor per camera lens converting DepthAnythingV2 inverse depth -> meters:
    /// metricDepth ≈ scale / max(invDepth, eps)
    private var depthScaleByCamera: [CameraMountPosition: Float] = [:]

    private var frameCount = 0
    private var lastFpsTimestamp = CACurrentMediaTime()

    init() {
        let savedHeight = UserDefaults.standard.object(forKey: "vf6.cameraHeightMeters") as? Float ?? 1.25
        let savedPitch = UserDefaults.standard.object(forKey: "vf6.pitchOffsetDegrees") as? Float ?? 0.0
        self.cameraHeightMeters = savedHeight
        self.pitchOffsetDegrees = savedPitch
        self.lockedCameraHeightMeters = savedHeight
        self.lockedPitchOffsetDegrees = savedPitch

        inferenceQueue.async { [weak self] in
            self?.loadModels()
        }
    }

    private func loadModels() {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine

        var loadedYolo: VNCoreMLRequest?
        var loadedDepth: VNCoreMLRequest?

        // 1. Load YOLOv11n object detector
        if let modelURL = findCompiledModel(named: ["yolo11n", "YOLOv11n"]),
           let mlModel = try? MLModel(contentsOf: modelURL, configuration: config),
           let vnModel = try? VNCoreMLModel(for: mlModel) {
            let req = VNCoreMLRequest(model: vnModel)
            req.imageCropAndScaleOption = .scaleFill
            loadedYolo = req
        }

        // 2. Load DepthAnythingV2SmallF16 monocular depth estimator
        if let depthURL = findCompiledModel(named: [
            "DepthAnythingV2SmallF16",
            "DepthAnythingV2SmallF16P8",
            "DepthAnythingV2Small",
        ]),
           let mlModel = try? MLModel(contentsOf: depthURL, configuration: config),
           let vnModel = try? VNCoreMLModel(for: mlModel) {
            let req = VNCoreMLRequest(model: vnModel)
            req.imageCropAndScaleOption = .scaleFill
            loadedDepth = req
        }

        lock.lock()
        self.yoloRequest = loadedYolo
        self.depthRequest = loadedDepth
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.isYoloModelLoaded = (loadedYolo != nil)
            self?.isDepthModelLoaded = (loadedDepth != nil)
        }
    }

    private func findCompiledModel(named candidates: [String]) -> URL? {
        for name in candidates {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return url
            }
        }
        return nil
    }

    func process(frame: CapturedCameraFrame, telemetry: TelemetrySnapshot) {
        lock.lock()
        guard !_isBusy, let yoloRequest else {
            lock.unlock()
            return
        }
        _isBusy = true
        let heightOverride = lockedCameraHeightMeters
        let pitchOffsetDeg = lockedPitchOffsetDegrees
        let depthReq = self.depthRequest
        lock.unlock()

        inferenceQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self._isBusy = false
                self.lock.unlock()
            }

            let roi = frame.extrinsics.visionRegionOfInterest
            yoloRequest.regionOfInterest = roi
            depthReq?.regionOfInterest = roi

            let bufWidth = Float(CVPixelBufferGetWidth(frame.pixelBuffer))
            let bufHeight = Float(CVPixelBufferGetHeight(frame.pixelBuffer))
            let roiWidth = bufWidth * Float(roi.width)
            let roiHeight = bufHeight * Float(roi.height)
            let aspectRatio = max(0.5, roiWidth / max(1.0, roiHeight))

            let effectiveHeight = frame.isVehicleFixedCamera
                ? frame.extrinsics.heightMeters
                : heightOverride
            let effectivePitchDownRad: Float = {
                if frame.isVehicleFixedCamera {
                    return (frame.extrinsics.pitchDownDegrees + pitchOffsetDeg) * .pi / 180.0
                } else {
                    return telemetry.pitchRadians + (pitchOffsetDeg * .pi / 180.0)
                }
            }()

            let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixelBuffer, orientation: .up)
            var requests: [VNRequest] = [yoloRequest]
            if let depthReq { requests.append(depthReq) }

            do {
                try handler.perform(requests)
                let observations = (yoloRequest.results as? [VNRecognizedObjectObservation]) ?? []
                let depthSampler = depthReq.flatMap { DepthMapSampler(observation: $0.results?.first) }

                // Pass 1: Extract YOLO detections + raw IPM distance + relative inverse depth
                struct CandidateDetection {
                    let kind: RoadObjectKind
                    let confidence: Float
                    let u: Float
                    let v: Float
                    let rawIPM: Projector3D.ProjectedPoint?
                    let invDepth: Float?
                }

                var candidates: [CandidateDetection] = []
                candidates.reserveCapacity(observations.count)

                for obs in observations {
                    guard let top = obs.labels.first, top.confidence > 0.35 else { continue }
                    guard let kind = Self.mapCocoLabel(top.identifier) else { continue }

                    let u = Float(obs.boundingBox.midX)
                    let v = Float(1.0 - obs.boundingBox.minY) // top-down normalized v

                    let rawIPM = self.projector.projectToVehicleFrame(
                        u: u,
                        v: v,
                        aspectRatio: aspectRatio,
                        extrinsics: frame.extrinsics,
                        cameraHeightMeters: effectiveHeight,
                        pitchDownRadians: effectivePitchDownRad,
                        fusedCameraDepthMeters: nil
                    )

                    let invDepth = depthSampler?.sampleMedianInverseDepth(inVisionBox: obs.boundingBox)
                    candidates.append(
                        CandidateDetection(
                            kind: kind,
                            confidence: top.confidence,
                            u: u,
                            v: v,
                            rawIPM: rawIPM,
                            invDepth: invDepth
                        )
                    )
                }

                // Pass 2: Online scale calibration anchoring DepthAnythingV2 to confident IPM points
                var scaleSamples: [Float] = []
                for c in candidates {
                    if let ipm = c.rawIPM,
                       let invD = c.invDepth,
                       invD > 0.05,
                       c.v < 0.92,
                       ipm.cameraForwardMeters >= 2.0,
                       ipm.cameraForwardMeters <= 32.0 {
                        scaleSamples.append(ipm.cameraForwardMeters * invD)
                    }
                }

                if !scaleSamples.isEmpty {
                    scaleSamples.sort()
                    let medianScale = scaleSamples[scaleSamples.count / 2]
                    let camKey = frame.extrinsics.position
                    if let current = self.depthScaleByCamera[camKey] {
                        self.depthScaleByCamera[camKey] = current * 0.85 + medianScale * 0.15
                    } else {
                        self.depthScaleByCamera[camKey] = medianScale
                    }
                }

                // Pass 3: Fuse calibrated Depth + IPM into final 3D coordinates
                let activeScale = self.depthScaleByCamera[frame.extrinsics.position]
                let raw3D: [TrackedObject3D] = candidates.compactMap { c in
                    let metricDepth: Float? = {
                        guard let scale = activeScale,
                              let invD = c.invDepth,
                              invD > 0.03 else { return nil }
                        return scale / invD
                    }()

                    guard let pos = self.projector.projectToVehicleFrame(
                        u: c.u,
                        v: c.v,
                        aspectRatio: aspectRatio,
                        extrinsics: frame.extrinsics,
                        cameraHeightMeters: effectiveHeight,
                        pitchDownRadians: effectivePitchDownRad,
                        fusedCameraDepthMeters: metricDepth
                    ) else {
                        return nil
                    }

                    return TrackedObject3D(
                        id: UUID(),
                        kind: c.kind,
                        xMeters: pos.xMeters,
                        zMeters: pos.zMeters,
                        clearanceMeters: pos.clearanceMeters,
                        confidence: c.confidence,
                        source: frame.extrinsics.position
                    )
                }

                let smoothed = self.tracker.update(
                    with: raw3D,
                    source: frame.extrinsics.position,
                    timestamp: frame.timestamp
                )
                self.updateFpsCounter()

                DispatchQueue.main.async {
                    self.trackedObjects = smoothed
                }
            } catch {
                // Ignore transient frame errors
            }
        }
    }

    private func updateFpsCounter() {
        frameCount += 1
        let now = CACurrentMediaTime()
        if now - lastFpsTimestamp >= 1.0 {
            let fps = frameCount
            frameCount = 0
            lastFpsTimestamp = now
            DispatchQueue.main.async {
                self.inferenceFps = fps
            }
        }
    }

    private static func mapCocoLabel(_ label: String) -> RoadObjectKind? {
        switch label.lowercased() {
        case "car": return .car
        case "motorcycle", "bicycle": return .motorbike
        case "bus", "truck": return .truck
        case "person": return .person
        default: return nil
        }
    }
}

// MARK: - DepthAnythingV2 Output Sampler (Supports CVPixelBuffer & MLMultiArray)

private struct DepthMapSampler {
    private let pixelBuffer: CVPixelBuffer?
    private let multiArray: MLMultiArray?

    init?(observation: VNObservation?) {
        if let pbObs = observation as? VNPixelBufferObservation {
            self.pixelBuffer = pbObs.pixelBuffer
            self.multiArray = nil
        } else if let fvObs = observation as? VNCoreMLFeatureValueObservation,
                  let arr = fvObs.featureValue.multiArrayValue {
            self.pixelBuffer = nil
            self.multiArray = arr
        } else {
            return nil
        }
    }

    /// Samples a 3x3 grid in the lower-center torso/bumper area of a Vision boundingBox (bottom-left origin)
    /// and returns the median inverse-depth value (higher = closer to camera).
    func sampleMedianInverseDepth(inVisionBox box: CGRect) -> Float? {
        // Sample around center-X and 25%..55% up from the bottom of the object
        let uPoints: [Float] = [
            Float(box.midX - box.width * 0.12),
            Float(box.midX),
            Float(box.midX + box.width * 0.12),
        ]
        let vPoints: [Float] = [
            Float(1.0 - (box.minY + box.height * 0.25)),
            Float(1.0 - (box.minY + box.height * 0.40)),
            Float(1.0 - (box.minY + box.height * 0.55)),
        ]

        var samples: [Float] = []
        samples.reserveCapacity(9)

        if let pb = pixelBuffer {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

            let width = CVPixelBufferGetWidth(pb)
            let height = CVPixelBufferGetHeight(pb)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let format = CVPixelBufferGetPixelFormatType(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb), width > 0, height > 0 else { return nil }

            for v in vPoints {
                let row = max(0, min(height - 1, Int(v * Float(height - 1))))
                let rowPtr = base.advanced(by: row * bytesPerRow)
                for u in uPoints {
                    let col = max(0, min(width - 1, Int(u * Float(width - 1))))
                    if let val = readPixel(rowPtr: rowPtr, col: col, format: format), val.isFinite, val > 0 {
                        samples.append(val)
                    }
                }
            }
        } else if let arr = multiArray {
            let shape = arr.shape.map(\.intValue)
            guard shape.count >= 2 else { return nil }
            let height = shape[shape.count - 2]
            let width = shape[shape.count - 1]
            guard width > 0, height > 0 else { return nil }

            for v in vPoints {
                let row = max(0, min(height - 1, Int(v * Float(height - 1))))
                for u in uPoints {
                    let col = max(0, min(width - 1, Int(u * Float(width - 1))))
                    let index = row * width + col
                    if index < arr.count {
                        let val = arr[index].floatValue
                        if val.isFinite, val > 0 {
                            samples.append(val)
                        }
                    }
                }
            }
        }

        guard !samples.isEmpty else { return nil }
        samples.sort()
        return samples[samples.count / 2]
    }

    private func readPixel(rowPtr: UnsafeMutableRawPointer, col: Int, format: OSType) -> Float? {
        switch format {
        case kCVPixelFormatType_OneComponent32Float:
            return rowPtr.assumingMemoryBound(to: Float.self)[col]
        case kCVPixelFormatType_OneComponent16Half:
            let bits = rowPtr.assumingMemoryBound(to: UInt16.self)[col]
            return Self.halfToFloat(bits)
        case kCVPixelFormatType_OneComponent8:
            return Float(rowPtr.assumingMemoryBound(to: UInt8.self)[col]) / 255.0
        default:
            return nil
        }
    }

    /// IEEE-754 binary16 -> Float32 conversion (safe on both arm64 iPhone and x86_64 simulator).
    private static func halfToFloat(_ h: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: h))
        #else
        let sign = UInt32((h & 0x8000) >> 15)
        let exp = UInt32((h & 0x7C00) >> 10)
        let mant = UInt32(h & 0x03FF)
        if exp == 0 {
            return (sign == 0 ? 1.0 : -1.0) * Float(mant) * powf(2.0, -24.0)
        } else if exp == 31 {
            return mant == 0 ? (sign == 0 ? .infinity : -.infinity) : .nan
        }
        let bits = (sign << 31) | ((exp + 112) << 23) | (mant << 13)
        return Float(bitPattern: bits)
        #endif
    }
}
