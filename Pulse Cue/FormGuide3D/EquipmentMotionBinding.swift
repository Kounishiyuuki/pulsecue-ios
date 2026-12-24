//
//  EquipmentMotionBinding.swift
//  Pulse Cue
//
//  Drives dynamic contact equipment (handles / bars / footplate / rollers)
//  from the SAME normalized `ExercisePose` the mannequin uses, so a grip
//  follows the hands and a roller follows the ankle throughout the cycle.
//  Positions come from `MannequinSkeleton` forward kinematics (model space),
//  which matches the mannequin entity hierarchy because the equipment root
//  and the mannequin root share the anchor origin.
//
//  There is NO per-component timer or extra update subscription: the scene
//  controller calls `update(_:pose:)` once per frame from the single
//  `SceneEvents.Update` clock, right after it poses the mannequin.
//

import Foundation
import RealityKit
import simd

@MainActor
enum EquipmentMotionBinding {

    /// Base (unscaled) length of every two-hand bar mesh along its local X
    /// axis. The bar is scaled at runtime — no mesh is regenerated.
    static let barCanonicalLength: Float = 1.0
    /// Bar extends this far beyond each hand center for a coherent grip.
    static let barGripMargin: Float = 0.05

    /// Target world length for a bar spanning `handSeparation` (clamped).
    static func barLength(handSeparation: Float) -> Float {
        let target = handSeparation + 2 * barGripMargin
        return min(max(target, 0.1), 1.2)
    }

    /// `fittedHands` is false for the procedural fallback mannequin, whose
    /// primitive fist has no fitted fingers: its handles stay on the hand
    /// joint's local Z instead of the skinned body's oblique grip axis.
    static func update(_ contacts: [EquipmentContact], pose: ExercisePose, fittedHands: Bool = true) {
        for contact in contacts {
            switch contact.kind {
            case .barBetweenHands:
                let l = MannequinSkeleton.gripPosition(of: .leftHand, pose: pose)
                let r = MannequinSkeleton.gripPosition(of: .rightHand, pose: pose)
                contact.entity.position = (l + r) * 0.5
                let axis = l - r
                let separation = simd_length(axis)
                if separation > 0.0001 {
                    // Bar's long (X) axis aligns with the hand-to-hand line.
                    contact.entity.orientation = simd_quatf(from: SIMD3(1, 0, 0), to: simd_normalize(axis))
                }
                // Follow the actual hand span by scaling the base mesh's X
                // axis (transform-only; no per-frame mesh/material creation).
                let scaleX = max(barLength(handSeparation: separation) / barCanonicalLength, 0.001)
                contact.entity.scale = SIMD3(scaleX, 1, 1)

            case .gripAtHand(let joint):
                // The handle runs through the closed fist along the grip axis.
                contact.entity.position = MannequinSkeleton.gripPosition(of: joint, pose: pose)
                contact.entity.orientation = fittedHands
                    ? MannequinSkeleton.gripOrientation(of: joint, pose: pose)
                    : MannequinSkeleton.worldOrientation(of: joint, pose: pose)

            case .cable(let top):
                // A cable from the pulley to the midpoint between the grips.
                let l = MannequinSkeleton.gripPosition(of: .leftHand, pose: pose)
                let r = MannequinSkeleton.gripPosition(of: .rightHand, pose: pose)
                let end = (l + r) * 0.5
                let span = top - end
                let length = simd_length(span)
                contact.entity.position = (top + end) * 0.5
                if length > 0.0001 {
                    contact.entity.orientation = simd_quatf(from: SIMD3(0, 1, 0), to: span / length)
                }
                contact.entity.scale = SIMD3(1, max(length, 0.001), 1)

            case .forearmPad(let forearm, let hand):
                // Lateral-raise pad: on the outside of the forearm, mid-way.
                let e = MannequinSkeleton.worldPosition(of: forearm, pose: pose)
                let w = MannequinSkeleton.worldPosition(of: hand, pose: pose)
                let q = MannequinSkeleton.worldOrientation(of: forearm, pose: pose)
                let side: Float = forearm == .rightForearm ? -1 : 1
                contact.entity.position = (e + w) * 0.5 + q.act(SIMD3(side * 0.026, 0, 0))
                contact.entity.orientation = q

            case .footPlate:
                let l = MannequinSkeleton.worldPosition(of: .leftFoot, pose: pose)
                let r = MannequinSkeleton.worldPosition(of: .rightFoot, pose: pose)
                contact.entity.position = (l + r) * 0.5 + SIMD3(0, 0, 0.03)

            case .ankleRoller(let dz):
                let l = MannequinSkeleton.worldPosition(of: .leftFoot, pose: pose)
                let r = MannequinSkeleton.worldPosition(of: .rightFoot, pose: pose)
                contact.entity.position = (l + r) * 0.5 + SIMD3(0, 0, dz)
            }
        }
    }
}
