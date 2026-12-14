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
    case trafficLight
    case stopSign
}

enum TrafficLightColor: String {
    case red
    case yellow
    case green
    case unknown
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
    /// Estimated heading yaw in radians (0 = aligned with VF6 forward axis)
    var yawRadians: Float = 0
    let confidence: Float
    let source: CameraMountPosition
    var trafficLightColor: TrafficLightColor? = nil
}

struct DetectionBox2D: Identifiable {
    let id = UUID()
    let kind: RoadObjectKind
    /// Normalized top-left rect (0...1) for drawing directly over the Cam PiP preview
    let rect: CGRect
}

/// Runs YOLOv11s (with YOLOv11n fallback), DepthAnythingV2SmallF16, Traffic Light Color classifier,
/// and real-time LaneDetector asynchronously on Apple Neural Engine.
final class VisionPipeline: ObservableObject {
    @Published var trackedObjects: [TrackedObject3D] = []
    @Published var latestBoxes2D: [DetectionBox2D] = []
    @Published var laneState: DetectedLaneState = DetectedLaneState()
    @Published var activeTrafficLight: TrafficLightColor? = nil
    @Published var inferenceFps: Int = 0
    @Published var yoloModelLabel: String = "Loading..."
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
    private let laneDetector = LaneDetector()

    /// Online-calibrated scale factor per camera lens converting DepthAnythingV2 inverse depth -> meters.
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
        var loadedYoloName = "No Model"
        var loadedDepth: VNCoreMLRequest?

        // 1. Prefer high-accuracy YOLOv11s, fallback to YOLOv11n
        if let (modelURL, name) = findCompiledModelWithName(candidates: ["yolo11s", "YOLOv11s", "yolo11n", "YOLOv11n"]),
           let mlModel = try? MLModel(contentsOf: modelURL, configuration: config),
           let vnModel = try? VNCoreMLModel(for: mlModel) {
            let req = VNCoreMLRequest(model: vnModel)
            req.imageCropAndScaleOption = .scaleFill
            loadedYolo = req
            loadedYoloName = name.uppercased()
        }

        // 2. Load DepthAnythingV2SmallF16 monocular depth estimator
        if let (depthURL, _) = findCompiledModelWithName(candidates: [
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
            self?.yoloModelLabel = loadedYoloName
            self?.isYoloModelLoaded = (loadedYolo != nil)
            self?.isDepthModelLoaded = (loadedDepth != nil)
        }
    }

    private func findCompiledModelWithName(candidates: [String]) -> (URL, String)? {
        for name in candidates {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return (url, name)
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

            // Real-time road lane detection on Wide camera frames
            var updatedLanes: DetectedLaneState?
            if frame.extrinsics.position == .frontWide || frame.extrinsics.position == .front {
                updatedLanes = self.laneDetector.detect(
                    pixelBuffer: frame.pixelBuffer,
                    extrinsics: frame.extrinsics,
                    cameraHeightMeters: effectiveHeight,
                    pitchDownRadians: effectivePitchDownRad,
                    projector: self.projector
                )
            }

            let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixelBuffer, orientation: .up)
            var requests: [VNRequest] = [yoloRequest]
            if let depthReq { requests.append(depthReq) }

            do {
                try handler.perform(requests)
                let observations = (yoloRequest.results as? [VNRecognizedObjectObservation]) ?? []
                let depthSampler = depthReq.flatMap { DepthMapSampler(observation: $0.results?.first) }

                struct CandidateDetection {
                    let kind: RoadObjectKind
                    let confidence: Float
                    let u: Float
                    let v: Float
                    let boxHeightNorm: Float
                    let rawIPM: Projector3D.ProjectedPoint?
                    let invDepth: Float?
                    let trafficColor: TrafficLightColor?
                }

                var candidates: [CandidateDetection] = []
                var boxes2D: [DetectionBox2D] = []
                candidates.reserveCapacity(observations.count)

                let hFovRad = frame.extrinsics.horizontalFOVDegrees * .pi / 180.0
                let twoTanHalfVFov = 2.0 * (tan(hFovRad / 2.0) / max(0.5, aspectRatio))

                for obs in observations {
                    guard let top = obs.labels.first, top.confidence > 0.28 else { continue }
                    guard let kind = Self.mapCocoLabel(top.identifier) else { continue }

                    let isElevated = (kind == .trafficLight || kind == .stopSign)
                    let u = Float(obs.boundingBox.midX)
                    let v = Float(1.0 - obs.boundingBox.minY)
                    let boxH = max(0.02, Float(obs.boundingBox.height))

                    let topLeftRect = CGRect(
                        x: obs.boundingBox.minX,
                        y: 1.0 - obs.boundingBox.maxY,
                        width: obs.boundingBox.width,
                        height: obs.boundingBox.height
                    )
                    boxes2D.append(DetectionBox2D(kind: kind, rect: topLeftRect))

                    let rawIPM = self.projector.projectToVehicleFrame(
                        u: u,
                        v: v,
                        aspectRatio: aspectRatio,
                        extrinsics: frame.extrinsics,
                        cameraHeightMeters: effectiveHeight,
                        pitchDownRadians: effectivePitchDownRad,
                        fusedCameraDepthMeters: nil,
                        isElevatedObject: isElevated
                    )

                    let invDepth = depthSampler?.sampleMedianInverseDepth(inVisionBox: obs.boundingBox)
                    let lightColor: TrafficLightColor? = (kind == .trafficLight)
                        ? Self.classifyTrafficLightColor(pixelBuffer: frame.pixelBuffer, visionBox: obs.boundingBox)
                        : nil

                    candidates.append(
                        CandidateDetection(
                            kind: kind,
                            confidence: top.confidence,
                            u: u,
                            v: v,
                            boxHeightNorm: boxH,
                            rawIPM: rawIPM,
                            invDepth: invDepth,
                            trafficColor: lightColor
                        )
                    )
                }

                // Online per-lens depth scale calibration anchored to confident ground-plane IPM points
                var scaleSamples: [Float] = []
                for c in candidates where c.kind != .trafficLight && c.kind != .stopSign {
                    if let ipm = c.rawIPM,
                       let invD = c.invDepth,
                       invD > 0.05,
                       c.v < 0.92,
                       ipm.cameraForwardMeters >= 1.5,
                       ipm.cameraForwardMeters <= 35.0 {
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

                let activeScale = self.depthScaleByCamera[frame.extrinsics.position]
                let raw3D: [TrackedObject3D] = candidates.compactMap { c in
                    let isElevated = (c.kind == .trafficLight || c.kind == .stopSign)
                    let metricDepth: Float? = {
                        guard let scale = activeScale,
                              let invD = c.invDepth,
                              invD > 0.03 else { return nil }
                        return scale / invD
                    }()

                    // Pinhole size-prior fallback so objects still render in 3D when tested handheld/indoors
                    let expectedHeight = Self.typicalHeightMeters(for: c.kind)
                    let boxDepthFallback = expectedHeight / max(0.04, c.boxHeightNorm * twoTanHalfVFov)

                    guard let pos = self.projector.projectToVehicleFrame(
                        u: c.u,
                        v: c.v,
                        aspectRatio: aspectRatio,
                        extrinsics: frame.extrinsics,
                        cameraHeightMeters: effectiveHeight,
                        pitchDownRadians: effectivePitchDownRad,
                        fusedCameraDepthMeters: metricDepth,
                        fallbackBoxDepthMeters: boxDepthFallback,
                        isElevatedObject: isElevated
                    ) else {
                        return nil
                    }

                    return TrackedObject3D(
                        id: UUID(),
                        kind: c.kind,
                        xMeters: pos.xMeters,
                        zMeters: pos.zMeters,
                        clearanceMeters: pos.clearanceMeters,
                        yawRadians: 0,
                        confidence: c.confidence,
                        source: frame.extrinsics.position,
                        trafficLightColor: c.trafficColor
                    )
                }

                let smoothed = self.tracker.update(
                    with: raw3D,
                    source: frame.extrinsics.position,
                    timestamp: frame.timestamp
                )
                let dominantLight = smoothed.first(where: {
                    $0.kind == .trafficLight && $0.trafficLightColor != nil && $0.trafficLightColor != .unknown
                })?.trafficLightColor

                self.updateFpsCounter()

                let isWide = (frame.extrinsics.position == .frontWide || frame.extrinsics.position == .front)
                DispatchQueue.main.async {
                    self.trackedObjects = smoothed
                    self.activeTrafficLight = dominantLight
                    if isWide {
                        self.latestBoxes2D = boxes2D
                    }
                    if let updatedLanes {
                        self.laneState = updatedLanes
                    }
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

    private static func typicalHeightMeters(for kind: RoadObjectKind) -> Float {
        switch kind {
        case .car: return 1.50
        case .motorbike: return 1.35
        case .truck: return 2.85
        case .person: return 1.70
        case .trafficLight: return 0.90
        case .stopSign: return 0.75
        }
    }

    private static func mapCocoLabel(_ label: String) -> RoadObjectKind? {
        switch label.lowercased() {
        case "car": return .car
        case "motorcycle", "bicycle": return .motorbike
        case "bus", "truck": return .truck
        case "person": return .person
        case "traffic light": return .trafficLight
        case "stop sign": return .stopSign
        default: return nil
        }
    }

    /// Samples RGB intensities in the detected traffic light bounding box to determine Red / Yellow / Green.
    private static func classifyTrafficLightColor(
        pixelBuffer: CVPixelBuffer,
        visionBox box: CGRect
    ) -> TrafficLightColor {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        else { return .unknown }

        let minX = max(0, Int(box.minX * CGFloat(width)))
        let maxX = min(width - 1, Int(box.maxX * CGFloat(width)))
        let topY = max(0, Int((1.0 - box.maxY) * CGFloat(height)))
        let botY = min(height - 1, Int((1.0 - box.minY) * CGFloat(height)))
        guard maxX > minX, botY > topY else { return .unknown }

        var redScore: Float = 0
        var yellowScore: Float = 0
        var greenScore: Float = 0

        let stepX = max(1, (maxX - minX) / 8)
        let stepY = max(1, (botY - topY) / 12)

        var y = topY
        while y <= botY {
            let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            var x = minX
            while x <= maxX {
                let offset = x * 4
                let b = Float(rowPtr[offset])
                let g = Float(rowPtr[offset + 1])
                let r = Float(rowPtr[offset + 2])

                if r > 170 && r > g * 1.45 && r > b * 1.45 {
                    redScore += (r - max(g, b))
                } else if r > 170 && g > 150 && b < 110 {
                    yellowScore += (r + g) * 0.5 - b
                } else if g > 165 && g > r * 1.25 && (g > b * 1.1 || b > 140) {
                    greenScore += (g - r)
                }
                x += stepX
            }
            y += stepY
        }

        let peak = max(redScore, max(yellowScore, greenScore))
        guard peak > 180 else { return .unknown }
        if peak == redScore { return .red }
        if peak == yellowScore { return .yellow }
        return .green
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

    func sampleMedianInverseDepth(inVisionBox box: CGRect) -> Float? {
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
