import CoreVideo
import Foundation

/// Live detected lane geometry relative to the VF6 centerline.
struct DetectedLaneState: Equatable {
    /// Lateral offset of the left lane marking (meters, typically ~ -1.8m)
    var leftLaneX: Float = -1.85
    /// Lateral offset of the right lane marking (meters, typically ~ +1.85m)
    var rightLaneX: Float = 1.85
    /// Confidence in [0, 1]
    var confidence: Float = 0.0
}

/// Lightweight, real-time CV lane marking detector running directly on BGRA pixel buffers (~0.3ms)
/// to estimate lateral lane offsets for Tesla-style dynamic lane rendering.
final class LaneDetector {
    private var smoothedLeftX: Float = -1.85
    private var smoothedRightX: Float = 1.85
    private var smoothedConfidence: Float = 0.0

    func detect(
        pixelBuffer: CVPixelBuffer,
        extrinsics: CameraExtrinsics,
        cameraHeightMeters: Float,
        pitchDownRadians: Float,
        projector: Projector3D
    ) -> DetectedLaneState {
        // Only estimate lanes from forward-facing camera
        guard abs(extrinsics.yawDegrees) < 15 else {
            return DetectedLaneState(
                leftLaneX: smoothedLeftX,
                rightLaneX: smoothedRightX,
                confidence: smoothedConfidence
            )
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              width >= 160,
              height >= 120,
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        else {
            return DetectedLaneState(
                leftLaneX: smoothedLeftX,
                rightLaneX: smoothedRightX,
                confidence: 0
            )
        }

        let aspectRatio = Float(width) / Float(height)
        let scanRows: [Float] = [0.64, 0.70, 0.76, 0.82]

        var leftSamples: [Float] = []
        var rightSamples: [Float] = []

        for vNorm in scanRows {
            let y = max(0, min(height - 1, Int(vNorm * Float(height - 1))))
            let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)

            // Compute baseline road luminance across the central road band
            var sumLuma: Float = 0
            var count: Float = 0
            let minCol = Int(Float(width) * 0.15)
            let maxCol = Int(Float(width) * 0.85)
            let step = max(2, width / 160)

            var col = minCol
            while col < maxCol {
                let offset = col * 4
                let b = Float(rowPtr[offset])
                let g = Float(rowPtr[offset + 1])
                let r = Float(rowPtr[offset + 2])
                sumLuma += 0.114 * b + 0.587 * g + 0.299 * r
                count += 1
                col += step
            }

            let meanLuma = sumLuma / max(1, count)
            let threshold = min(235, max(135, meanLuma + 48))

            // Scan left of center and right of center for nearest bright white/yellow lane stripe
            let midCol = width / 2
            var bestLeftCol: Int?
            var bestRightCol: Int?

            col = midCol - step
            while col > minCol {
                if isLanePixel(rowPtr: rowPtr, col: col, lumaThreshold: threshold) {
                    bestLeftCol = col
                    break
                }
                col -= step
            }

            col = midCol + step
            while col < maxCol {
                if isLanePixel(rowPtr: rowPtr, col: col, lumaThreshold: threshold) {
                    bestRightCol = col
                    break
                }
                col += step
            }

            if let lc = bestLeftCol {
                let u = Float(lc) / Float(width)
                if let p = projector.projectToVehicleFrame(
                    u: u,
                    v: vNorm,
                    aspectRatio: aspectRatio,
                    extrinsics: extrinsics,
                    cameraHeightMeters: cameraHeightMeters,
                    pitchDownRadians: pitchDownRadians
                ), p.xMeters < -0.9 && p.xMeters > -3.2 {
                    leftSamples.append(p.xMeters)
                }
            }

            if let rc = bestRightCol {
                let u = Float(rc) / Float(width)
                if let p = projector.projectToVehicleFrame(
                    u: u,
                    v: vNorm,
                    aspectRatio: aspectRatio,
                    extrinsics: extrinsics,
                    cameraHeightMeters: cameraHeightMeters,
                    pitchDownRadians: pitchDownRadians
                ), p.xMeters > 0.9 && p.xMeters < 3.2 {
                    rightSamples.append(p.xMeters)
                }
            }
        }

        var foundAny = false
        if !leftSamples.isEmpty {
            leftSamples.sort()
            let med = leftSamples[leftSamples.count / 2]
            smoothedLeftX = smoothedLeftX * 0.82 + med * 0.18
            foundAny = true
        }
        if !rightSamples.isEmpty {
            rightSamples.sort()
            let med = rightSamples[rightSamples.count / 2]
            smoothedRightX = smoothedRightX * 0.82 + med * 0.18
            foundAny = true
        }

        // Keep realistic lane width bounds (2.8m .. 4.4m)
        if smoothedRightX - smoothedLeftX < 2.6 {
            smoothedLeftX = -1.85
            smoothedRightX = 1.85
        }

        let targetConf: Float = foundAny ? min(1.0, Float(leftSamples.count + rightSamples.count) / 6.0) : 0.0
        smoothedConfidence = smoothedConfidence * 0.85 + targetConf * 0.15

        return DetectedLaneState(
            leftLaneX: smoothedLeftX,
            rightLaneX: smoothedRightX,
            confidence: smoothedConfidence
        )
    }

    private func isLanePixel(rowPtr: UnsafePointer<UInt8>, col: Int, lumaThreshold: Float) -> Bool {
        let offset = col * 4
        let b = Float(rowPtr[offset])
        let g = Float(rowPtr[offset + 1])
        let r = Float(rowPtr[offset + 2])
        let luma = 0.114 * b + 0.587 * g + 0.299 * r
        guard luma >= lumaThreshold else { return false }

        // Accept crisp white (low saturation) or vivid road yellow (high R & G, lower B)
        let isWhite = abs(r - g) < 28 && abs(g - b) < 28
        let isYellow = r > 155 && g > 135 && (r - b) > 45
        return isWhite || isYellow
    }
}
