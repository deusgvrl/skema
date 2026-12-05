//
//  DemoStudio.swift
//  Final Challenge App
//
//  Booth demo only (branch `demo/booth`): the virtual studio the visitor scans instead of a real one. It stands around
//  the spot where the scan started (ARKit's world origin, "ahead" is -z, the way the phone faced at the start), on a
//  virtual floor. The same parts feed the picture (`DemoStudioView`), the fake LiDAR (`DemoDepth`) and the tap check,
//  so what the visitor sees is what they can tap and what the scan measures.
//

import simd
import UIKit

nonisolated enum DemoStudio {
    enum Shape: Sendable {
        /// Sides along the part's own axes.
        case box
        /// Along the part's own y axis: its radius is `size.x / 2`, its length `size.y`.
        case cylinder
    }

    /// What a part belongs to. Only the subject, the camera and the lights can be tapped.
    enum Role: Sendable {
        case subject, camera, light, set
    }

    /// A part's colour, and whether it glows (a softbox's front, a lamp): glowing parts ignore the studio's light.
    struct Paint: Sendable {
        let color: UIColor
        var glows = false
    }

    /// One piece of the studio: a box or a cylinder, turned by `rotation` around its middle.
    struct Part: Sendable {
        let shape: Shape
        /// The middle of the part, in metres, with y measured up from the floor.
        let centre: SIMD3<Float>
        /// Width (x), height (y) and depth (z) before the turn, in metres.
        let size: SIMD3<Float>
        let rotation: simd_quatf
        let paint: Paint
        /// The opposite turn and whether there is a turn at all, for the ray caster.
        let inverse: simd_quatf
        let isTurned: Bool
        /// False for a part that is only drawn: the fake LiDAR and taps pass through it (`drawnOnly`).
        private(set) var isSolid = true

        init(shape: Shape, centre: SIMD3<Float>, size: SIMD3<Float>, rotation: simd_quatf = Part.unturned,
             paint: Paint) {
            self.shape = shape
            self.centre = centre
            self.size = size
            self.rotation = rotation
            self.paint = paint
            inverse = rotation.inverse
            isTurned = abs(rotation.angle) > 1e-4
        }

        static let unturned = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

        var radius: Float { size.x / 2 }

        static func box(_ centre: SIMD3<Float>, _ size: SIMD3<Float>, _ paint: Paint) -> Part {
            Part(shape: .box, centre: centre, size: size, paint: paint)
        }

        /// A cylinder from `start` to `end`.
        static func rod(from start: SIMD3<Float>, to end: SIMD3<Float>, radius: Float, _ paint: Paint) -> Part {
            let axis = end - start
            return Part(shape: .cylinder, centre: (start + end) / 2,
                        size: SIMD3(radius * 2, simd_length(axis), radius * 2),
                        rotation: simd_quatf(from: SIMD3(0, 1, 0), to: simd_normalize(axis)), paint: paint)
        }

        /// The part moved from a model's own frame (origin on the floor, front +z) to `spot` on the floor, turned by
        /// `turn`.
        func placed(at spot: SIMD2<Float>, turn: simd_quatf) -> Part {
            var moved = Part(shape: shape, centre: SIMD3(spot.x, 0, spot.y) + turn.act(centre), size: size,
                             rotation: turn * rotation, paint: paint)
            moved.isSolid = isSolid
            return moved
        }

        /// The same part, drawn but not measured or tappable. A stand's or tripod's spread legs are wider than the
        /// head on top, so the scan would take them for the head (`Geometry.headPoints` keeps the widest part).
        func drawnOnly() -> Part {
            var copy = self
            copy.isSolid = false
            return copy
        }
    }

    /// One thing in the studio (the camera, a light, the room…) with a box around all its parts, so a ray that
    /// misses the box skips the parts.
    struct Item: Sendable {
        let role: Role
        let parts: [Part]
        let min: SIMD3<Float>
        let max: SIMD3<Float>

        init(_ role: Role, _ parts: [Part]) {
            self.role = role
            self.parts = parts
            let reaches = parts.map { simd_length($0.size) / 2 }
            min = zip(parts, reaches).map { $0.centre - $1 }.reduce(SIMD3(repeating: .infinity)) { simd_min($0, $1) }
            max = zip(parts, reaches).map { $0.centre + $1 }.reduce(SIMD3(repeating: -.infinity)) { simd_max($0, $1) }
        }

        /// A model built facing +z, stood at `spot` and turned to face `target` (both x and z on the floor).
        init(_ role: Role, model: [Part], at spot: SIMD2<Float>, facing target: SIMD2<Float>) {
            let toward = target - spot
            let turn = simd_quatf(angle: atan2(toward.x, toward.y), axis: SIMD3(0, 1, 0))
            self.init(role, model.map { $0.placed(at: spot, turn: turn) })
        }
    }

    /// The studio's floor in ARKit's world: 1.4 m below where the phone was when the scan started (about chest
    /// height). It is virtual, so the real floor never has to be found.
    static let floorY: Float = -1.4

    /// Where everything in the studio points: the product on the table.
    private static let subjectSpot = SIMD2<Float>(0, -2.6)

    static let items: [Item] = [
        Item(.set, room),
        Item(.set, set),
        Item(.subject, bottle),
        Item(.camera, model: camera, at: SIMD2(-0.6, -1.3), facing: subjectSpot),
        Item(.light, model: stand(height: 1.55) + softbox(size: SIMD3(0.6, 0.6, 0.35), centreY: 1.85),
             at: SIMD2(-1.73, -1), facing: subjectSpot),
        Item(.light, model: stand(height: 1.3) + softbox(size: SIMD3(0.25, 0.9, 0.25), centreY: 1.75),
             at: SIMD2(1.73, -1), facing: subjectSpot),
        Item(.light, model: stand(height: 1.22) + lamp, at: SIMD2(0.6, -3.2), facing: subjectSpot)
    ]

    /// Every part, for drawing.
    static var parts: [Part] { items.flatMap(\.parts) }
}

// MARK: - The models

nonisolated extension DemoStudio {
    private static let wall = Paint(color: UIColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 1))
    private static let floor = Paint(color: UIColor(red: 0.33, green: 0.34, blue: 0.36, alpha: 1))
    private static let backdrop = Paint(color: UIColor(white: 0.93, alpha: 1))
    private static let wood = Paint(color: UIColor(red: 0.54, green: 0.42, blue: 0.29, alpha: 1))
    private static let glass = Paint(color: UIColor(red: 0.23, green: 0.49, blue: 0.85, alpha: 1))
    private static let cap = Paint(color: UIColor(white: 0.95, alpha: 1))
    private static let steel = Paint(color: UIColor(white: 0.45, alpha: 1))
    private static let black = Paint(color: UIColor(white: 0.08, alpha: 1))
    private static let body = Paint(color: UIColor(white: 0.14, alpha: 1))
    private static let lens = Paint(color: UIColor(white: 0.05, alpha: 1))
    private static let ring = Paint(color: UIColor(white: 0.35, alpha: 1))
    private static let metal = Paint(color: UIColor(white: 0.75, alpha: 1))
    private static let diffuser = Paint(color: .white, glows: true)
    private static let bulb = Paint(color: UIColor(red: 1, green: 0.96, blue: 0.85, alpha: 1), glows: true)

    /// The room around the visitor: 5.2 m wide, from 2 m behind them to 4 m ahead, 3 m high.
    private static let room: [Part] = [
        .box(SIMD3(0, -0.05, -1), SIMD3(5.4, 0.1, 6.2), floor),
        .box(SIMD3(0, 3.05, -1), SIMD3(5.4, 0.1, 6.2), wall),
        .box(SIMD3(0, 1.5, -4.05), SIMD3(5.4, 3, 0.1), wall),
        .box(SIMD3(0, 1.5, 2.05), SIMD3(5.4, 3, 0.1), wall),
        .box(SIMD3(-2.65, 1.5, -1), SIMD3(0.1, 3, 6.2), wall),
        .box(SIMD3(2.65, 1.5, -1), SIMD3(0.1, 3, 6.2), wall)
    ]

    /// Ahead, about 2.6 m: a white backdrop and a table.
    private static let set: [Part] = [
        .box(SIMD3(0, 1.2, -3.55), SIMD3(2.6, 2.4, 0.05), backdrop),
        .box(SIMD3(0, 0.72, -2.6), SIMD3(0.7, 0.04, 0.5), wood),
        .box(SIMD3(-0.31, 0.35, -2.81), SIMD3(0.04, 0.7, 0.04), wood),
        .box(SIMD3(0.31, 0.35, -2.81), SIMD3(0.04, 0.7, 0.04), wood),
        .box(SIMD3(-0.31, 0.35, -2.39), SIMD3(0.04, 0.7, 0.04), wood),
        .box(SIMD3(0.31, 0.35, -2.39), SIMD3(0.04, 0.7, 0.04), wood)
    ]

    /// The product on the table: a bottle with a cap.
    private static let bottle: [Part] = [
        .rod(from: SIMD3(0, 0.74, -2.6), to: SIMD3(0, 1.0, -2.6), radius: 0.045, glass),
        .rod(from: SIMD3(0, 1.0, -2.6), to: SIMD3(0, 1.08, -2.6), radius: 0.015, glass),
        .rod(from: SIMD3(0, 1.08, -2.6), to: SIMD3(0, 1.1, -2.6), radius: 0.017, cap)
    ]

    /// Three slanted legs from `top` down to the floor, `spread` metres out. Drawn only (`drawnOnly`).
    private static func legs(top: Float, spread: Float, radius: Float, _ paint: Paint) -> [Part] {
        [30, 150, 270].map { (degrees: Float) in
            let angle = degrees * .pi / 180
            return Part.rod(from: SIMD3(0, top, 0), to: SIMD3(spread * cos(angle), 0, spread * sin(angle)),
                            radius: radius, paint).drawnOnly()
        }
    }

    /// A light stand: a pole up to `height` on three legs.
    private static func stand(height: Float) -> [Part] {
        [.rod(from: SIMD3(0, 0.3, 0), to: SIMD3(0, height, 0), radius: 0.015, steel)]
            + legs(top: 0.32, spread: 0.32, radius: 0.011, steel)
    }

    /// A softbox of `size` with its middle `centreY` up: a black box, a glowing white front (+z) and a small back.
    private static func softbox(size: SIMD3<Float>, centreY: Float) -> [Part] {
        [
            .box(SIMD3(0, centreY, 0), size, black),
            .box(SIMD3(0, centreY, size.z / 2 + 0.01), SIMD3(size.x + 0.02, size.y + 0.02, 0.02), diffuser),
            .box(SIMD3(0, centreY, -size.z * 0.75), SIMD3(size.x * 0.45, size.y * 0.45, size.z * 0.5), black)
        ]
    }

    /// A lamp lying forward (+z) at 1.3 m: a body, a metal reflector and the glowing bulb's face.
    private static let lamp: [Part] = [
        .rod(from: SIMD3(0, 1.3, -0.14), to: SIMD3(0, 1.3, 0.04), radius: 0.07, body),
        .rod(from: SIMD3(0, 1.3, 0.04), to: SIMD3(0, 1.3, 0.15), radius: 0.13, metal),
        .rod(from: SIMD3(0, 1.3, 0.15), to: SIMD3(0, 1.3, 0.16), radius: 0.11, bulb)
    ]

    /// A camera on a tripod, lens forward (+z).
    private static let camera: [Part] = legs(top: 1.02, spread: 0.36, radius: 0.012, body) + [
        .rod(from: SIMD3(0, 0.8, 0), to: SIMD3(0, 1.12, 0), radius: 0.016, steel),
        .box(SIMD3(0, 1.145, 0), SIMD3(0.07, 0.05, 0.07), body),
        .box(SIMD3(0, 1.22, 0), SIMD3(0.14, 0.1, 0.08), body),
        .box(SIMD3(0.085, 1.215, 0.005), SIMD3(0.035, 0.095, 0.075), black),
        .box(SIMD3(0, 1.285, 0), SIMD3(0.05, 0.035, 0.055), body),
        .rod(from: SIMD3(0, 1.215, 0.04), to: SIMD3(0, 1.215, 0.15), radius: 0.034, lens),
        .rod(from: SIMD3(0, 1.215, 0.15), to: SIMD3(0, 1.215, 0.16), radius: 0.037, ring)
    ]
}
