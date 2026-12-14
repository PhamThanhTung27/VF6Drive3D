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

/// Renders the 60 FPS 3D Driving Scene with floating distance labels, dynamic curved trajectory,
/// proximity-colored 3D road objects, and stylized VinFast VF6 ego vehicle.
struct DrivingWorldView: View {
    let trackedObjects: [TrackedObject3D]
    let yawRateRadPerSec: Float
    let speedKmh: Int
    let isHybridMapEnabled: Bool

    @State private var projectedLabels: [ProjectedObjectLabel] = []

    var body: some View {
        ZStack {
            DrivingARViewContainer(
                trackedObjects: trackedObjects,
                yawRateRadPerSec: yawRateRadPerSec,
                speedKmh: speedKmh,
                isHybridMapEnabled: isHybridMapEnabled,
                onProjectedLabels: { labels in
                    projectedLabels = labels
                }
            )

            // Crisp SwiftUI floating distance labels projected from 3D RealityKit coordinates
            GeometryReader { geo in
                ForEach(projectedLabels) { label in
                    if label.screenPoint.x > 20,
                       label.screenPoint.x < geo.size.width - 20,
                       label.screenPoint.y > 40,
                       label.screenPoint.y < geo.size.height - 40 {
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
    let yawRateRadPerSec: Float
    let speedKmh: Int
    let isHybridMapEnabled: Bool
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
        context.coordinator.updateTelemetry(yawRateRadPerSec: yawRateRadPerSec, speedKmh: speedKmh)
        context.coordinator.sync(objects: trackedObjects)
    }

    final class Coordinator {
        private let onProjectedLabels: ([ProjectedObjectLabel]) -> Void

        private weak var arView: ARView?
        private var rootAnchor: AnchorEntity?
        private var roadEntity: ModelEntity?
        private var cameraEntity: PerspectiveCamera?
        private var trajectorySegments: [ModelEntity] = []
        private var updateSub: Cancellable?

        private struct RenderedObject {
            let entity: ModelEntity
            var kind: RoadObjectKind
            var targetPosition: SIMD3<Float>
            var clearanceMeters: Float
            var lastAlertLevel: ProximityAlertLevel
        }

        private var objectsByID: [UUID: RenderedObject] = [:]
        private var targetCurvature: Float = 0
        private var currentCurvature: Float = 0
        private var isLowSpeed: Bool = true
        private var lastHybridMode: Bool?
        private var labelFrameCounter: Int = 0
        private var hadPublishedLabels: Bool = false

        private let segmentCount = 14
        private let segmentLength: Float = 1.45

        init(onProjectedLabels: @escaping ([ProjectedObjectLabel]) -> Void) {
            self.onProjectedLabels = onProjectedLabels
        }

        func setupScene(arView: ARView, rootAnchor: AnchorEntity) {
            self.arView = arView
            self.rootAnchor = rootAnchor

            setupCamera(on: rootAnchor)
            setupLighting(on: rootAnchor)
            setupRoadAndLanes(on: rootAnchor)
            setupCurvedTrajectory(on: rootAnchor)
            setupEgoVF6(on: rootAnchor)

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

        func updateTelemetry(yawRateRadPerSec: Float, speedKmh: Int) {
            isLowSpeed = speedKmh <= 30
            let speedMps = max(2.2, Float(speedKmh) / 3.6)
            // Positive yawRateRadPerSec = turning left (CCW), negative = turning right (CW)
            // In RealityKit: +X is right, -Z is forward, so turning left curves toward -X
            let rawKappa = -yawRateRadPerSec / speedMps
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
                let halfHeight = dimensions(for: obj.kind).y / 2.0
                // Vehicle +Z (forward) maps to RealityKit -Z
                let targetPos = SIMD3<Float>(obj.xMeters, halfHeight, -obj.zMeters)
                let alertLevel: ProximityAlertLevel = obj.clearanceMeters < 1.8
                    ? .danger
                    : (obj.clearanceMeters < 4.0 ? .caution : .normal)

                if var existing = objectsByID[obj.id] {
                    existing.targetPosition = targetPos
                    existing.clearanceMeters = obj.clearanceMeters
                    if existing.lastAlertLevel != alertLevel {
                        existing.entity.model?.materials = [makeMaterial(for: obj.kind, alert: alertLevel)]
                        existing.lastAlertLevel = alertLevel
                    }
                    objectsByID[obj.id] = existing
                } else {
                    let entity = makeEntity(for: obj.kind, alert: alertLevel)
                    entity.position = targetPos
                    rootAnchor.addChild(entity)
                    objectsByID[obj.id] = RenderedObject(
                        entity: entity,
                        kind: obj.kind,
                        targetPosition: targetPos,
                        clearanceMeters: obj.clearanceMeters,
                        lastAlertLevel: alertLevel
                    )
                }
            }
        }

        // MARK: - 60 FPS Animation & Projection Loop

        private func onSceneUpdate(deltaTime: Float) {
            let dt = min(0.05, max(0.001, deltaTime))
            let lerpFactor = min(1.0, dt * 14.0)

            // 1. Smoothly interpolate 3D objects at 60 FPS
            for (id, rendered) in objectsByID {
                let current = rendered.entity.position
                let next = simd_mix(current, rendered.targetPosition, SIMD3<Float>(repeating: lerpFactor))
                rendered.entity.position = next
                objectsByID[id] = rendered
            }

            // 2. Smoothly bend the cyan trajectory ribbon
            currentCurvature += (targetCurvature - currentCurvature) * min(1.0, dt * 8.0)
            updateTrajectorySegments(curvature: currentCurvature)

            // 3. Smoothly adapt camera elevation (higher/closer at low speed, trailing at high speed)
            if let cameraEntity {
                let desiredPos: SIMD3<Float> = isLowSpeed ? [0, 4.8, 5.4] : [0, 3.6, 6.4]
                cameraEntity.position = simd_mix(
                    cameraEntity.position,
                    desiredPos,
                    SIMD3<Float>(repeating: min(1.0, dt * 3.0))
                )
                cameraEntity.look(at: [0, 0.4, -9.5], from: cameraEntity.position, relativeTo: nil)
            }

            // 4. Project 3D object top-centers -> 2D SwiftUI distance labels (~30 Hz to keep SwiftUI light)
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
                    // Only project objects strictly in front of the virtual 3D camera
                    guard rendered.entity.position.z < cameraEntity.position.z - 0.5 else { continue }
                    let h = dimensions(for: rendered.kind).y
                    let labelWorldPos = rendered.entity.position + SIMD3<Float>(0, h * 0.55 + 0.45, 0)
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
            camera.position = [0, 4.8, 5.4]
            camera.look(at: [0, 0.4, -9.5], from: camera.position, relativeTo: nil)
            root.addChild(camera)
            self.cameraEntity = camera
        }

        private func setupLighting(on root: AnchorEntity) {
            let sun = DirectionalLight()
            sun.light.intensity = 2400
            sun.light.color = .white
            sun.look(at: [0, 0, -5], from: [4, 12, 6], relativeTo: nil)
            root.addChild(sun)

            let fill = DirectionalLight()
            fill.light.intensity = 700
            fill.light.color = UIColor(red: 0.72, green: 0.85, blue: 1.0, alpha: 1.0)
            fill.look(at: [0, 0, 0], from: [-6, 6, -8], relativeTo: nil)
            root.addChild(fill)
        }

        private func setupRoadAndLanes(on root: AnchorEntity) {
            let roadMesh = MeshResource.generatePlane(width: 16, depth: 90)
            var roadMat = SimpleMaterial()
            roadMat.color = .init(tint: UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0))
            roadMat.roughness = 0.88
            let road = ModelEntity(mesh: roadMesh, materials: [roadMat])
            road.position = [0, 0, -32]
            root.addChild(road)
            self.roadEntity = road

            // Lane markings (-1.85m and +1.85m)
            for laneX in [-1.85 as Float, 1.85 as Float] {
                let lineMesh = MeshResource.generatePlane(width: 0.11, depth: 75)
                let lineMat = UnlitMaterial(color: UIColor.white.withAlphaComponent(0.55))
                let line = ModelEntity(mesh: lineMesh, materials: [lineMat])
                line.position = [laneX, 0.01, -32]
                root.addChild(line)
            }

            // Subtle proximity halo ring around VF6 (radius ~2.8m)
            let ringMesh = MeshResource.generatePlane(width: 2.5, depth: 5.1, cornerRadius: 0.9)
            let ringMat = UnlitMaterial(color: UIColor(red: 0.12, green: 0.72, blue: 0.98, alpha: 0.16))
            let ring = ModelEntity(mesh: ringMesh, materials: [ringMat])
            ring.position = [0, 0.008, 0]
            root.addChild(ring)
        }

        private func setupCurvedTrajectory(on root: AnchorEntity) {
            trajectorySegments.removeAll()
            for idx in 0..<segmentCount {
                let fade = 1.0 - (Float(idx) / Float(segmentCount)) * 0.72
                let width: Float = 1.15 - (Float(idx) / Float(segmentCount)) * 0.20
                let mesh = MeshResource.generatePlane(width: width, depth: segmentLength * 0.96)
                let mat = UnlitMaterial(
                    color: UIColor(red: 0.12, green: 0.76, blue: 0.98, alpha: CGFloat(0.48 * fade))
                )
                let seg = ModelEntity(mesh: mesh, materials: [mat])
                root.addChild(seg)
                trajectorySegments.append(seg)
            }
            updateTrajectorySegments(curvature: 0)
        }

        private func updateTrajectorySegments(curvature: Float) {
            let startZ: Float = 2.45 // just ahead of VF6 front bumper
            for (idx, seg) in trajectorySegments.enumerated() {
                let s = (Float(idx) + 0.5) * segmentLength
                let x = 0.5 * curvature * s * s
                let zForward = startZ + s
                let tangentAngle = -atan(curvature * s)

                seg.position = [x, 0.02, -zForward]
                seg.orientation = simd_quatf(angle: tangentAngle, axis: [0, 1, 0])
            }
        }

        private func setupEgoVF6(on root: AnchorEntity) {
            // Auto-load real `vf6.usdz` if bundled in app resources
            if let vf6Model = try? Entity.load(named: "vf6") {
                vf6Model.position = [0, 0, 0]
                root.addChild(vf6Model)
                return
            }

            // Fallback: Stylized VinFast VF6 Plus (4.24m x 1.82m x 1.59m)
            let egoRoot = Entity()

            // Lower sculpted body
            let bodyMesh = MeshResource.generateBox(size: [1.82, 0.86, 4.24], cornerRadius: 0.22)
            var bodyMat = SimpleMaterial()
            bodyMat.color = .init(tint: UIColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1.0))
            bodyMat.metallic = 0.45
            bodyMat.roughness = 0.22
            let body = ModelEntity(mesh: bodyMesh, materials: [bodyMat])
            body.position = [0, 0.62, 0]
            egoRoot.addChild(body)

            // Dark panoramic cabin greenhouse
            let cabinMesh = MeshResource.generateBox(size: [1.54, 0.58, 2.25], cornerRadius: 0.20)
            var cabinMat = SimpleMaterial()
            cabinMat.color = .init(tint: UIColor(red: 0.12, green: 0.15, blue: 0.20, alpha: 1.0))
            cabinMat.metallic = 0.25
            cabinMat.roughness = 0.12
            let cabin = ModelEntity(mesh: cabinMesh, materials: [cabinMat])
            cabin.position = [0, 1.24, 0.18]
            egoRoot.addChild(cabin)

            // Signature VinFast front LED wing bar
            let frontLedMesh = MeshResource.generateBox(size: [1.62, 0.06, 0.06], cornerRadius: 0.02)
            let frontLed = ModelEntity(mesh: frontLedMesh, materials: [UnlitMaterial(color: .white)])
            frontLed.position = [0, 0.78, -2.11]
            egoRoot.addChild(frontLed)

            // Signature VinFast rear red LED wing bar
            let rearLedMesh = MeshResource.generateBox(size: [1.64, 0.07, 0.06], cornerRadius: 0.02)
            let rearLed = ModelEntity(
                mesh: rearLedMesh,
                materials: [UnlitMaterial(color: UIColor(red: 0.96, green: 0.14, blue: 0.18, alpha: 1.0))]
            )
            rearLed.position = [0, 0.88, 2.11]
            egoRoot.addChild(rearLed)

            root.addChild(egoRoot)
        }

        private func dimensions(for kind: RoadObjectKind) -> SIMD3<Float> {
            switch kind {
            case .car: return [1.80, 1.50, 4.35]
            case .motorbike: return [0.75, 1.35, 1.95]
            case .truck: return [2.40, 2.85, 7.00]
            case .person: return [0.55, 1.70, 0.55]
            }
        }

        private func makeEntity(for kind: RoadObjectKind, alert: ProximityAlertLevel) -> ModelEntity {
            let size = dimensions(for: kind)
            let mesh = MeshResource.generateBox(size: size, cornerRadius: 0.16)
            return ModelEntity(mesh: mesh, materials: [makeMaterial(for: kind, alert: alert)])
        }

        private func makeMaterial(for kind: RoadObjectKind, alert: ProximityAlertLevel) -> SimpleMaterial {
            var mat = SimpleMaterial()
            mat.roughness = 0.35
            mat.metallic = 0.20

            switch alert {
            case .danger:
                mat.color = .init(tint: UIColor(red: 0.96, green: 0.24, blue: 0.28, alpha: 0.92))
            case .caution:
                mat.color = .init(tint: UIColor(red: 0.98, green: 0.65, blue: 0.18, alpha: 0.90))
            case .normal:
                switch kind {
                case .car, .truck:
                    mat.color = .init(tint: UIColor(red: 0.25, green: 0.78, blue: 0.96, alpha: 0.86))
                case .motorbike:
                    mat.color = .init(tint: UIColor(red: 0.98, green: 0.72, blue: 0.25, alpha: 0.90))
                case .person:
                    mat.color = .init(tint: UIColor(red: 0.85, green: 0.90, blue: 0.96, alpha: 0.88))
                }
            }
            return mat
        }
    }
}
