//
//  DemoDepth.swift
//  Final Challenge App
//
//  Booth demo only (branch `demo/booth`): fake LiDAR depth of the virtual studio. Each depth pixel casts a ray from
//  the phone into `DemoStudio.items` and keeps the nearest hit, so the real scan code measures the studio as if it
//  were real. The same rays tell the floor step when the phone looks at the floor, and the tap check what was tapped.
//

import Dispatch
import Foundation
import MeasureKit
import simd

nonisolated enum DemoDepth {
    /// The size of the iPhone's LiDAR depth map.
    static let width = 256
    static let height = 192

    /// The nearest thing a ray meets: how far along the ray, and what it belongs to (nil when it meets nothing).
    struct Hit {
        var distance = Float.infinity
        var role: DemoStudio.Role?
    }

    /// `frame` with its LiDAR depth replaced by the studio's, and its planes by the studio's floor: only while the
    /// middle of the screen is on that floor, so the floor step is done by looking down at it. ARKit's real planes are
    /// ignored.
    static func replacingDepth(of frame: ScanFrame) -> ScanFrame {
        let floorY = DemoStudio.floorY
        let planes = isLookingAtFloor(camera: frame.camera, floorY: floorY)
            ? [ScanPlane(id: floorPlaneID, worldY: floorY, isFloor: true, area: 30)] : []
        return ScanFrame(timestamp: frame.timestamp, camera: frame.camera,
                         depth: depth(camera: frame.camera, floorY: floorY), tracking: frame.tracking,
                         ambientIntensity: frame.ambientIntensity, planes: planes)
    }

    private static let floorPlaneID = UUID()

    /// True when the ray through the middle of the screen first meets the studio's floor.
    static func isLookingAtFloor(camera: CameraModel, floorY: Float) -> Bool {
        let origin = studioOrigin(of: camera, floorY: floorY)
        let toWorld = camera.cameraToWorld
        // ARKit's camera looks along its -z axis.
        let forward = -SIMD3(toWorld.columns.2.x, toWorld.columns.2.y, toWorld.columns.2.z)
        let hit = nearestHit(from: origin, along: forward, items: DemoStudio.items)
        return hit.distance.isFinite && origin.y + hit.distance * forward.y < 0.01
    }

    /// What a tap at `picture` (fractions of the camera picture, top-left) lands on.
    static func role(atPicture picture: SIMD2<Float>, camera: CameraModel) -> DemoStudio.Role? {
        let pixel = picture * camera.imageResolution
        let direction = rotation(of: camera) * cameraRay(through: pixel, intrinsics: camera.intrinsics)
        return nearestHit(from: studioOrigin(of: camera, floorY: DemoStudio.floorY), along: direction,
                          items: DemoStudio.items).role
    }

    /// The depth map the phone at `camera` would see of the studio standing on `floorY`. A pixel whose nearest hit is
    /// farther than LiDAR's range (`DepthSampler.maxRange`) gets no confidence, like the real sensor.
    static func depth(camera: CameraModel, floorY: Float) -> DepthFrame {
        let items = DemoStudio.items
        let intrinsics = camera.intrinsics
        let scale = camera.imageResolution / SIMD2(Float(width), Float(height))
        let rotation = rotation(of: camera)
        let origin = studioOrigin(of: camera, floorY: floorY)

        var depths = [Float](repeating: 0, count: width * height)
        var confidences = [UInt8](repeating: 0, count: width * height)
        depths.withUnsafeMutableBufferPointer { depthBuffer in
            confidences.withUnsafeMutableBufferPointer { confidenceBuffer in
                nonisolated(unsafe) let depthOut = depthBuffer
                nonisolated(unsafe) let confidenceOut = confidenceBuffer
                DispatchQueue.concurrentPerform(iterations: height) { row in
                    for column in 0..<width {
                        let pixel = (SIMD2(Float(column), Float(row)) + 0.5) * scale
                        let direction = rotation * cameraRay(through: pixel, intrinsics: intrinsics)
                        let distance = nearestHit(from: origin, along: direction, items: items).distance
                        let index = row * width + column
                        depthOut[index] = distance.isFinite ? distance : 0
                        confidenceOut[index] = distance <= DepthSampler.maxRange ? 2 : 0
                    }
                }
            }
        }
        return DepthFrame(width: width, height: height, depth: depths, confidence: confidences)
    }

    /// The ray through `pixel` in ARKit camera space. Its z is -1, so the distance along it is the depth from the
    /// camera plane.
    private static func cameraRay(through pixel: SIMD2<Float>, intrinsics: simd_float3x3) -> SIMD3<Float> {
        SIMD3((pixel.x - intrinsics[2][0]) / intrinsics[0][0], -(pixel.y - intrinsics[2][1]) / intrinsics[1][1], -1)
    }

    private static func rotation(of camera: CameraModel) -> simd_float3x3 {
        let toWorld = camera.cameraToWorld
        return simd_float3x3(SIMD3(toWorld.columns.0.x, toWorld.columns.0.y, toWorld.columns.0.z),
                             SIMD3(toWorld.columns.1.x, toWorld.columns.1.y, toWorld.columns.1.z),
                             SIMD3(toWorld.columns.2.x, toWorld.columns.2.y, toWorld.columns.2.z))
    }

    /// The phone's position in the studio, whose y is measured up from the floor.
    private static func studioOrigin(of camera: CameraModel, floorY: Float) -> SIMD3<Float> {
        let position = camera.cameraToWorld.columns.3
        return SIMD3(position.x, position.y - floorY, position.z)
    }

    /// The nearest part `origin + t * direction` meets, for t above 0.
    static func nearestHit(from origin: SIMD3<Float>, along direction: SIMD3<Float>,
                           items: [DemoStudio.Item]) -> Hit {
        var nearest = Hit()
        for item in items {
            // A ray that misses the item's box, or meets it beyond the nearest hit so far, skips its parts.
            guard boxEntry(min: item.min, max: item.max, origin: origin, direction: direction) < nearest.distance
            else { continue }
            for part in item.parts where part.isSolid {
                let distance = hit(part, origin: origin, direction: direction)
                if distance < nearest.distance { nearest = Hit(distance: distance, role: item.role) }
            }
        }
        return nearest
    }

    /// Where the ray meets `part`, worked out in the part's own frame (middle at zero, not turned); infinity when it
    /// misses.
    private static func hit(_ part: DemoStudio.Part, origin: SIMD3<Float>, direction: SIMD3<Float>) -> Float {
        var localOrigin = origin - part.centre
        var localDirection = direction
        if part.isTurned {
            localOrigin = part.inverse.act(localOrigin)
            localDirection = part.inverse.act(localDirection)
        }
        switch part.shape {
        case .box:
            let distance = boxEntry(min: -part.size / 2, max: part.size / 2, origin: localOrigin,
                                    direction: localDirection)
            // From inside a box there is no surface to see.
            return distance > 0 ? distance : .infinity
        case .cylinder:
            return cylinderHit(radius: part.radius, halfLength: part.size.y / 2, origin: localOrigin,
                               direction: localDirection)
        }
    }

    /// Where the ray enters the box (slab test): 0 when it starts inside, infinity when it misses.
    private static func boxEntry(min low: SIMD3<Float>, max high: SIMD3<Float>, origin: SIMD3<Float>,
                                 direction: SIMD3<Float>) -> Float {
        let inverse = 1 / direction
        let first = (low - origin) * inverse
        let second = (high - origin) * inverse
        let near = simd_reduce_max(simd_min(first, second))
        let far = simd_reduce_min(simd_max(first, second))
        guard near <= far, far > 0 else { return .infinity }
        return Swift.max(near, 0)
    }

    /// Where the ray meets a cylinder along y, centred on zero: its side or either end.
    private static func cylinderHit(radius: Float, halfLength: Float, origin: SIMD3<Float>,
                                    direction: SIMD3<Float>) -> Float {
        let radiusSquared = radius * radius
        var nearest = Float.infinity
        // The side: the ray's x and z meet the circle (a quadratic in the distance along the ray).
        let quadA = direction.x * direction.x + direction.z * direction.z
        if quadA > 1e-8 {
            let quadB = 2 * (origin.x * direction.x + origin.z * direction.z)
            let quadC = origin.x * origin.x + origin.z * origin.z - radiusSquared
            let discriminant = quadB * quadB - 4 * quadA * quadC
            if discriminant >= 0 {
                let along = (-quadB - discriminant.squareRoot()) / (2 * quadA)
                let lengthwise = origin.y + along * direction.y
                if along > 0, abs(lengthwise) <= halfLength { nearest = along }
            }
        }
        // The ends.
        if abs(direction.y) > 1e-8 {
            let end = direction.y < 0 ? halfLength : -halfLength
            let along = (end - origin.y) / direction.y
            let sideX = origin.x + along * direction.x, sideZ = origin.z + along * direction.z
            if along > 0, sideX * sideX + sideZ * sideZ <= radiusSquared { nearest = Swift.min(nearest, along) }
        }
        return nearest
    }
}
