import RealityKit
import UIKit

/// Procedural Tesla FSD-style 3D model factory with ground-aligned origins (y = 0 at tire contact).
/// All box `cornerRadius` values are strictly clamped below `0.4 * min(x, y, z)` to guarantee RealityKit stability.
enum VehicleMeshFactory {
    // MARK: - Ego VinFast VF6 Plus (4.24m x 1.82m x 1.59m)

    struct EgoVF6Handle {
        let root: Entity
        let wheels: [Entity]
    }

    static func makeEgoVF6() -> EgoVF6Handle {
        // Load real `vf6.usdz` if bundled in app resources
        if let vf6Model = try? Entity.load(named: "vf6") {
            vf6Model.position = [0, 0, 0]
            return EgoVF6Handle(root: vf6Model, wheels: [])
        }

        let root = Entity()

        var pearlWhite = SimpleMaterial()
        pearlWhite.color = .init(tint: UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0))
        pearlWhite.metallic = 0.50
        pearlWhite.roughness = 0.20

        var darkTrim = SimpleMaterial()
        darkTrim.color = .init(tint: UIColor(red: 0.14, green: 0.16, blue: 0.20, alpha: 1.0))
        darkTrim.metallic = 0.20
        darkTrim.roughness = 0.65

        var tintedGlass = SimpleMaterial()
        tintedGlass.color = .init(tint: UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 1.0))
        tintedGlass.metallic = 0.35
        tintedGlass.roughness = 0.10

        // Lower dark aero rocker/bumper skirt
        let skirt = ModelEntity(
            mesh: .generateBox(size: [1.80, 0.20, 4.18], cornerRadius: 0.06),
            materials: [darkTrim]
        )
        skirt.position = [0, 0.28, 0]
        root.addChild(skirt)

        // Main sculpted SUV body
        let body = ModelEntity(
            mesh: .generateBox(size: [1.82, 0.66, 4.24], cornerRadius: 0.18),
            materials: [pearlWhite]
        )
        body.position = [0, 0.66, 0]
        root.addChild(body)

        // Sloped panoramic greenhouse cabin
        let cabin = ModelEntity(
            mesh: .generateBox(size: [1.50, 0.54, 2.28], cornerRadius: 0.16),
            materials: [tintedGlass]
        )
        cabin.position = [0, 1.22, 0.24]
        root.addChild(cabin)

        // Roof cap
        let roof = ModelEntity(
            mesh: .generateBox(size: [1.38, 0.08, 1.85], cornerRadius: 0.03),
            materials: [pearlWhite]
        )
        roof.position = [0, 1.50, 0.28]
        root.addChild(roof)

        // Side mirrors
        for side: Float in [-1, 1] {
            let mirror = ModelEntity(
                mesh: .generateBox(size: [0.22, 0.11, 0.16], cornerRadius: 0.04),
                materials: [pearlWhite]
            )
            mirror.position = [side * 0.96, 1.02, -0.58]
            root.addChild(mirror)
        }

        // Signature VinFast V-wing front LED DRLs
        let drlMat = UnlitMaterial(color: UIColor(red: 0.92, green: 0.97, blue: 1.0, alpha: 1.0))
        for side: Float in [-1, 1] {
            let wing = ModelEntity(
                mesh: .generateBox(size: [0.76, 0.05, 0.05], cornerRadius: 0.015),
                materials: [drlMat]
            )
            wing.position = [side * 0.42, 0.78, -2.11]
            wing.orientation = simd_quatf(angle: side * 0.12, axis: [0, 0, 1])
            root.addChild(wing)
        }

        // Signature VinFast rear red LED wing bar
        let rearMat = UnlitMaterial(color: UIColor(red: 0.98, green: 0.14, blue: 0.18, alpha: 1.0))
        for side: Float in [-1, 1] {
            let tailWing = ModelEntity(
                mesh: .generateBox(size: [0.78, 0.06, 0.05], cornerRadius: 0.015),
                materials: [rearMat]
            )
            tailWing.position = [side * 0.42, 0.88, 2.11]
            tailWing.orientation = simd_quatf(angle: -side * 0.10, axis: [0, 0, 1])
            root.addChild(tailWing)
        }

        // 4 wheels with metallic rims
        let wheelPositions: [SIMD3<Float>] = [
            [-0.86, 0.34, -1.36],
            [0.86, 0.34, -1.36],
            [-0.86, 0.34, 1.36],
            [0.86, 0.34, 1.36],
        ]
        var wheels: [Entity] = []
        for pos in wheelPositions {
            let wheel = makeWheel(radius: 0.34, width: 0.24)
            wheel.position = pos
            root.addChild(wheel)
            wheels.append(wheel)
        }

        return EgoVF6Handle(root: root, wheels: wheels)
    }

    // MARK: - Surrounding Traffic Entities

    static func makeRoadObject(
        kind: RoadObjectKind,
        alert: ProximityAlertLevel,
        trafficLightColor: TrafficLightColor?
    ) -> Entity {
        switch kind {
        case .car:
            return makeSedan(alert: alert)
        case .motorbike:
            return makeMotorbike(alert: alert)
        case .truck:
            return makeTruck(alert: alert)
        case .person:
            return makePedestrian(alert: alert)
        case .trafficLight:
            return makeTrafficLight(color: trafficLightColor ?? .unknown)
        case .stopSign:
            return makeStopSign()
        }
    }

    static func labelHeight(for kind: RoadObjectKind) -> Float {
        switch kind {
        case .car: return 1.85
        case .motorbike: return 1.65
        case .truck: return 3.25
        case .person: return 2.05
        case .trafficLight: return 4.30
        case .stopSign: return 2.65
        }
    }

    private static func makeSedan(alert: ProximityAlertLevel) -> Entity {
        let root = Entity()
        let bodyMat = trafficBodyMaterial(defaultColor: UIColor(red: 0.72, green: 0.78, blue: 0.86, alpha: 0.94), alert: alert)

        var glassMat = SimpleMaterial()
        glassMat.color = .init(tint: UIColor(red: 0.10, green: 0.14, blue: 0.20, alpha: 0.95))
        glassMat.roughness = 0.15

        let body = ModelEntity(
            mesh: .generateBox(size: [1.80, 0.62, 4.30], cornerRadius: 0.16),
            materials: [bodyMat]
        )
        body.position = [0, 0.60, 0]
        root.addChild(body)

        let cabin = ModelEntity(
            mesh: .generateBox(size: [1.46, 0.50, 2.15], cornerRadius: 0.14),
            materials: [glassMat]
        )
        cabin.position = [0, 1.12, 0.15]
        root.addChild(cabin)

        // Subtle red taillights facing the ego car (+Z in RealityKit)
        let tailMat = UnlitMaterial(color: UIColor(red: 0.95, green: 0.18, blue: 0.22, alpha: 0.95))
        for side: Float in [-0.62, 0.62] {
            let tail = ModelEntity(
                mesh: .generateBox(size: [0.34, 0.08, 0.05], cornerRadius: 0.015),
                materials: [tailMat]
            )
            tail.position = [side, 0.72, 2.14]
            root.addChild(tail)
        }

        for pos in [
            SIMD3<Float>(-0.84, 0.30, -1.32),
            SIMD3<Float>(0.84, 0.30, -1.32),
            SIMD3<Float>(-0.84, 0.30, 1.32),
            SIMD3<Float>(0.84, 0.30, 1.32),
        ] {
            let w = makeWheel(radius: 0.30, width: 0.20)
            w.position = pos
            root.addChild(w)
        }

        return root
    }

    private static func makeMotorbike(alert: ProximityAlertLevel) -> Entity {
        let root = Entity()
        let bikeMat = trafficBodyMaterial(defaultColor: UIColor(red: 0.96, green: 0.68, blue: 0.20, alpha: 0.95), alert: alert)

        var riderMat = SimpleMaterial()
        riderMat.color = .init(tint: UIColor(red: 0.85, green: 0.89, blue: 0.94, alpha: 0.92))
        riderMat.roughness = 0.45

        // Bike chassis
        let frame = ModelEntity(
            mesh: .generateBox(size: [0.46, 0.52, 1.75], cornerRadius: 0.12),
            materials: [bikeMat]
        )
        frame.position = [0, 0.56, 0]
        root.addChild(frame)

        // 2 wheels
        for zPos: Float in [-0.62, 0.62] {
            let w = makeWheel(radius: 0.28, width: 0.12)
            w.position = [0, 0.28, zPos]
            root.addChild(w)
        }

        // Rider torso + helmet
        let torso = ModelEntity(
            mesh: .generateBox(size: [0.44, 0.58, 0.34], cornerRadius: 0.10),
            materials: [riderMat]
        )
        torso.position = [0, 1.06, 0.12]
        root.addChild(torso)

        let helmet = ModelEntity(
            mesh: .generateSphere(radius: 0.15),
            materials: [bikeMat]
        )
        helmet.position = [0, 1.48, 0.10]
        root.addChild(helmet)

        return root
    }

    private static func makeTruck(alert: ProximityAlertLevel) -> Entity {
        let root = Entity()
        let cargoMat = trafficBodyMaterial(defaultColor: UIColor(red: 0.66, green: 0.74, blue: 0.84, alpha: 0.92), alert: alert)

        var cabMat = SimpleMaterial()
        cabMat.color = .init(tint: UIColor(red: 0.48, green: 0.56, blue: 0.66, alpha: 0.95))
        cabMat.roughness = 0.35

        // Cargo container
        let cargo = ModelEntity(
            mesh: .generateBox(size: [2.35, 2.35, 5.20], cornerRadius: 0.16),
            materials: [cargoMat]
        )
        cargo.position = [0, 1.65, 0.75]
        root.addChild(cargo)

        // Front cab
        let cab = ModelEntity(
            mesh: .generateBox(size: [2.25, 1.75, 1.75], cornerRadius: 0.16),
            materials: [cabMat]
        )
        cab.position = [0, 1.32, -2.75]
        root.addChild(cab)

        for pos in [
            SIMD3<Float>(-1.08, 0.44, -2.65),
            SIMD3<Float>(1.08, 0.44, -2.65),
            SIMD3<Float>(-1.08, 0.44, 2.25),
            SIMD3<Float>(1.08, 0.44, 2.25),
        ] {
            let w = makeWheel(radius: 0.44, width: 0.28)
            w.position = pos
            root.addChild(w)
        }

        return root
    }

    private static func makePedestrian(alert: ProximityAlertLevel) -> Entity {
        let root = Entity()
        let mat = trafficBodyMaterial(defaultColor: UIColor(red: 0.86, green: 0.91, blue: 0.98, alpha: 0.95), alert: alert)

        let legs = ModelEntity(
            mesh: .generateCylinder(height: 0.82, radius: 0.14),
            materials: [mat]
        )
        legs.position = [0, 0.41, 0]
        root.addChild(legs)

        let torso = ModelEntity(
            mesh: .generateBox(size: [0.42, 0.62, 0.24], cornerRadius: 0.08),
            materials: [mat]
        )
        torso.position = [0, 1.12, 0]
        root.addChild(torso)

        let head = ModelEntity(
            mesh: .generateSphere(radius: 0.14),
            materials: [mat]
        )
        head.position = [0, 1.58, 0]
        root.addChild(head)

        return root
    }

    private static func makeTrafficLight(color: TrafficLightColor) -> Entity {
        let root = Entity()
        var poleMat = SimpleMaterial()
        poleMat.color = .init(tint: UIColor(red: 0.25, green: 0.28, blue: 0.34, alpha: 1.0))
        poleMat.roughness = 0.6

        let pole = ModelEntity(
            mesh: .generateCylinder(height: 3.4, radius: 0.06),
            materials: [poleMat]
        )
        pole.position = [0, 1.7, 0]
        root.addChild(pole)

        let housing = ModelEntity(
            mesh: .generateBox(size: [0.42, 1.05, 0.30], cornerRadius: 0.06),
            materials: [poleMat]
        )
        housing.position = [0, 3.55, 0]
        root.addChild(housing)

        let dim = UnlitMaterial(color: UIColor(red: 0.15, green: 0.16, blue: 0.18, alpha: 1.0))
        let redMat = (color == .red) ? UnlitMaterial(color: .systemRed) : dim
        let yellowMat = (color == .yellow) ? UnlitMaterial(color: .systemYellow) : dim
        let greenMat = (color == .green) ? UnlitMaterial(color: .systemGreen) : dim

        let bulbs: [(Float, UnlitMaterial)] = [
            (3.85, redMat),
            (3.55, yellowMat),
            (3.25, greenMat),
        ]
        for (yPos, mat) in bulbs {
            let bulb = ModelEntity(mesh: .generateSphere(radius: 0.11), materials: [mat])
            bulb.position = [0, yPos, 0.12]
            root.addChild(bulb)
        }

        return root
    }

    private static func makeStopSign() -> Entity {
        let root = Entity()
        var poleMat = SimpleMaterial()
        poleMat.color = .init(tint: UIColor(red: 0.55, green: 0.58, blue: 0.64, alpha: 1.0))

        let pole = ModelEntity(
            mesh: .generateCylinder(height: 2.0, radius: 0.04),
            materials: [poleMat]
        )
        pole.position = [0, 1.0, 0]
        root.addChild(pole)

        let plate = ModelEntity(
            mesh: .generateBox(size: [0.68, 0.68, 0.06], cornerRadius: 0.02),
            materials: [UnlitMaterial(color: UIColor(red: 0.92, green: 0.15, blue: 0.18, alpha: 1.0))]
        )
        plate.position = [0, 2.15, 0]
        root.addChild(plate)

        return root
    }

    // MARK: - Helpers

    private static func makeWheel(radius: Float, width: Float) -> Entity {
        let wheelRoot = Entity()
        var tireMat = SimpleMaterial()
        tireMat.color = .init(tint: UIColor(red: 0.09, green: 0.10, blue: 0.12, alpha: 1.0))
        tireMat.roughness = 0.85

        var rimMat = SimpleMaterial()
        rimMat.color = .init(tint: UIColor(red: 0.72, green: 0.76, blue: 0.82, alpha: 1.0))
        rimMat.metallic = 0.80
        rimMat.roughness = 0.25

        let tire = ModelEntity(mesh: .generateCylinder(height: width, radius: radius), materials: [tireMat])
        tire.orientation = simd_quatf(angle: .pi / 2, axis: [0, 0, 1])
        wheelRoot.addChild(tire)

        let rim = ModelEntity(mesh: .generateCylinder(height: width + 0.01, radius: radius * 0.58), materials: [rimMat])
        rim.orientation = simd_quatf(angle: .pi / 2, axis: [0, 0, 1])
        wheelRoot.addChild(rim)

        return wheelRoot
    }

    private static func trafficBodyMaterial(defaultColor: UIColor, alert: ProximityAlertLevel) -> SimpleMaterial {
        var mat = SimpleMaterial()
        mat.roughness = 0.30
        mat.metallic = 0.28
        switch alert {
        case .danger:
            mat.color = .init(tint: UIColor(red: 0.96, green: 0.24, blue: 0.28, alpha: 0.96))
        case .caution:
            mat.color = .init(tint: UIColor(red: 0.98, green: 0.65, blue: 0.18, alpha: 0.94))
        case .normal:
            mat.color = .init(tint: defaultColor)
        }
        return mat
    }
}
