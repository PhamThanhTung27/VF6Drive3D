import CoreGraphics
import CoreVideo
import Foundation

/// Physical mount position of a camera relative to the VinFast VF6 Plus body.
enum CameraMountPosition: String, CaseIterable, Codable, Identifiable {
    case front = "Trước"
    case rear = "Sau"
    case left = "Trái"
    case right = "Phải"
    case frontWide = "Wide 24mm"
    case frontUltraWide = "Ultra Wide 120°"

    var id: String { rawValue }
}

/// Extrinsic & intrinsic parameters of a camera source relative to VF6 center (0, 0).
/// Vehicle coordinate convention:
/// - X: +right, -left (meters)
/// - Z: +forward, -backward (meters)
/// - Yaw: 0° = forward (+Z), +90° = right (+X), -90° = left (-X), 180° = rear (-Z)
struct CameraExtrinsics: Hashable {
    let position: CameraMountPosition
    /// Lateral offset from VF6 centerline (meters)
    let offsetXMeters: Float
    /// Longitudinal offset from VF6 center (meters; VF6 length ≈ 4.24m -> front bumper ≈ +2.12m)
    let offsetZMeters: Float
    /// Height above ground plane (meters)
    let heightMeters: Float
    /// Horizontal facing angle relative to vehicle forward axis (degrees)
    let yawDegrees: Float
    /// Downward pitch angle relative to horizontal ground plane (degrees, positive = looking down)
    let pitchDownDegrees: Float
    /// Horizontal field of view of this camera/crop (degrees)
    let horizontalFOVDegrees: Float
    /// Normalized crop region inside the incoming video frame (top-left origin, 0...1).
    let cropROI: CGRect
    /// Preferred minimum and maximum reliable range (meters from camera)
    let minRangeMeters: Float
    let maxRangeMeters: Float

    /// Converts top-left normalized ROI to Vision's bottom-left normalized ROI.
    var visionRegionOfInterest: CGRect {
        CGRect(
            x: cropROI.origin.x,
            y: max(0.0, 1.0 - cropROI.origin.y - cropROI.size.height),
            width: cropROI.size.width,
            height: cropROI.size.height
        )
    }

    // MARK: - Presets for VinFast VF6 Plus (4.238m x 1.820m x 1.594m)

    /// 4-channel Quad-Split (2x2) HDMI/UVC capture from VF6 360° camera box.
    /// Layout: Top-Left = Front, Top-Right = Rear, Bottom-Left = Left, Bottom-Right = Right.
    static let vf6QuadSplit2x2: [CameraExtrinsics] = [
        CameraExtrinsics(
            position: .front,
            offsetXMeters: 0.0,
            offsetZMeters: 2.10,
            heightMeters: 0.68,
            yawDegrees: 0.0,
            pitchDownDegrees: 18.0,
            horizontalFOVDegrees: 130.0,
            cropROI: CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5),
            minRangeMeters: 0.4,
            maxRangeMeters: 25.0
        ),
        CameraExtrinsics(
            position: .rear,
            offsetXMeters: 0.0,
            offsetZMeters: -2.10,
            heightMeters: 0.92,
            yawDegrees: 180.0,
            pitchDownDegrees: 22.0,
            horizontalFOVDegrees: 130.0,
            cropROI: CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5),
            minRangeMeters: 0.4,
            maxRangeMeters: 22.0
        ),
        CameraExtrinsics(
            position: .left,
            offsetXMeters: -0.95,
            offsetZMeters: 0.45,
            heightMeters: 1.05,
            yawDegrees: -90.0,
            pitchDownDegrees: 32.0,
            horizontalFOVDegrees: 125.0,
            cropROI: CGRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5),
            minRangeMeters: 0.35,
            maxRangeMeters: 14.0
        ),
        CameraExtrinsics(
            position: .right,
            offsetXMeters: 0.95,
            offsetZMeters: 0.45,
            heightMeters: 1.05,
            yawDegrees: 90.0,
            pitchDownDegrees: 32.0,
            horizontalFOVDegrees: 125.0,
            cropROI: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            minRangeMeters: 0.35,
            maxRangeMeters: 14.0
        ),
    ]

    /// Factory VF6 360 screen split via HDMI capture:
    /// Left ~40% is 2D top-down stitched view, Right ~60% is active single-angle camera view.
    static let vf6FactoryRightPanelFront = CameraExtrinsics(
        position: .front,
        offsetXMeters: 0.0,
        offsetZMeters: 2.10,
        heightMeters: 0.68,
        yawDegrees: 0.0,
        pitchDownDegrees: 18.0,
        horizontalFOVDegrees: 130.0,
        cropROI: CGRect(x: 0.40, y: 0.08, width: 0.58, height: 0.80),
        minRangeMeters: 0.4,
        maxRangeMeters: 25.0
    )

    /// Full-frame single external UVC camera (e.g., front 360 feed or USB-C wide cam).
    static let externalSingleFront = CameraExtrinsics(
        position: .front,
        offsetXMeters: 0.0,
        offsetZMeters: 2.10,
        heightMeters: 0.68,
        yawDegrees: 0.0,
        pitchDownDegrees: 18.0,
        horizontalFOVDegrees: 130.0,
        cropROI: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
        minRangeMeters: 0.4,
        maxRangeMeters: 28.0
    )

    /// Built-in iPhone 17 Pro Max / iPad Pro M4 Wide 24mm mounted on dashboard.
    static let builtInWide24mm = CameraExtrinsics(
        position: .frontWide,
        offsetXMeters: 0.0,
        offsetZMeters: 0.45,
        heightMeters: 1.25,
        yawDegrees: 0.0,
        pitchDownDegrees: 0.0,
        horizontalFOVDegrees: 75.0,
        cropROI: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
        minRangeMeters: 0.8,
        maxRangeMeters: 50.0
    )

    /// Built-in iPhone 17 Pro Max Ultra Wide 120° mounted on dashboard.
    static let builtInUltraWide120 = CameraExtrinsics(
        position: .frontUltraWide,
        offsetXMeters: 0.0,
        offsetZMeters: 0.45,
        heightMeters: 1.25,
        yawDegrees: 0.0,
        pitchDownDegrees: 0.0,
        horizontalFOVDegrees: 115.0,
        cropROI: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
        minRangeMeters: 0.6,
        maxRangeMeters: 20.0
    )
}

/// Selectable layout when extracting video from the VF6 360° camera system via USB-C UVC.
enum Car360LayoutPreset: String, CaseIterable, Identifiable {
    case quadSplit2x2 = "4 Cam (2×2)"
    case vf6FactorySplit = "Màn 360 Zin"
    case singleFrontUVC = "1 Cam UVC"

    var id: String { rawValue }

    var extrinsicsList: [CameraExtrinsics] {
        switch self {
        case .quadSplit2x2:
            return CameraExtrinsics.vf6QuadSplit2x2
        case .vf6FactorySplit:
            return [CameraExtrinsics.vf6FactoryRightPanelFront]
        case .singleFrontUVC:
            return [CameraExtrinsics.externalSingleFront]
        }
    }
}

/// Active physical video input mode.
enum CameraInputMode: Equatable {
    case externalUVC(name: String)
    case builtInMultiCam
    case builtInSingleCam
    case unauthorized
    case unavailable

    var badgeText: String {
        switch self {
        case .externalUVC(let name):
            let shortName = name.count > 16 ? String(name.prefix(16)) + "…" : name
            return "UVC 360 • \(shortName)"
        case .builtInMultiCam:
            return "MultiCam 120°+24mm"
        case .builtInSingleCam:
            return "1-Cam Wide"
        case .unauthorized:
            return "Chưa cấp quyền Cam"
        case .unavailable:
            return "Không có Camera"
        }
    }

    var isExternalUVC: Bool {
        if case .externalUVC = self { return true }
        return false
    }
}

/// Single camera frame + its physical extrinsics ready for the AI pipeline.
struct CapturedCameraFrame {
    let pixelBuffer: CVPixelBuffer
    let extrinsics: CameraExtrinsics
    let timestamp: CFTimeInterval
    /// True when the camera is mounted rigidly to the car (external UVC) rather than the phone/iPad body.
    let isVehicleFixedCamera: Bool
}
