//
//  MannequinFactory.swift
//  Pulse Cue
//
//  Builds the reusable procedural training mannequin from the shared
//  `MannequinSkeleton`. One articulated `Entity` per joint (the pivot),
//  nested so a parent rotation carries its children; motion is applied by
//  setting each joint entity's `orientation` (see Exercise3DSceneController).
//
//  Every body segment is a smooth lofted surface (elliptical rings along the
//  bone, tapering into joints) generated here with `MeshDescriptor` — no
//  third-party or downloaded asset, nothing loaded from disk, works offline
//  and at the iOS 17 deployment target. Muscle regions are thin shells over
//  the same rings, so they sit exactly on the body and move with their bone.
//

import Foundation
import RealityKit
import SwiftUI
import UIKit
import simd

@MainActor
enum MannequinFactory {

    struct Mannequin {
        let root: Entity
        let joints: [ExerciseJoint: Entity]
    }

    /// One cross-section of a segment in the joint's local frame: centred at
    /// `(0, y, z)`, semi-axes `rx` (left–right) and `rz` (front–back).
    struct Ring: Equatable {
        var y: Float
        var rx: Float
        var rz: Float
        var z: Float = 0
    }

    /// A lofted segment attached to `joint`, rings along local Y.
    struct Segment {
        let joint: ExerciseJoint
        let rings: [Ring]
        /// Applied after lofting (feet point forward).
        var orientation = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        var position = SIMD3<Float>.zero
    }

    /// A muscle shell over part of a segment. `ranges` holds one angle range
    /// per ring (bottom to top), so a shell has a muscle's outline rather
    /// than a band's. Angles are radians around the segment: 0 = character's
    /// left (+X), π/2 = front (+Z), 3π/2 = back.
    struct MuscleShell {
        let region: MuscleRegion
        let joint: ExerciseJoint
        let rings: [Ring]
        let ranges: [ClosedRange<Float>]
    }

    // MARK: - Body (meters, ~1.7 m figure on `MannequinSkeleton`)

    static let ringSides = 28

    static func mirrored(_ joint: ExerciseJoint) -> [ExerciseJoint] {
        switch joint {
        case .leftUpperArm: return [.leftUpperArm, .rightUpperArm]
        case .leftForearm: return [.leftForearm, .rightForearm]
        case .leftHand: return [.leftHand, .rightHand]
        case .leftThigh: return [.leftThigh, .rightThigh]
        case .leftShin: return [.leftShin, .rightShin]
        case .leftFoot: return [.leftFoot, .rightFoot]
        default: return [joint]
        }
    }

    static let pelvisRings = [
        Ring(y: -0.13, rx: 0.05, rz: 0.04), Ring(y: -0.10, rx: 0.155, rz: 0.105),
        Ring(y: -0.02, rx: 0.175, rz: 0.115), Ring(y: 0.06, rx: 0.155, rz: 0.105),
        Ring(y: 0.14, rx: 0.135, rz: 0.095),
    ]
    static let torsoRings = [
        Ring(y: 0.0, rx: 0.135, rz: 0.095), Ring(y: 0.08, rx: 0.14, rz: 0.098),
        Ring(y: 0.16, rx: 0.152, rz: 0.105), Ring(y: 0.21, rx: 0.16, rz: 0.11),
    ]
    static let chestRings = [
        Ring(y: -0.04, rx: 0.155, rz: 0.106), Ring(y: 0.04, rx: 0.172, rz: 0.118, z: 0.006),
        Ring(y: 0.10, rx: 0.185, rz: 0.115, z: 0.004), Ring(y: 0.145, rx: 0.17, rz: 0.095),
        Ring(y: 0.175, rx: 0.10, rz: 0.07), Ring(y: 0.19, rx: 0.05, rz: 0.045),
    ]
    static let neckRings = [
        Ring(y: -0.02, rx: 0.052, rz: 0.05), Ring(y: 0.05, rx: 0.046, rz: 0.046), Ring(y: 0.11, rx: 0.044, rz: 0.044),
    ]
    static let headRings = [
        Ring(y: -0.055, rx: 0.02, rz: 0.02, z: 0.02), Ring(y: -0.04, rx: 0.055, rz: 0.06, z: 0.025),
        Ring(y: -0.01, rx: 0.07, rz: 0.085, z: 0.012), Ring(y: 0.04, rx: 0.08, rz: 0.098),
        Ring(y: 0.10, rx: 0.078, rz: 0.095), Ring(y: 0.145, rx: 0.058, rz: 0.07), Ring(y: 0.17, rx: 0.012, rz: 0.012),
    ]
    static let upperArmRings = [
        Ring(y: 0.04, rx: 0.02, rz: 0.02), Ring(y: 0.025, rx: 0.052, rz: 0.055),
        Ring(y: -0.03, rx: 0.058, rz: 0.054), Ring(y: -0.12, rx: 0.047, rz: 0.05),
        Ring(y: -0.22, rx: 0.042, rz: 0.044), Ring(y: -0.28, rx: 0.038, rz: 0.038),
    ]
    static let forearmRings = [
        Ring(y: 0.01, rx: 0.038, rz: 0.038), Ring(y: -0.06, rx: 0.044, rz: 0.04),
        Ring(y: -0.15, rx: 0.036, rz: 0.03), Ring(y: -0.24, rx: 0.028, rz: 0.022), Ring(y: -0.26, rx: 0.026, rz: 0.02),
    ]
    static let handRings = [
        Ring(y: 0.0, rx: 0.026, rz: 0.02), Ring(y: -0.04, rx: 0.042, rz: 0.022, z: 0.005),
        Ring(y: -0.09, rx: 0.04, rz: 0.02, z: 0.008), Ring(y: -0.12, rx: 0.028, rz: 0.016, z: 0.01),
        Ring(y: -0.13, rx: 0.01, rz: 0.008, z: 0.01),
    ]
    static let thighRings = [
        Ring(y: 0.03, rx: 0.07, rz: 0.07), Ring(y: -0.04, rx: 0.088, rz: 0.088),
        Ring(y: -0.16, rx: 0.08, rz: 0.083, z: 0.005), Ring(y: -0.33, rx: 0.062, rz: 0.065, z: 0.004),
        Ring(y: -0.45, rx: 0.05, rz: 0.052),
    ]
    static let shinRings = [
        Ring(y: 0.0, rx: 0.05, rz: 0.052), Ring(y: -0.10, rx: 0.052, rz: 0.058, z: -0.01),
        Ring(y: -0.18, rx: 0.046, rz: 0.05, z: -0.008), Ring(y: -0.34, rx: 0.033, rz: 0.034),
        Ring(y: -0.42, rx: 0.032, rz: 0.034),
    ]
    /// Lofted along +Y (heel → toe), then turned to point forward (+Z).
    static let footRings = [
        Ring(y: -0.06, rx: 0.02, rz: 0.02), Ring(y: -0.045, rx: 0.038, rz: 0.04),
        Ring(y: 0.03, rx: 0.042, rz: 0.035, z: -0.01), Ring(y: 0.12, rx: 0.046, rz: 0.022, z: -0.025),
        Ring(y: 0.17, rx: 0.03, rz: 0.015, z: -0.03),
    ]
    private static let footTurn = simd_quatf(angle: .pi / 2, axis: SIMD3(1, 0, 0))

    static var segments: [Segment] {
        var all = [
            Segment(joint: .pelvis, rings: pelvisRings),
            Segment(joint: .torso, rings: torsoRings),
            Segment(joint: .chest, rings: chestRings),
            Segment(joint: .neck, rings: neckRings),
            Segment(joint: .head, rings: headRings),
        ]
        for j in mirrored(.leftUpperArm) { all.append(Segment(joint: j, rings: upperArmRings)) }
        for j in mirrored(.leftForearm) { all.append(Segment(joint: j, rings: forearmRings)) }
        for j in mirrored(.leftHand) { all.append(Segment(joint: j, rings: handRings)) }
        for j in mirrored(.leftThigh) { all.append(Segment(joint: j, rings: thighRings)) }
        for j in mirrored(.leftShin) { all.append(Segment(joint: j, rings: shinRings)) }
        for j in mirrored(.leftFoot) {
            all.append(Segment(joint: j, rings: footRings, orientation: footTurn, position: SIMD3(0, -0.035, 0)))
        }
        return all
    }

    /// Sphere radius at each articulation, matching the rings that meet there.
    static let jointFill: [(ExerciseJoint, Float)] = [
        (.leftUpperArm, 0.05), (.rightUpperArm, 0.05), (.leftForearm, 0.038), (.rightForearm, 0.038),
        (.leftHand, 0.025), (.rightHand, 0.025), (.leftThigh, 0.072), (.rightThigh, 0.072),
        (.leftShin, 0.05), (.rightShin, 0.05), (.leftFoot, 0.032), (.rightFoot, 0.032),
        (.neck, 0.046),
    ]

    // MARK: - Muscles

    /// An outline: centre angle and half-widths (both in multiples of π)
    /// sampled evenly from the bottom ring to the top, interpolated to
    /// `count` rings. Half-widths taper to the muscle's ends.
    static func outline(center: Float, halfWidths: [Float], count: Int) -> [ClosedRange<Float>] {
        (0..<count).map { i in
            let u = count > 1 ? Float(i) / Float(count - 1) : 0
            let x = u * Float(halfWidths.count - 1)
            let k = min(Int(x), halfWidths.count - 2)
            let w = halfWidths[k] + (halfWidths[k + 1] - halfWidths[k]) * (x - Float(k))
            return (.pi * (center - w))...(.pi * (center + w))
        }
    }

    /// The same outline on the character's right side: x → −x, so an angle
    /// `a` becomes `π − a`.
    static func mirrorAngles(_ ranges: [ClosedRange<Float>]) -> [ClosedRange<Float>] {
        ranges.map { (.pi - $0.upperBound)...(.pi - $0.lowerBound) }
    }

    /// The part of `rings` between two heights, resampled and grown slightly
    /// so a muscle shell sits just above the body surface.
    static func slice(_ rings: [Ring], from a: Float, to b: Float, grow: Float = 1.035) -> [Ring] {
        let sorted = rings.sorted { $0.y < $1.y }
        func at(_ y: Float) -> Ring {
            guard let upper = sorted.firstIndex(where: { $0.y >= y }) else { return sorted[sorted.count - 1] }
            if upper == 0 { return sorted[0] }
            let p = sorted[upper - 1], q = sorted[upper]
            let t = (y - p.y) / max(q.y - p.y, 0.0001)
            return Ring(y: y, rx: p.rx + (q.rx - p.rx) * t, rz: p.rz + (q.rz - p.rz) * t, z: p.z + (q.z - p.z) * t)
        }
        let lo = min(a, b), hi = max(a, b), steps = 6
        return (0...steps).map { i in
            var r = at(lo + (hi - lo) * Float(i) / Float(steps))
            r.rx *= grow
            r.rz *= grow
            return r
        }
    }

    static func shells(for region: MuscleRegion) -> [MuscleShell] {
        /// A shell on `joint`; `center` is for the character's left side and
        /// is mirrored for right-side joints (and for `pair` on the trunk).
        func shell(_ joint: ExerciseJoint, _ rings: [Ring], center: Float, _ widths: [Float], right: Bool = false) -> MuscleShell {
            let ranges = outline(center: center, halfWidths: widths, count: rings.count)
            let mirrored = right || joint.rawValue.hasPrefix("right")
            return MuscleShell(region: region, joint: joint, rings: rings, ranges: mirrored ? mirrorAngles(ranges) : ranges)
        }
        func limbs(_ joint: ExerciseJoint, _ rings: [Ring], center: Float, _ widths: [Float]) -> [MuscleShell] {
            mirrored(joint).map { shell($0, rings, center: center, widths) }
        }
        func pair(_ joint: ExerciseJoint, _ rings: [Ring], center: Float, _ widths: [Float]) -> [MuscleShell] {
            [shell(joint, rings, center: center, widths), shell(joint, rings, center: center, widths, right: true)]
        }
        switch region {
        case .pectorals:
            // Two fans from the sternum to the armpit, rounded at the lower edge.
            return pair(.chest, slice(chestRings, from: -0.02, to: 0.13), center: 0.31, [0.05, 0.13, 0.16, 0.15])
        case .abs:
            return [shell(.torso, slice(torsoRings, from: 0.0, to: 0.17), center: 0.5, [0.1, 0.11, 0.12]),
                    shell(.pelvis, slice(pelvisRings, from: 0.0, to: 0.14), center: 0.5, [0.06, 0.09, 0.1])]
        case .lats:
            // A V either side of the spine: narrow at the waist, widest under the arm.
            return pair(.torso, slice(torsoRings, from: 0.02, to: 0.21), center: 1.73, [0.04, 0.1, 0.17, 0.21])
                + pair(.chest, slice(chestRings, from: -0.04, to: 0.07), center: 1.75, [0.2, 0.17, 0.08])
        case .upperBack:
            // Trapezius / rhomboids: a diamond between the shoulder blades.
            return [shell(.chest, slice(chestRings, from: -0.02, to: 0.185), center: 1.5, [0.03, 0.13, 0.21, 0.17, 0.07])]
        case .frontDelts:
            return limbs(.leftUpperArm, slice(upperArmRings, from: -0.11, to: 0.035, grow: 1.05), center: 0.5, [0.03, 0.12, 0.19, 0.2])
        case .sideDelts:
            return limbs(.leftUpperArm, slice(upperArmRings, from: -0.11, to: 0.035, grow: 1.06), center: 0.0, [0.03, 0.12, 0.19, 0.2])
        case .rearDelts:
            return limbs(.leftUpperArm, slice(upperArmRings, from: -0.11, to: 0.035, grow: 1.05), center: 1.5, [0.03, 0.12, 0.19, 0.2])
        case .biceps:
            return limbs(.leftUpperArm, slice(upperArmRings, from: -0.25, to: -0.08), center: 0.5, [0.05, 0.17, 0.2, 0.12])
        case .triceps:
            return limbs(.leftUpperArm, slice(upperArmRings, from: -0.26, to: -0.06), center: 1.5, [0.07, 0.19, 0.22, 0.15])
        case .forearms:
            return limbs(.leftForearm, slice(forearmRings, from: -0.18, to: 0.0), center: 0.5, [0.12, 0.28, 0.38, 0.34])
        case .quads:
            return limbs(.leftThigh, slice(thighRings, from: -0.41, to: -0.05), center: 0.5, [0.16, 0.3, 0.36, 0.34, 0.26])
        case .hamstrings:
            return limbs(.leftThigh, slice(thighRings, from: -0.40, to: -0.09), center: 1.5, [0.1, 0.24, 0.3, 0.26])
        case .glutes:
            return pair(.pelvis, slice(pelvisRings, from: -0.10, to: 0.05, grow: 1.04), center: 1.69, [0.06, 0.15, 0.17, 0.1])
        case .calves:
            return limbs(.leftShin, slice(shinRings, from: -0.24, to: -0.03), center: 1.5, [0.07, 0.24, 0.32, 0.22])
        }
    }

    // MARK: - Mesh

    /// Positions, normals and triangle indices for a loft over `rings`
    /// between `angles`. A full turn closes the surface; a partial one is a
    /// patch. Pure geometry, unit tested.
    static func loft(
        _ rings: [Ring],
        angles: ClosedRange<Float> = 0...(2 * .pi)
    ) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        loft(rings, ranges: Array(repeating: angles, count: rings.count))
    }

    /// As above with one angle range per ring (a shaped patch).
    static func loft(
        _ rings: [Ring],
        ranges: [ClosedRange<Float>]
    ) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        let widest = ranges.map { $0.upperBound - $0.lowerBound }.max() ?? 0
        let full = widest >= 2 * .pi - 0.001
        let columns = full ? ringSides : max(6, Int(Float(ringSides) * widest / (2 * .pi)) + 4)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        for (ri, ring) in rings.enumerated() {
            let prev = rings[max(ri - 1, 0)], next = rings[min(ri + 1, rings.count - 1)]
            let dy = next.y - prev.y
            // How fast the section shrinks along the loft tilts the normal.
            let slope = abs(dy) > 0.0001 ? -((next.rx + next.rz) - (prev.rx + prev.rz)) * 0.5 / dy : 0
            let angles = ranges[ri]
            let span = angles.upperBound - angles.lowerBound
            for c in 0..<columns {
                let step = full ? Float(c) / Float(columns) : Float(c) / Float(columns - 1)
                let a = angles.lowerBound + span * step
                let (s, co) = (sin(a), cos(a))
                positions.append(SIMD3(ring.rx * co, ring.y, ring.z + ring.rz * s))
                let radial = simd_normalize(SIMD3(co / max(ring.rx, 0.001), 0, s / max(ring.rz, 0.001)))
                normals.append(simd_normalize(radial + SIMD3(0, slope, 0)))
            }
        }
        var indices: [UInt32] = []
        let edges = full ? columns : columns - 1
        for r in 0..<(rings.count - 1) {
            let upward = rings[r + 1].y >= rings[r].y
            for c in 0..<edges {
                let a = UInt32(r * columns + c), b = UInt32(r * columns + (c + 1) % columns)
                let d = UInt32((r + 1) * columns + c), e = UInt32((r + 1) * columns + (c + 1) % columns)
                // Counter-clockwise seen from outside, whichever way the rings run.
                indices += upward ? [a, d, b, b, d, e] : [a, b, d, b, e, d]
            }
        }
        return (positions, normals, indices)
    }

    private static func makeMesh(_ rings: [Ring], ranges: [ClosedRange<Float>]? = nil, doubleSided: Bool = false) throws -> MeshResource {
        let built = ranges.map { loft(rings, ranges: $0) } ?? loft(rings)
        var descriptor = MeshDescriptor(name: "loft")
        descriptor.positions = MeshBuffers.Positions(built.positions)
        descriptor.normals = MeshBuffers.Normals(built.normals)
        var indices = built.indices
        if doubleSided {
            // A patch seen from behind (its edge at a grazing angle) stays solid.
            for i in stride(from: 0, to: built.indices.count, by: 3) {
                indices += [built.indices[i], built.indices[i + 2], built.indices[i + 1]]
            }
        }
        descriptor.primitives = .triangles(indices)
        return try MeshResource.generate(from: [descriptor])
    }

    // MARK: - Materials

    private static func bodyMaterial() -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: UIColor(red: 0.80, green: 0.82, blue: 0.85, alpha: 1))
        m.roughness = 0.6
        m.metallic = 0.0
        m.clearcoat = 0.15
        return m
    }

    /// Primary: the accent, opaque and lit from within. Secondary: a paler,
    /// translucent tint — apart in lightness as well as alpha, so the two
    /// differ without relying on hue (the legend also names each by role).
    static func muscleMaterial(_ role: MuscleRole) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        switch role {
        case .primary:
            // The legend's accent, so the model and its key always agree.
            let c = UIColor(AppTheme.accent)
            m.baseColor = .init(tint: c)
            m.emissiveColor = .init(color: c)
            m.emissiveIntensity = 0.35
        case .secondary:
            m.baseColor = .init(tint: UIColor(red: 0.66, green: 0.90, blue: 0.88, alpha: 1))
            m.blending = .transparent(opacity: 0.72)
        }
        m.roughness = 0.45
        m.metallic = 0.0
        return m
    }

    // MARK: - Assembly

    static func makeMannequin(muscles: MuscleMap = .none) -> Mannequin {
        var joints: [ExerciseJoint: Entity] = [:]
        for bone in MannequinSkeleton.bones {
            let entity = Entity()
            entity.name = bone.joint.rawValue
            entity.position = bone.restOffset
            joints[bone.joint] = entity
        }
        for bone in MannequinSkeleton.bones {
            guard let entity = joints[bone.joint] else { continue }
            if let parent = bone.parent, let parentEntity = joints[parent] {
                parentEntity.addChild(entity)
            }
        }

        let body = bodyMaterial()
        // Left and right limbs share one mesh each.
        var cache: [[Ring]: MeshResource] = [:]
        for segment in segments {
            guard let parent = joints[segment.joint] else { continue }
            let mesh: MeshResource
            if let hit = cache[segment.rings] {
                mesh = hit
            } else {
                guard let made = try? makeMesh(segment.rings) else {
                    assertionFailure("Mannequin mesh for \(segment.joint.rawValue) could not be generated")
                    continue
                }
                cache[segment.rings] = made
                mesh = made
            }
            let entity = ModelEntity(mesh: mesh, materials: [body])
            entity.name = "body.\(segment.joint.rawValue)"
            entity.orientation = segment.orientation
            entity.position = segment.position
            parent.addChild(entity)
        }

        // Rounded joints fill the crease a bent limb opens between two lofts.
        for (joint, radius) in jointFill {
            guard let pivot = joints[joint] else { continue }
            let ball = ModelEntity(mesh: .generateSphere(radius: radius), materials: [body])
            ball.name = "joint.\(joint.rawValue)"
            pivot.addChild(ball)
        }

        for (region, role) in muscles.roles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let material = muscleMaterial(role)
            for shell in shells(for: region) {
                guard let parent = joints[shell.joint],
                      let mesh = try? makeMesh(shell.rings, ranges: shell.ranges, doubleSided: true)
                else {
                    assertionFailure("Muscle shell \(region.rawValue) on \(shell.joint.rawValue) could not be generated")
                    continue
                }
                let entity = ModelEntity(mesh: mesh, materials: [material])
                entity.name = "muscle.\(region.rawValue).\(shell.joint.rawValue)"
                parent.addChild(entity)
            }
        }

        let root = joints[.root] ?? Entity()
        return Mannequin(root: root, joints: joints)
    }
}

extension MannequinFactory.Ring: Hashable {}
