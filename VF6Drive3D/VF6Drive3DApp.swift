import SwiftUI
import UIKit

@main
struct VF6Drive3DApp: App {
    @StateObject private var cameraManager = MultiCamManager()
    @StateObject private var telemetry = TelemetryManager()
    @StateObject private var visionPipeline = VisionPipeline()

    var body: some Scene {
        WindowGroup {
            DrivingHUDView(
                cameraManager: cameraManager,
                telemetry: telemetry,
                visionPipeline: visionPipeline
            )
            .preferredColorScheme(.dark)
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                telemetry.start()
                cameraManager.onFrame = { frame in
                    visionPipeline.process(
                        frame: frame,
                        telemetry: telemetry.snapshot
                    )
                }
                cameraManager.start()
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
                cameraManager.stop()
                telemetry.stop()
            }
        }
    }
}
