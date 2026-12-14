import Combine
import RealityKit
import SwiftUI
import UIKit

/// Screen-space projected label for a tracked 3D road object.
struct ProjectedObjectLabel: Identifiable {
    let id: UUID
    let kind: RoadObjectKind
    let clearanceMeters: Float
    let screenPoint: CGPoint

    var formattedDistance: String {
        if clearanceMeters < 10.0 {
            return String(format: "%.1fm", clearanceMeters)
        } else {
            return String(format: "%.0fm", clearanceMeters)
        }
    }

    var alertLevel: ProximityAlertLevel {
        if kind == .trafficLight || kind == .stopSign { return .normal }
        if clearanceMeters < 1.8 { return .danger }
        if clearanceMeters < 4.0 { return .caution }
        return .normal
    }
}

enum ProximityAlertLevel {
    case danger
    case caution
    case normal

    var badgeColor: Color {
        switch self {
        case .danger: return Color(red: 0.98, green: 0.24, blue: 0.28)
        case .caution: return Color(red: 0.98, green: 0.68, blue: 0.16)
        case .normal: return Color(red: 0.16, green: 0.78, blue: 0.98)
        }
    }
}

/// Renders the Full Tesla FSD 60 FPS 3D Driving Scene:
/// - Detailed VinFast VF6 Plus with spinning wheels & V-wing LEDs
/// - Detailed 3D cars, motorbikes, trucks, pedestrians, and live Red/Yellow/Green traffic lights
/// - Dynamic curved lane markings + speed-linked scrolling road dashes + curved trajectory ribbon
/// - Interactive drag-to-orbit 3D camera (double-tap to reset)
struct DrivingWorldView: View {
    let trackedObjects: [TrackedObject3D]
    let laneState: DetectedLaneState
    let yawRateRadPerSec: Float
    let speedKmh: Int
    let isHybridMapEnabled: Bool

    @State private var projectedLabels: [ProjectedObjectLabel] = []
    @State private var orbitYaw: Float = 0
    @State private var orbitPitch: Float = 0
    @State private var dragStartYaw: Float = 0
    @State private var dragStartPitch: Float = 0

    var body: some View {
        ZStack {
            DrivingARViewContainer(
                trackedObjects: trackedObjects,
                laneState: laneState,
                yawRateRadPerSec: yawRateRadPerSec,
                speedKmh: speedKmh,
                isHybridMapEnabled: isHybridMapEnabled,
                orbitYaw: orbitYaw,
                orbitPitch: orbitPitch,
                onProjectedLabels: { labels in
                    projectedLabels = labels
                }
            )
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        let newYaw = dragStartYaw - Float(value.translation.width) * 0.006
                        let newPitch = dragStartPitch + Float(value.translation.height) * 0.004
                        orbitYaw = max(-1.35, min(1.35, newYaw))
                        orbitPitch = max(-0.25, min(0.65, newPitch))
                    }
                    .onEnded { _ in
                        dragStartYaw = orbitYaw
                        dragStartPitch = orbitPitch
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.35)) {
                    orbitYaw = 0
                    orbitPitch = 0
                    dragStartYaw = 0
                    dragStartPitch = 0
                }
            }

            // Crisp SwiftUI floating distance labels projected from 3D RealityKit coordinates
            GeometryReader { geo in
                ForEach(projectedLabels) { label in
                    if label.screenPoint.x > 24,
                       label.screenPoint.x < geo.size.width - 24,
                       label.screenPoint.y > 44,
                       label.screenPoint.y < geo.size.height - 44 {
                        DistancePillView(label: label)
                            .position(label.screenPoint)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct DistancePillView: View {
    let label: ProjectedObjectLabel

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(label.alertLevel.badgeColor)
                .frame(width: 6, height: 6)
            Text(label.formattedDistance)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.black.opacity(0.68), in: Capsule())
        .overlay(
            Capsule()
                .stroke(label.alertLevel.badgeColor.opacity(0.75), lineWidth: 1)
        )
    }
}

// MARK: - RealityKit Container

private struct DrivingARViewContainer: UIViewRepresentable {
    let trackedObjects: [TrackedObject3D]
    let laneState: DetectedLaneState
    let yawRateRadPerSec: Float
    let speedKmh: Int
    let isHybridMapEnabled: Bool
    let orbitYaw: Float
    let orbitPitch: Float
    let onProjectedLabels: ([ProjectedObjectLabel]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProjectedLabels: onProjectedLabels)
    }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero, cameraMode: .nonAR, automaticallyConfigureSession: false)
        arView.isOpaque = false
        arView.backgroundColor = .clear

        let rootAnchor = AnchorEntity(world: .zero)
        arView.scene.addAnchor(rootAnchor)

        context.coordinator.setupScene(arView: arView, rootAnchor: rootAnchor)
        context.coordinator.applyBackgroundMode(isHybridMapEnabled: isHybridMapEnabled)
        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {
        context.coordinator.applyBackgroundMode(isHybridMapEnabled: isHybridMapEnabled)
        context.coordinator.updateState(
            yawRateRadPerSec: yawRateRadPerSec,
            speedKmh: speedKmh,
            laneState: laneState,
            orbitYaw: orbitYaw,
            orbitPitch: orbitPitch
        )
        context.coordinator.sync(objects: trackedObjects)
    }

    final class Coordinator {
        private let onProjectedLabels: ([ProjectedObjectLabel]) -> Void

        private weak var arView: ARView?
        private var rootAnchor: AnchorEntity?
        private var roadEntity: ModelEntity?
        private var cameraEntity: PerspectiveCamera?
        private var egoWheels: [Entity] = []
        private var trajectorySegments: [ModelEntity] = []
        private var leftLaneSegments: [ModelEntity] = []
        private var rightLaneSegments: [ModelEntity] = []
        private var scrollingDashes: [ModelEntity] = []
        private var updateSub: Cancellable?

        private struct RenderedObject {
            let entity: Entity
            var kind: RoadObjectKind
            var targetPosition: SIMD3<Float>
            var targetYaw: Float
            var clearanceMeters: Float
            var lastAlertLevel: ProximityAlertLevel
            var lastTrafficColor: TrafficLightColor?
        }

        private var objectsByID: [UUID: RenderedObject] = [:]
        private var targetCurvature: Float = 0
        private var currentCurvature: Float = 0
        private var currentSpeedMps: Float = 0
        private var currentLaneState: DetectedLaneState = DetectedLaneState()
        private var targetOrbitYaw: Float = 0
        private var targetOrbitPitch: Float = 0
        private var smoothOrbitYaw: Float = 0
        private var smoothOrbitPitch: Float = 0
        private var dashScrollOffset: Float = 0
        private var wheelSpinAngle: Float = 0

        private var lastHybridMode: Bool?
        private var labelFrameCounter: Int = 0
        private var hadPublishedLabels: Bool = false

        private let trajectoryCount = 16
        private let trajectorySegLen: Float = 1.45
        private let laneSegCount = 18
        private let laneSegLen: Float = 3.2
        private let dashCountPerSide = 10
        private let dashSpacing: Float = 6.0

        init(onProjectedLabels: @escaping ([ProjectedObjectLabel]) -> Void) {
            self.onProjectedLabels = onProjectedLabels
        }

        func setupScene(arView: ARView, rootAnchor: AnchorEntity) {
            self.arView = arView
            self.rootAnchor = rootAnchor

            setupCamera(on: rootAnchor)
            setupLighting(on: rootAnchor)
            setupRoadBase(on: rootAnchor)
            setupDynamicLanesAndDashes(on: rootAnchor)
            setupCurvedTrajectory(on: rootAnchor)

            let ego = VehicleMeshFactory.makeEgoVF6()
            rootAnchor.addChild(ego.root)
            self.egoWheels = ego.wheels

            updateSub = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] event in
                self?.onSceneUpdate(deltaTime: Float(event.deltaTime))
            }
        }

        func applyBackgroundMode(isHybridMapEnabled: Bool) {
            guard lastHybridMode != isHybridMapEnabled, let arView else { return }
            lastHybridMode = isHybridMapEnabled

            if isHybridMapEnabled {
                arView.environment.background = .color(.clear)
                arView.backgroundColor = .clear
                roadEntity?.isEnabled = false
            } else {
                arView.environment.background = .color(UIColor(red: 0.05, green: 0.07, blue: 0.11, alpha: 1.0))
                roadEntity?.isEnabled = true
            }
        }

        func updateState(
            yawRateRadPerSec: Float,
            speedKmh: Int,
            laneState: DetectedLaneState,
            orbitYaw: Float,
            orbitPitch: Float
        ) {
            currentSpeedMps = Float(speedKmh) / 3.6
            currentLaneState = laneState
            targetOrbitYaw = orbitYaw
            targetOrbitPitch = orbitPitch

            let effectiveSpeed = max(2.2, currentSpeedMps)
            let rawKappa = -yawRateRadPerSec / effectiveSpeed
            targetCurvature = max(-0.14, min(0.14, rawKappa))
        }

        func sync(objects: [TrackedObject3D]) {
            guard let rootAnchor else { return }

            let activeIDs = Set(objects.map(\.id))
            for (id, rendered) in objectsByID where !activeIDs.contains(id) {
                rendered.entity.removeFromParent()
                objectsByID.removeValue(forKey: id)
            }

            for obj in objects {
                // Vehicle +Z (forward) maps to RealityKit -Z; models are ground-aligned at y = 0
                let targetPos = SIMD3<Float>(obj.xMeters, 0, -obj.zMeters)
                let alertLevel: ProximityAlertLevel = {
                    if obj.kind == .trafficLight || obj.kind == .stopSign { return .normal }
                    if obj.clearanceMeters < 1.8 { return .danger }
                    if obj.clearanceMeters < 4.0 { return .caution }
                    return .normal
                }()

                if var existing = objectsByID[obj.id] {
                    existing.targetPosition = targetPos
                    existing.targetYaw = -obj.yawRadians
                    existing.clearanceMeters = obj.clearanceMeters

                    let needsRebuild = existing.lastAlertLevel != alertLevel
                        || existing.lastTrafficColor != obj.trafficLightColor
                    if needsRebuild {
                        let currentPos = existing.entity.position
                        let currentOri = existing.entity.orientation
                        existing.entity.removeFromParent()

                        let replacement = VehicleMeshFactory.makeRoadObject(
                            kind: obj.kind,
                            alert: alertLevel,
                            trafficLightColor: obj.trafficLightColor
                        )
                        replacement.position = currentPos
                        replacement.orientation = currentOri
                        rootAnchor.addChild(replacement)

                        objectsByID[obj.id] = RenderedObject(
                            entity: replacement,
                            kind: obj.kind,
                            targetPosition: targetPos,
                            targetYaw: -obj.yawRadians,
                            clearanceMeters: obj.clearanceMeters,
                            lastAlertLevel: alertLevel,
                            lastTrafficColor: obj.trafficLightColor
                        )
                    } else {
                        objectsByID[obj.id] = existing
                    }
                } else {
                    let entity = VehicleMeshFactory.makeRoadObject(
                        kind: obj.kind,
                        alert: alertLevel,
                        trafficLightColor: obj.trafficLightColor
                    )
                    entity.position = targetPos
                    entity.orientation = simd_quatf(angle: -obj.yawRadians, axis: [0, 1, 0])
                    rootAnchor.addChild(entity)

                    objectsByID[obj.id] = RenderedObject(
                        entity: entity,
                        kind: obj.kind,
                        targetPosition: targetPos,
                        targetYaw: -obj.yawRadians,
                        clearanceMeters: obj.clearanceMeters,
                        lastAlertLevel: alertLevel,
                        lastTrafficColor: obj.trafficLightColor
                    )
                }
            }
        }

        // MARK: - 60 FPS Animation & Projection Loop

        private func onSceneUpdate(deltaTime: Float) {
            let dt = min(0.05, max(0.001, deltaTime))
            let lerpFactor = min(1.0, dt * 14.0)

            // 1. Interpolate surrounding 3D vehicles & headings at 60 FPS
            for (id, rendered) in objectsByID {
                let nextPos = simd_mix(rendered.entity.position, rendered.targetPosition, SIMD3<Float>(repeating: lerpFactor))
                rendered.entity.position = nextPos
                let targetQuat = simd_quatf(angle: rendered.targetYaw, axis: [0, 1, 0])
                rendered.entity.orientation = simd_slerp(rendered.entity.orientation, targetQuat, min(1.0, dt * 8.0))
                objectsByID[id] = rendered
            }

            // 2. Spin VF6 wheels proportionally to real GPS speed
            if currentSpeedMps > 0.2 {
                wheelSpinAngle -= (currentSpeedMps / 0.34) * dt
                let wheelQuat = simd_quatf(angle: wheelSpinAngle, axis: [1, 0, 0])
                for wheel in egoWheels {
                    wheel.orientation = wheelQuat
                }
            }

            // 3. Bend trajectory & lane lines smoothly with yaw curvature
            currentCurvature += (targetCurvature - currentCurvature) * min(1.0, dt * 7.5)
            updateTrajectorySegments(curvature: currentCurvature)
            updateDynamicLanes(curvature: currentCurvature)

            // 4. Scroll outer dashed lane stripes at live GPS speed
            if currentSpeedMps > 0.2 {
                dashScrollOffset = (dashScrollOffset + currentSpeedMps * dt).truncatingRemainder(dividingBy: dashSpacing)
            }
            updateScrollingDashes(curvature: currentCurvature, scrollOffset: dashScrollOffset)

            // 5. Update interactive orbit / follow camera
            if let cameraEntity {
                smoothOrbitYaw += (targetOrbitYaw - smoothOrbitYaw) * min(1.0, dt * 10.0)
                smoothOrbitPitch += (targetOrbitPitch - smoothOrbitPitch) * min(1.0, dt * 10.0)

                let isLowSpeed = currentSpeedMps <= (30.0 / 3.6)
                let baseRadius: Float = isLowSpeed ? 7.2 : 7.8
                let baseHeight: Float = isLowSpeed ? 4.8 : 3.7
                let lookTarget: SIMD3<Float> = [0, 0.55, isLowSpeed ? -6.5 : -10.5]

                let elevatedY = max(1.6, baseHeight + smoothOrbitPitch * 5.0)
                let camX = sin(smoothOrbitYaw) * baseRadius
                let camZ = cos(smoothOrbitYaw) * baseRadius - 1.2
                let desiredPos = SIMD3<Float>(camX, elevatedY, camZ)

                cameraEntity.position = simd_mix(
                    cameraEntity.position,
                    desiredPos,
                    SIMD3<Float>(repeating: min(1.0, dt * 8.0))
                )
                cameraEntity.look(at: lookTarget, from: cameraEntity.position, relativeTo: nil)
            }

            // 6. Project 3D object top-centers -> 2D SwiftUI distance labels (~30 Hz)
            labelFrameCounter += 1
            if labelFrameCounter % 2 == 0, let arView, let cameraEntity {
                if objectsByID.isEmpty {
                    if hadPublishedLabels {
                        hadPublishedLabels = false
                        onProjectedLabels([])
                    }
                    return
                }

                var labels: [ProjectedObjectLabel] = []
                labels.reserveCapacity(objectsByID.count)

                for (id, rendered) in objectsByID {
                    guard rendered.entity.position.z < cameraEntity.position.z - 0.5 else { continue }
                    let labelY = VehicleMeshFactory.labelHeight(for: rendered.kind)
                    let labelWorldPos = rendered.entity.position + SIMD3<Float>(0, labelY, 0)
                    if let pt = arView.project(labelWorldPos) {
                        labels.append(
                            ProjectedObjectLabel(
                                id: id,
                                kind: rendered.kind,
                                clearanceMeters: rendered.clearanceMeters,
                                screenPoint: pt
                            )
                        )
                    }
                }
                hadPublishedLabels = !labels.isEmpty
                onProjectedLabels(labels)
            }
        }

        // MARK: - Scene Construction

        private func setupCamera(on root: AnchorEntity) {
            let camera = PerspectiveCamera()
            camera.camera.fieldOfViewInDegrees = 58
            camera.position = [0, 4.8, 6.0]
            camera.look(at: [0, 0.55, -8.5], from: camera.position, relativeTo: nil)
            root.addChild(camera)
            self.cameraEntity = camera
        }

        private func setupLighting(on root: AnchorEntity) {
            let sun = DirectionalLight()
            sun.light.intensity = 2500
            sun.light.color = .white
            sun.look(at: [0, 0, -5], from: [4, 14, 6], relativeTo: nil)
            root.addChild(sun)

            let fill = DirectionalLight()
            fill.light.intensity = 850
            fill.light.color = UIColor(red: 0.72, green: 0.85, blue: 1.0, alpha: 1.0)
            fill.look(at: [0, 0, 0], from: [-6, 7, -8], relativeTo: nil)
            root.addChild(fill)
        }

        private func setupRoadBase(on root: AnchorEntity) {
            let roadMesh = MeshResource.generatePlane(width: 20, depth: 110)
            var roadMat = SimpleMaterial()
            roadMat.color = .init(tint: UIColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1.0))
            roadMat.roughness = 0.88
            let road = ModelEntity(mesh: roadMesh, materials: [roadMat])
            road.position = [0, 0, -35]
            root.addChild(road)
            self.roadEntity = road

            // Subtle Tesla-style proximity halo ring under VF6 (safe 2D plane)
            let ringMesh = MeshResource.generatePlane(width: 2.5, depth: 5.1, cornerRadius: 0.9)
            let ringMat = UnlitMaterial(color: UIColor(red: 0.12, green: 0.72, blue: 0.98, alpha: 0.16))
            let ring = ModelEntity(mesh: ringMesh, materials: [ringMat])
            ring.position = [0, 0.008, 0]
            root.addChild(ring)
        }

        private func setupDynamicLanesAndDashes(on root: AnchorEntity) {
            leftLaneSegments.removeAll()
            rightLaneSegments.removeAll()
            scrollingDashes.removeAll()

            let segMesh = MeshResource.generatePlane(width: 0.11, depth: laneSegLen * 1.02)
            for idx in 0..<laneSegCount {
                let fade = max(0.12, 1.0 - Float(idx) / Float(laneSegCount) * 0.85)
                let mat = UnlitMaterial(color: UIColor.white.withAlphaComponent(CGFloat(0.62 * fade)))

                let leftSeg = ModelEntity(mesh: segMesh, materials: [mat])
                let rightSeg = ModelEntity(mesh: segMesh, materials: [mat])
                root.addChild(leftSeg)
                root.addChild(rightSeg)
                leftLaneSegments.append(leftSeg)
                rightLaneSegments.append(rightSeg)
            }

            // Outer adjacent-lane dashed markings (Tesla multi-lane look)
            let dashMesh = MeshResource.generatePlane(width: 0.10, depth: 2.4)
            let dashMat = UnlitMaterial(color: UIColor.white.withAlphaComponent(0.28))
            for _ in 0..<(dashCountPerSide * 2) {
                let dash = ModelEntity(mesh: dashMesh, materials: [dashMat])
                root.addChild(dash)
                scrollingDashes.append(dash)
            }

            updateDynamicLanes(curvature: 0)
            updateScrollingDashes(curvature: 0, scrollOffset: 0)
        }

        private func updateDynamicLanes(curvature: Float) {
            let startZ: Float = -6.0 // starts slightly behind ego vehicle
            for idx in 0..<laneSegCount {
                let s = startZ + (Float(idx) + 0.5) * laneSegLen
                let forwardS = max(0, s)
                let curveX = 0.5 * curvature * forwardS * forwardS
                let angle = -atan(curvature * forwardS)
                let ori = simd_quatf(angle: angle, axis: [0, 1, 0])

                leftLaneSegments[idx].position = [currentLaneState.leftLaneX + curveX, 0.012, -s]
                leftLaneSegments[idx].orientation = ori

                rightLaneSegments[idx].position = [currentLaneState.rightLaneX + curveX, 0.012, -s]
                rightLaneSegments[idx].orientation = ori
            }
        }

        private func updateScrollingDashes(curvature: Float, scrollOffset: Float) {
            let outerLeftX = currentLaneState.leftLaneX - 3.6
            let outerRightX = currentLaneState.rightLaneX + 3.6

            for idx in 0..<dashCountPerSide {
                let s = Float(idx) * dashSpacing - scrollOffset - 4.0
                let forwardS = max(0, s)
                let curveX = 0.5 * curvature * forwardS * forwardS
                let angle = -atan(curvature * forwardS)
                let ori = simd_quatf(angle: angle, axis: [0, 1, 0])

                let leftDash = scrollingDashes[idx]
                leftDash.position = [outerLeftX + curveX, 0.011, -s]
                leftDash.orientation = ori

                let rightDash = scrollingDashes[dashCountPerSide + idx]
                rightDash.position = [outerRightX + curveX, 0.011, -s]
                rightDash.orientation = ori
            }
        }

        private func setupCurvedTrajectory(on root: AnchorEntity) {
            trajectorySegments.removeAll()
            for idx in 0..<trajectoryCount {
                let fade = 1.0 - (Float(idx) / Float(trajectoryCount)) * 0.78
                let width: Float = 1.18 - (Float(idx) / Float(trajectoryCount)) * 0.24
                let mesh = MeshResource.generatePlane(width: width, depth: trajectorySegLen * 0.96)
                let mat = UnlitMaterial(
                    color: UIColor(red: 0.14, green: 0.74, blue: 0.99, alpha: CGFloat(0.52 * fade))
                )
                let seg = ModelEntity(mesh: mesh, materials: [mat])
                root.addChild(seg)
                trajectorySegments.append(seg)
            }
            updateTrajectorySegments(curvature: 0)
        }

        private func updateTrajectorySegments(curvature: Float) {
            let startZ: Float = 2.45
            for (idx, seg) in trajectorySegments.enumerated() {
                let s = (Float(idx) + 0.5) * trajectorySegLen
                let x = 0.5 * curvature * s * s
                let zForward = startZ + s
                let tangentAngle = -atan(curvature * s)

                seg.position = [x, 0.022, -zForward]
                seg.orientation = simd_quatf(angle: tangentAngle, axis: [0, 1, 0])
            }
        }
    }
}
