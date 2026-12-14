import SwiftUI

struct DrivingHUDView: View {
    @ObservedObject var cameraManager: MultiCamManager
    @ObservedObject var telemetry: TelemetryManager
    @ObservedObject var visionPipeline: VisionPipeline

    @State private var showPiP = true
    @State private var showCalibration = false
    @State private var isHybridMapEnabled = true

    private var nearestObject: TrackedObject3D? {
        visionPipeline.trackedObjects.first
    }

    var body: some View {
        ZStack {
            // Optional 3D City Map Background (Apple MapKit 3D Dark Mode)
            if isHybridMapEnabled {
                DrivingMapBackgroundView(
                    coordinate: telemetry.coordinate,
                    headingDegrees: telemetry.headingDegrees,
                    speedKmh: telemetry.speedKmh
                )
            }

            // 60 FPS 3D Driving Scene + Floating Distance Labels
            DrivingWorldView(
                trackedObjects: visionPipeline.trackedObjects,
                yawRateRadPerSec: telemetry.yawRateRadPerSec,
                speedKmh: telemetry.speedKmh,
                isHybridMapEnabled: isHybridMapEnabled
            )
            .ignoresSafeArea()

            // Minimalist Automotive HUD Overlay
            VStack {
                HStack(alignment: .top) {
                    // Left: Speedometer + Proximity Warning + Optional Live Camera PiP
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(telemetry.speedKmh)")
                                .font(.system(size: 46, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text("km/h")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text("D")
                                .font(.headline.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                        }

                        if let nearest = nearestObject, nearest.clearanceMeters < 3.0 {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(String(format: "Vật cản gần nhất: %.1fm", nearest.clearanceMeters))
                                    .font(.caption.bold())
                                    .monospacedDigit()
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                (nearest.clearanceMeters < 1.8 ? Color.red : Color.orange).opacity(0.85),
                                in: Capsule()
                            )
                        }

                        if showPiP, let cgImage = cameraManager.latestPreviewImage {
                            Image(decorative: cgImage, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 176, height: 99)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(.white.opacity(0.25), lineWidth: 1)
                                )
                        }
                    }

                    Spacer()

                    // Right: Hardware & AI Status Badge
                    HStack(spacing: 8) {
                        Circle()
                            .fill(visionPipeline.isYoloModelLoaded ? .green : .orange)
                            .frame(width: 8, height: 8)
                        Text(cameraManager.inputMode.badgeText)
                        Text("•")
                        Text(visionPipeline.isDepthModelLoaded ? "YOLO+Depth" : (visionPipeline.isYoloModelLoaded ? "YOLO+IPM" : "No Model"))
                        Text("•")
                        Text("\(visionPipeline.inferenceFps) FPS")
                            .monospacedDigit()
                    }
                    .font(.caption.monospaced())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                // Optional Quick Calibration Panel
                if showCalibration {
                    VStack(spacing: 10) {
                        if cameraManager.inputMode.isExternalUVC {
                            Picker("Bố cục UVC", selection: $cameraManager.uvcLayoutPreset) {
                                ForEach(Car360LayoutPreset.allCases) { preset in
                                    Text(preset.rawValue).tag(preset)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        HStack {
                            Text("Độ cao đặt máy: \(String(format: "%.2fm", visionPipeline.cameraHeightMeters))")
                                .frame(width: 165, alignment: .leading)
                            Slider(value: $visionPipeline.cameraHeightMeters, in: 0.6...1.7, step: 0.05)
                        }
                        HStack {
                            Text("Bù góc nghiêng: \(String(format: "%.1f°", visionPipeline.pitchOffsetDegrees))")
                                .frame(width: 165, alignment: .leading)
                            Slider(value: $visionPipeline.pitchOffsetDegrees, in: -12...12, step: 0.5)
                        }
                    }
                    .font(.caption)
                    .padding(14)
                    .frame(maxWidth: 440)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.bottom, 8)
                }

                // Bottom Control Pill
                HStack(spacing: 12) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            isHybridMapEnabled.toggle()
                        }
                    } label: {
                        Label(isHybridMapEnabled ? "Map 3D" : "Pure 3D", systemImage: isHybridMapEnabled ? "map.fill" : "cube.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isHybridMapEnabled ? .cyan.opacity(0.35) : .gray.opacity(0.25))

                    Button {
                        showPiP.toggle()
                        cameraManager.isPiPEnabled = showPiP
                    } label: {
                        Label("Cam PiP", systemImage: showPiP ? "video.fill" : "video.slash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(showPiP ? .cyan.opacity(0.35) : .gray.opacity(0.25))

                    Button {
                        showCalibration.toggle()
                    } label: {
                        Label("Hiệu chuẩn", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(showCalibration ? .cyan.opacity(0.35) : .gray.opacity(0.25))
                }
                .font(.caption.bold())
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 16)
            }
        }
        .onAppear {
            cameraManager.isPiPEnabled = showPiP
        }
    }
}
