import AVFoundation
import Combine
import CoreImage
import QuartzCore
import UIKit

/// Captures simultaneous Ultra Wide (120°) + Wide (24mm) feeds on iPhone 17 Pro Max,
/// automatically supports external USB-C UVC capture cards (e.g., future VF6 360° feed on iPad Pro M4),
/// and falls back to single back Wide camera on devices without MultiCam.
final class MultiCamManager: NSObject, ObservableObject {
    @Published var inputMode: CameraInputMode = .builtInSingleCam
    @Published var isMultiCamActive = false
    @Published var latestPreviewImage: CGImage?
    @Published var uvcLayoutPreset: Car360LayoutPreset = .quadSplit2x2 {
        didSet {
            lock.lock()
            lockedUvcLayoutPreset = uvcLayoutPreset
            lock.unlock()
            UserDefaults.standard.set(uvcLayoutPreset.rawValue, forKey: "vf6.uvcLayoutPreset")
        }
    }

    /// Thread-safe toggle controlled by HUD to avoid wasted CIContext work when PiP is hidden.
    var isPiPEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isPiPEnabled
        }
        set {
            lock.lock()
            _isPiPEnabled = newValue
            lock.unlock()
            if !newValue {
                DispatchQueue.main.async { [weak self] in
                    self?.latestPreviewImage = nil
                }
            }
        }
    }

    var onFrame: ((CapturedCameraFrame) -> Void)?

    private var session: AVCaptureSession?
    private let videoQueue = DispatchQueue(label: "vf6.camera.queue", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()

    private var _isPiPEnabled = true
    private var lockedUvcLayoutPreset: Car360LayoutPreset = .quadSplit2x2
    private var uvcQuadIndex = 0
    private var lastPreviewTimestamp: CFTimeInterval = 0
    private var orientationObserver: NSObjectProtocol?

    private var wideOutput: AVCaptureVideoDataOutput?
    private var ultraWideOutput: AVCaptureVideoDataOutput?
    private var externalOutput: AVCaptureVideoDataOutput?

    override init() {
        super.init()
        if let saved = UserDefaults.standard.string(forKey: "vf6.uvcLayoutPreset"),
           let preset = Car360LayoutPreset(rawValue: saved) {
            self.uvcLayoutPreset = preset
            self.lockedUvcLayoutPreset = preset
        }

        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let orientation = UIDevice.current.orientation
            self?.videoQueue.async {
                self?.updateConnectionsRotation(for: orientation)
            }
        }
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            videoQueue.async { [weak self] in
                self?.configureAndStartSession()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.videoQueue.async { self.configureAndStartSession() }
                } else {
                    DispatchQueue.main.async {
                        self.inputMode = .unauthorized
                        self.isMultiCamActive = false
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.inputMode = .unauthorized
                self.isMultiCamActive = false
            }
        }
    }

    func stop() {
        videoQueue.async { [weak self] in
            self?.session?.stopRunning()
        }
    }

    private func configureAndStartSession() {
        session?.stopRunning()
        wideOutput = nil
        ultraWideOutput = nil
        externalOutput = nil

        // 1. Prefer External USB-C UVC capture card if plugged in (iPadOS 17+ / iOS 17+)
        if let externalCam = discoverExternalUVCDevice() {
            setupExternalUVCSession(device: externalCam)
            return
        }

        // 2. Primary target: iPhone 17 Pro Max simultaneous Ultra Wide + Wide MultiCam
        if AVCaptureMultiCamSession.isMultiCamSupported {
            setupMultiCamSession()
        } else {
            // 3. Fallback: Single back Wide camera (e.g. iPad Pro M4 standalone)
            setupSingleCamSession()
        }
    }

    private func discoverExternalUVCDevice() -> AVCaptureDevice? {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return nil }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.first
    }

    private func setupExternalUVCSession(device: AVCaptureDevice) {
        let uvcSession = AVCaptureSession()
        uvcSession.beginConfiguration()
        if uvcSession.canSetSessionPreset(.hd1920x1080) {
            uvcSession.sessionPreset = .hd1920x1080
        } else if uvcSession.canSetSessionPreset(.hd1280x720) {
            uvcSession.sessionPreset = .hd1280x720
        }

        guard
            let input = try? AVCaptureDeviceInput(device: device),
            uvcSession.canAddInput(input)
        else {
            uvcSession.commitConfiguration()
            setupSingleCamSession()
            return
        }

        uvcSession.addInput(input)
        let output = makeVideoOutput()
        guard uvcSession.canAddOutput(output) else {
            uvcSession.commitConfiguration()
            setupSingleCamSession()
            return
        }

        uvcSession.addOutput(output)
        uvcSession.commitConfiguration()
        uvcSession.startRunning()

        self.externalOutput = output
        self.session = uvcSession

        let deviceName = device.localizedName
        DispatchQueue.main.async {
            self.inputMode = .externalUVC(name: deviceName)
            self.isMultiCamActive = false
        }
    }

    private func setupMultiCamSession() {
        let multiSession = AVCaptureMultiCamSession()
        multiSession.beginConfiguration()

        guard
            let wideDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            let ultraWideDevice = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
            let wideInput = try? AVCaptureDeviceInput(device: wideDevice),
            let ultraWideInput = try? AVCaptureDeviceInput(device: ultraWideDevice),
            multiSession.canAddInput(wideInput),
            multiSession.canAddInput(ultraWideInput)
        else {
            multiSession.commitConfiguration()
            setupSingleCamSession()
            return
        }

        // Pick lightweight 720p/1080p 30fps MultiCam-supported formats to stay within hardware cost
        configureMultiCamFormat(for: wideDevice, targetWidth: 1280)
        configureMultiCamFormat(for: ultraWideDevice, targetWidth: 1280)

        multiSession.addInputWithNoConnections(wideInput)
        multiSession.addInputWithNoConnections(ultraWideInput)

        let wideOut = makeVideoOutput()
        let ultraOut = makeVideoOutput()

        guard
            multiSession.canAddOutput(wideOut),
            multiSession.canAddOutput(ultraOut),
            let widePort = wideInput.ports(
                for: .video,
                sourceDeviceType: .builtInWideAngleCamera,
                sourceDevicePosition: .back
            ).first,
            let ultraPort = ultraWideInput.ports(
                for: .video,
                sourceDeviceType: .builtInUltraWideCamera,
                sourceDevicePosition: .back
            ).first
        else {
            multiSession.commitConfiguration()
            setupSingleCamSession()
            return
        }

        multiSession.addOutputWithNoConnections(wideOut)
        multiSession.addOutputWithNoConnections(ultraOut)

        let wideConn = AVCaptureConnection(inputPorts: [widePort], output: wideOut)
        let ultraConn = AVCaptureConnection(inputPorts: [ultraPort], output: ultraOut)
        configureLandscapeRotation(on: wideConn)
        configureLandscapeRotation(on: ultraConn)

        if multiSession.canAddConnection(wideConn) { multiSession.addConnection(wideConn) }
        if multiSession.canAddConnection(ultraConn) { multiSession.addConnection(ultraConn) }

        multiSession.commitConfiguration()
        multiSession.startRunning()

        self.wideOutput = wideOut
        self.ultraWideOutput = ultraOut
        self.session = multiSession

        DispatchQueue.main.async {
            self.inputMode = .builtInMultiCam
            self.isMultiCamActive = true
        }
    }

    private func setupSingleCamSession() {
        let singleSession = AVCaptureSession()
        singleSession.beginConfiguration()
        if singleSession.canSetSessionPreset(.hd1280x720) {
            singleSession.sessionPreset = .hd1280x720
        }

        guard
            let backCam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            let input = try? AVCaptureDeviceInput(device: backCam),
            singleSession.canAddInput(input)
        else {
            singleSession.commitConfiguration()
            DispatchQueue.main.async {
                self.inputMode = .unavailable
                self.isMultiCamActive = false
            }
            return
        }

        singleSession.addInput(input)
        let output = makeVideoOutput()
        if singleSession.canAddOutput(output) {
            singleSession.addOutput(output)
            if let conn = output.connection(with: .video) {
                configureLandscapeRotation(on: conn)
            }
            self.wideOutput = output
        }

        singleSession.commitConfiguration()
        singleSession.startRunning()
        self.session = singleSession

        DispatchQueue.main.async {
            self.inputMode = .builtInSingleCam
            self.isMultiCamActive = false
        }
    }

    private func configureMultiCamFormat(for device: AVCaptureDevice, targetWidth: Int32) {
        let candidates = device.formats.filter { format in
            guard format.isMultiCamSupported else { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dims.width >= targetWidth && dims.width <= 1920 && dims.width > dims.height
        }
        guard let chosen = candidates.min(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(da.width - targetWidth) < abs(db.width - targetWidth)
        }) else { return }

        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen
            let fps30 = CMTime(value: 1, timescale: 30)
            if chosen.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 30 }) {
                device.activeVideoMinFrameDuration = fps30
                device.activeVideoMaxFrameDuration = fps30
            }
            device.unlockForConfiguration()
        } catch {
            // Keep default format if locking fails
        }
    }

    private func configureLandscapeRotation(on connection: AVCaptureConnection, angle: CGFloat = 0) {
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    private func updateConnectionsRotation(for deviceOrientation: UIDeviceOrientation) {
        let angle: CGFloat
        switch deviceOrientation {
        case .landscapeRight:
            angle = 180
        case .landscapeLeft:
            angle = 0
        default:
            return
        }
        if let conn = wideOutput?.connection(with: .video) {
            configureLandscapeRotation(on: conn, angle: angle)
        }
        if let conn = ultraWideOutput?.connection(with: .video) {
            configureLandscapeRotation(on: conn, angle: angle)
        }
    }

    private func makeVideoOutput() -> AVCaptureVideoDataOutput {
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: videoQueue)
        return out
    }
}

extension MultiCamManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()

        if output == externalOutput {
            lock.lock()
            let preset = lockedUvcLayoutPreset
            lock.unlock()

            let list = preset.extrinsicsList
            let extrinsics = list[uvcQuadIndex % list.count]
            uvcQuadIndex = (uvcQuadIndex + 1) % list.count

            onFrame?(
                CapturedCameraFrame(
                    pixelBuffer: pixelBuffer,
                    extrinsics: extrinsics,
                    timestamp: now,
                    isVehicleFixedCamera: true
                )
            )
            updatePreviewIfNeeded(pixelBuffer: pixelBuffer, now: now)
            return
        }

        let isUltraWide = (output == ultraWideOutput)
        let extrinsics: CameraExtrinsics = isUltraWide ? .builtInUltraWide120 : .builtInWide24mm
        onFrame?(
            CapturedCameraFrame(
                pixelBuffer: pixelBuffer,
                extrinsics: extrinsics,
                timestamp: now,
                isVehicleFixedCamera: false
            )
        )

        // Update PiP preview from Wide camera (throttled to ~15 FPS to protect 60 FPS 3D render)
        if !isUltraWide {
            updatePreviewIfNeeded(pixelBuffer: pixelBuffer, now: now)
        }
    }

    private func updatePreviewIfNeeded(pixelBuffer: CVPixelBuffer, now: CFTimeInterval) {
        guard isPiPEnabled, now - lastPreviewTimestamp >= (1.0 / 15.0) else { return }
        lastPreviewTimestamp = now

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
            DispatchQueue.main.async { [weak self] in
                self?.latestPreviewImage = cgImage
            }
        }
    }
}
