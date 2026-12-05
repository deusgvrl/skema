//
//  DemoStudioView.swift
//  Final Challenge App
//
//  Booth demo only (branch `demo/booth`): the scan screen's view without the camera picture. RealityKit draws the
//  virtual studio (`DemoStudio`) on the scan's own ARKit session, so turning the phone looks around the studio like
//  VR, and each tapped item's 3D box in white, yellow or green, as `MetalScanView` does on the real picture.
//

import ARKit
import MeasureKit
import RealityKit
import SwiftUI

struct DemoStudioView: UIViewRepresentable {
    let session: ARSession
    /// The world box of each tapped item.
    var outlines: [UUID: WorldBox] = [:]
    /// The ids in `outlines` whose item is done: drawn green.
    var done: Set<UUID> = []
    /// The ids in `outlines` whose item is usable: drawn yellow. The others are white.
    var usable: Set<UUID> = []

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session = session
        // The camera picture is never shown: the visitor sees only the studio.
        view.environment.background = .color(.black)
        view.renderOptions.formUnion([.disableMotionBlur, .disableCameraGrain, .disableDepthOfField])
        context.coordinator.install(in: view)
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {
        context.coordinator.update(outlines: outlines, done: done, usable: usable)
    }

    final class Coordinator {
        private let studio = AnchorEntity(world: .zero)
        private let boxes = AnchorEntity(world: .zero)
        /// Each drawn box with what it was drawn from, so an unchanged box is not drawn again.
        private var drawn: [UUID: DrawnBox] = [:]
        private let edgeMesh = MeshResource.generateBox(size: 1)

        /// The outlines' thickness, in metres.
        private static let edgeThickness: Float = 0.008
        private static let white = UIColor.white
        private static let yellow = UIColor(red: 1, green: 0.839, blue: 0.039, alpha: 1)
        private static let green = UIColor(red: 0.188, green: 0.820, blue: 0.345, alpha: 1)

        func install(in view: ARView) {
            for part in DemoStudio.parts {
                let mesh = switch part.shape {
                case .box: MeshResource.generateBox(size: part.size)
                case .cylinder: MeshResource.generateCylinder(height: part.size.y, radius: part.radius)
                }
                let material: any RealityKit.Material = part.paint.glows
                    ? UnlitMaterial(color: part.paint.color)
                    : SimpleMaterial(color: part.paint.color, roughness: 0.8, isMetallic: false)
                let model = ModelEntity(mesh: mesh, materials: [material])
                model.position = part.centre
                model.orientation = part.rotation
                studio.addChild(model)
            }
            // A soft light from above and behind the visitor, so the boxes' sides read as 3D.
            let light = DirectionalLight()
            light.light.intensity = 2500
            light.look(at: SIMD3(0, 0, -2.5), from: SIMD3(1, 3, 1.5), relativeTo: nil)
            studio.addChild(light)
            // Shown from the start, on the studio's own floor (`DemoStudio.floorY`).
            studio.position = SIMD3(0, DemoStudio.floorY, 0)
            view.scene.addAnchor(studio)
            view.scene.addAnchor(boxes)
        }

        func update(outlines: [UUID: WorldBox], done: Set<UUID>, usable: Set<UUID>) {
            for (id, item) in drawn where outlines[id] == nil {
                item.entity.removeFromParent()
                drawn[id] = nil
            }
            for (id, box) in outlines {
                let color = done.contains(id) ? Self.green : usable.contains(id) ? Self.yellow : Self.white
                if let item = drawn[id], item.box == box, item.color == color { continue }
                drawn[id]?.entity.removeFromParent()
                let entity = outline(of: box, color: color)
                boxes.addChild(entity)
                drawn[id] = DrawnBox(box: box, color: color, entity: entity)
            }
        }

        /// The box's 12 edges as thin bars.
        private func outline(of box: WorldBox, color: UIColor) -> Entity {
            let entity = Entity()
            let material = UnlitMaterial(color: color)
            for edge in box.edges {
                let bar = ModelEntity(mesh: edgeMesh, materials: [material])
                let length = edge.end - edge.start
                bar.position = (edge.start + edge.end) / 2
                bar.scale = simd_max(abs(length), SIMD3(repeating: Self.edgeThickness))
                entity.addChild(bar)
            }
            return entity
        }
    }
}

/// An outline `DemoStudioView` drew, with what it was drawn from.
private struct DrawnBox {
    let box: WorldBox
    let color: UIColor
    let entity: Entity
}
