//
//  EquipmentSceneFactory.swift
//  Pulse Cue
//
//  Procedural equipment context, split into two kinds:
//
//   - STRUCTURAL (static): seat, backrest, cable tower, thigh pad — fixed
//     reference geometry that never moves.
//   - CONTACT (dynamic): the part the user actually grips/pushes (handle,
//     bar, footplate, roller). On a real machine these are moving components,
//     so they FOLLOW the exercise: each frame their transform is driven from
//     the SAME `ExercisePose` the mannequin uses (see `EquipmentMotionBinding`),
//     via the one existing `SceneEvents.Update` clock — no extra timers.
//
//  iOS 17-safe meshes only (box/sphere). Shoulder press uses two per-hand
//  grips instead of a center bar so nothing crosses the head.
//

import Foundation
import RealityKit
import UIKit
import simd

/// How a dynamic contact entity tracks the mannequin each frame.
enum EquipmentContactKind: Sendable {
    /// One bar spanning both hands (midpoint + orientation + width).
    case barBetweenHands
    /// A small grip pinned to a single hand joint (avoids center-crossing).
    case gripAtHand(ExerciseJoint)
    /// A cable from a fixed pulley point to the grips' midpoint (unit-length
    /// mesh along Y, scaled to the span).
    case cable(top: SIMD3<Float>)
    /// A pad riding on the outside of a forearm (machine lateral raise).
    case forearmPad(forearm: ExerciseJoint, hand: ExerciseJoint)
    /// A plate at the feet midpoint, nudged in the press (+Z) direction.
    case footPlate
    /// A roller at the ankle midpoint, nudged by `dz` along Z.
    case ankleRoller(dz: Float)
}

@MainActor
struct EquipmentContact {
    let entity: ModelEntity
    let kind: EquipmentContactKind
}

@MainActor
enum EquipmentSceneFactory {

    struct Scene {
        let root: Entity
        /// Dynamic contact parts, updated every frame by `EquipmentMotionBinding`.
        let contacts: [EquipmentContact]
        /// Structural parts by name, exposed so tests can assert they stay put.
        let structural: [String: Entity]
    }

    private static var frameMaterial: SimpleMaterial {
        SimpleMaterial(color: UIColor(white: 0.35, alpha: 1.0), roughness: 0.7, isMetallic: true)
    }
    private static var padMaterial: SimpleMaterial {
        SimpleMaterial(color: UIColor(red: 0.22, green: 0.24, blue: 0.30, alpha: 1.0), roughness: 0.9, isMetallic: false)
    }

    private static func box(_ size: SIMD3<Float>, _ position: SIMD3<Float>, _ material: SimpleMaterial) -> ModelEntity {
        let e = ModelEntity(mesh: .generateBox(size: size, cornerRadius: min(size.min(), 0.05) * 0.4), materials: [material])
        e.position = position
        return e
    }

    /// A two-hand bar at the canonical (unscaled) length. Its X axis is later
    /// scaled by `EquipmentMotionBinding` to match the actual hand span, so
    /// the mesh is created ONCE (never per frame).
    private static func barMesh() -> ModelEntity {
        box(SIMD3(EquipmentMotionBinding.barCanonicalLength, 0.032, 0.032), .zero, frameMaterial)
    }

    /// A single handle sized to sit inside the closed fist; its long axis is
    /// local Z, matching the hand frame it is oriented by.
    private static func handle() -> ModelEntity {
        box(SIMD3(0.03, 0.03, 0.13), .zero, frameMaterial)
    }

    private static func addHandles(_ add: (ModelEntity, EquipmentContactKind) -> Void) {
        add(handle(), .gripAtHand(.leftHand))
        add(handle(), .gripAtHand(.rightHand))
    }

    /// The hand shape that fits what the hands hold in this scene.
    static func handGrip(for profile: ExerciseMotionProfile) -> HandGrip {
        switch profile.equipmentScene {
        case .latPulldown, .armCurl: return .bar
        case .lateralRaise, .none: return .open
        case .chestPress, .seatedRow, .shoulderPress, .legPress, .legExtension, .legCurl, .tricepsPushdown: return .handle
        }
    }

    /// Builds the equipment scene for a profile: static structural parts plus
    /// dynamic contact parts (positioned initially via the binding at the
    /// start pose).
    static func makeScene(for profile: ExerciseMotionProfile) -> Scene {
        let root = Entity()
        root.name = "equipment"
        var contacts: [EquipmentContact] = []
        var structural: [String: Entity] = [:]

        func addStructural(_ name: String, _ e: ModelEntity) {
            e.name = name
            structural[name] = e
            root.addChild(e)
        }
        func addContact(_ e: ModelEntity, _ kind: EquipmentContactKind) {
            root.addChild(e)
            contacts.append(EquipmentContact(entity: e, kind: kind))
        }

        switch profile.equipmentScene {
        case .none:
            break // free-standing; mannequin alone reads clearly

        case .lateralRaise:
            addContact(box(SIMD3(0.05, 0.16, 0.08), .zero, padMaterial), .forearmPad(forearm: .leftForearm, hand: .leftHand))
            addContact(box(SIMD3(0.05, 0.16, 0.08), .zero, padMaterial), .forearmPad(forearm: .rightForearm, hand: .rightHand))

        case .chestPress, .seatedRow:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            addStructural("backrest", box(SIMD3(0.42, 0.5, 0.08), SIMD3(0, 1.12, -0.22), padMaterial))
            // Per-hand handles that follow each fist (no bar through the torso).
            addHandles(addContact)

        case .armCurl:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            addStructural("backrest", box(SIMD3(0.42, 0.5, 0.08), SIMD3(0, 1.12, -0.22), padMaterial))
            // Sloped pad under the upper arms (upper arm ≈43° forward); its
            // top face meets the back of the upper arm near the elbow.
            let pad = box(SIMD3(0.46, 0.05, 0.15), SIMD3(0, 1.16, 0.12), padMaterial)
            pad.orientation = simd_quatf(angle: 0.82, axis: SIMD3(1, 0, 0))
            addStructural("armpad", pad)
            addContact(barMesh(), .barBetweenHands)

        case .shoulderPress:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            addStructural("backrest", box(SIMD3(0.42, 0.62, 0.08), SIMD3(0, 1.18, -0.22), padMaterial))
            // Two per-hand grips — no center bar, so nothing crosses the head.
            addHandles(addContact)

        case .latPulldown:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            // Thigh pad sits just over the seated lap (holds the thighs down),
            // not up at chest height.
            addStructural("thighPad", box(SIMD3(0.36, 0.06, 0.16), SIMD3(0, 0.98, 0.30), padMaterial))
            // Bar follows the hands down through the pulldown (not fixed overhead).
            addContact(barMesh(), .barBetweenHands)

        case .legPress:
            addStructural("backrest", box(SIMD3(0.5, 0.5, 0.08), SIMD3(0, 1.0, -0.28), padMaterial))
            addContact(box(SIMD3(0.5, 0.5, 0.06), .zero, frameMaterial), .footPlate)
            addHandles(addContact)

        case .legExtension:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            addStructural("backrest", box(SIMD3(0.42, 0.5, 0.08), SIMD3(0, 1.12, -0.22), padMaterial))
            addContact(box(SIMD3(0.4, 0.09, 0.09), .zero, frameMaterial), .ankleRoller(dz: 0.04))
            addHandles(addContact)

        case .legCurl:
            addStructural("seat", box(SIMD3(0.42, 0.08, 0.42), SIMD3(0, 0.86, -0.02), padMaterial))
            addStructural("backrest", box(SIMD3(0.42, 0.5, 0.08), SIMD3(0, 1.12, -0.22), padMaterial))
            addContact(box(SIMD3(0.4, 0.09, 0.09), .zero, frameMaterial), .ankleRoller(dz: -0.02))
            addHandles(addContact)

        case .tricepsPushdown:
            // Tower in front of the lifter; a rope hangs from its pulley.
            addStructural("tower", box(SIMD3(0.06, 2.1, 0.06), SIMD3(0, 1.05, 0.42), frameMaterial))
            let cable = ModelEntity(mesh: .generateBox(size: SIMD3(0.012, 1, 0.012)), materials: [frameMaterial])
            addContact(cable, .cable(top: SIMD3(0, 2.0, 0.36)))
            addHandles(addContact)
        }

        return Scene(root: root, contacts: contacts, structural: structural)
    }
}
