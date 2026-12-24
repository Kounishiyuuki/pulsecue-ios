//
//  ExerciseMotionLibrary.swift
//  Pulse Cue
//
//  The 10 MVP movement profiles, one per existing text-guided exercise.
//  Each is a looping start→peak→start cycle authored as joint rotations
//  (radians) against the shared `MannequinSkeleton` convention. Values are
//  conservative and intended as a *movement reference*, not a biomechanical
//  claim. Keyed by the real stable `ExerciseID`s already in
//  `ExerciseLibrary`; exercises outside these 10 simply have no profile and
//  fall back to the text-only guide.
//

import Foundation

enum ExerciseMotionLibrary {

    // MARK: - Pose authoring helpers

    private typealias R = JointRotation

    /// Merge partial joint dictionaries into one pose.
    private static func pose(_ parts: [ExerciseJoint: JointRotation]...) -> ExercisePose {
        var merged: [ExerciseJoint: JointRotation] = [:]
        for part in parts { merged.merge(part) { _, new in new } }
        return ExercisePose(merged)
    }

    /// Seated lower body: hips flexed forward, knees bent so shins drop.
    private static func seatedLegs(thigh: Float = -1.35, shin: Float = 1.35) -> [ExerciseJoint: JointRotation] {
        [.leftThigh: R(x: thigh), .rightThigh: R(x: thigh),
         .leftShin: R(x: shin), .rightShin: R(x: shin)]
    }

    /// One left-arm keyframe: upper arm (chest-local), elbow flexion
    /// (negative X = forearm toward the biceps side) and forearm twist
    /// (hand Y; positive turns the left palm toward the front). The right
    /// arm mirrors it: (x, -y, -z), same flexion, negated twist.
    private struct ArmKey {
        let upper: JointRotation
        let fore: Float
        let twist: Float
    }

    private static func arms(_ k: ArmKey) -> [ExerciseJoint: JointRotation] {
        [.leftUpperArm: k.upper, .rightUpperArm: R(x: k.upper.x, y: -k.upper.y, z: -k.upper.z),
         .leftForearm: R(x: k.fore), .rightForearm: R(x: k.fore),
         .leftHand: R(y: k.twist), .rightHand: R(y: -k.twist)]
    }

    /// Hands resting on the seat's side handles (elbows slightly back).
    private static let seatHandles = ArmKey(upper: R(x: 0.803, y: 0.046, z: 0.362), fore: -1.567, twist: 0)
    /// The same for the reclined leg press (torso x -0.3).
    private static let reclinedHandles = ArmKey(upper: R(x: 1.06, y: 0.112, z: 0.412), fore: -1.819, twist: 0)

    /// A start → peak → start loop through IK-solved arm keyframes spaced
    /// evenly over each half. Interpolating between nearby solved keys keeps
    /// the grip on its straight path (Euler lerp across a whole stroke does
    /// not). `base` holds the non-arm joints.
    private static func stroke(_ keys: [ArmKey], base: [ExerciseJoint: JointRotation]) -> [MotionKeyframe] {
        let n = keys.count - 1
        var frames: [MotionKeyframe] = []
        for (i, k) in keys.enumerated() {
            frames.append(MotionKeyframe(progress: Float(i) / Float(n) * 0.5, pose: pose(base, arms(k))))
        }
        for (i, k) in keys.enumerated().reversed().dropFirst() {
            frames.append(MotionKeyframe(progress: 1 - Float(i) / Float(n) * 0.5, pose: pose(base, arms(k))))
        }
        return frames
    }

    // MARK: - Library

    static let all: [ExerciseMotionProfile] = [
        chestPress, latPulldown, seatedRow, shoulderPress, legPress,
        legExtension, legCurl, armCurl, tricepsPushdown, lateralRaise,
    ]

    private static let byId: [ExerciseID: ExerciseMotionProfile] = {
        Dictionary(uniqueKeysWithValues: all.map { ($0.exerciseId, $0) })
    }()

    static func profile(for id: ExerciseID) -> ExerciseMotionProfile? { byId[id] }
    static func profile(for id: ExerciseID?) -> ExerciseMotionProfile? { id.flatMap { byId[$0] } }
    static func hasProfile(for id: ExerciseID?) -> Bool { profile(for: id) != nil }

    // MARK: - Profiles (start → peak → start)

    /// Chest press: seated, elbows bent with hands back at chest, press
    /// straight forward until arms extend, controlled return.
    private static let chestPress = ExerciseMotionProfile(
        exerciseId: "machine_chest_press", duration: 2.6,
        preferredCamera: .side, equipmentScene: .chestPress,
        // Start: handles beside the chest (grip ≈ x±0.33, y1.23, z+0.27),
        // elbows out and behind the torso line. Peak: pressed to grip z+0.58
        // with a soft elbow.
        keyframes: stroke(chestPressArms, base: seatedLegs())
    )

    /// Lat pulldown: arms overhead and straight, pull down so elbows drive
    /// down and hands reach the upper chest, controlled overhead return.
    private static let latPulldown = ExerciseMotionProfile(
        exerciseId: "lat_pulldown", duration: 2.8,
        preferredCamera: .front, equipmentScene: .latPulldown,
        // Slight lean back. Start: wide overhead grip (≈ y1.87). Peak: bar to
        // the upper chest (≈ y1.38, z+0.25) with elbows driven down and out,
        // palms forward.
        keyframes: stroke(latPulldownArms, base: pose(seatedLegs(), [.torso: R(x: -0.12)]).rotations)
    )

    /// Seated row: arms forward and extended, pull elbows rearward until
    /// hands approach the torso, controlled extension.
    private static let seatedRow = ExerciseMotionProfile(
        exerciseId: "machine_seated_row", duration: 2.6,
        preferredCamera: .side, equipmentScene: .seatedRow,
        // Start: arms extended (grip ≈ z+0.56). Peak: neutral handles at the
        // lower ribs (≈ y1.07, z+0.23), elbows pulled behind the torso.
        keyframes: stroke(seatedRowArms, base: seatedLegs())
    )

    /// Shoulder press: elbows flexed near shoulder height, press overhead
    /// until arms extend upward, controlled return.
    private static let shoulderPress = ExerciseMotionProfile(
        exerciseId: "machine_shoulder_press", duration: 2.6,
        preferredCamera: .front, equipmentScene: .shoulderPress,
        // Start: handles just above shoulder height (≈ y1.58), forearms
        // near vertical. Peak: pressed overhead (≈ y1.93), soft elbows.
        keyframes: stroke(shoulderPressArms, base: seatedLegs())
    )

    /// Leg press: reclined, hips/knees deeply flexed, extend legs toward the
    /// footplate without snapping to a locked knee.
    private static let legPress = ExerciseMotionProfile(
        exerciseId: "leg_press", duration: 2.8,
        preferredCamera: .side, equipmentScene: .legPress,
        keyframes: loop(
            start: pose([.torso: R(x: -0.3)], seatedLegs(thigh: -1.6, shin: 1.7), arms(reclinedHandles)),
            peak: pose([.torso: R(x: -0.3)], seatedLegs(thigh: -1.2, shin: 0.5), arms(reclinedHandles))
        )
    )

    /// Leg extension: seated thigh fixed, knee extends the shin forward,
    /// controlled return.
    private static let legExtension = ExerciseMotionProfile(
        exerciseId: "leg_extension", duration: 2.4,
        preferredCamera: .side, equipmentScene: .legExtension,
        keyframes: loop(
            start: pose(seatedLegs(thigh: -1.35, shin: 1.5), arms(seatHandles)),
            peak: pose(seatedLegs(thigh: -1.35, shin: 0.1), arms(seatHandles))
        )
    )

    /// Leg curl: seated thigh fixed, knee flexes the shin rearward,
    /// controlled return.
    private static let legCurl = ExerciseMotionProfile(
        exerciseId: "leg_curl", duration: 2.4,
        preferredCamera: .side, equipmentScene: .legCurl,
        keyframes: loop(
            start: pose(seatedLegs(thigh: -1.35, shin: 0.3), arms(seatHandles)),
            peak: pose(seatedLegs(thigh: -1.35, shin: 1.6), arms(seatHandles))
        )
    )

    /// Machine arm curl: upper arms fixed on the pad, elbows flex the
    /// forearms up, controlled extension.
    private static let armCurl = ExerciseMotionProfile(
        exerciseId: "machine_arm_curl", duration: 2.4,
        preferredCamera: .threeQuarter, equipmentScene: .armCurl,
        // Upper arms rest on a 45° preacher pad; palms supinated, twisted so the bar runs
        // through the fists (solved like the IK tables);
        // elbows flex ~80° from nearly straight, so the bar finishes at
        // shoulder height, below the chin and well in front of the face.
        keyframes: loop(
            start: pose(seatedLegs(), arms(ArmKey(upper: R(x: -0.75, z: 0.06), fore: -0.2, twist: 2.025))),
            peak: pose(seatedLegs(), arms(ArmKey(upper: R(x: -0.75, z: 0.06), fore: -1.6, twist: 2.077)))
        )
    )

    /// Cable triceps pushdown: standing, upper arms close to the torso,
    /// elbows extend the forearms down, controlled flexion return.
    private static let tricepsPushdown = ExerciseMotionProfile(
        exerciseId: "cable_triceps_pushdown", duration: 2.4,
        preferredCamera: .side, equipmentScene: .tricepsPushdown,
        // Rope pushdown: elbows pinned at the sides, neutral grip; forearms
        // extend from above horizontal to straight down.
        keyframes: loop(
            start: pose(arms(ArmKey(upper: R(x: 0.08, z: 0.13), fore: -1.85, twist: 0))),
            peak: pose(arms(ArmKey(upper: R(x: 0.08, z: 0.13), fore: -0.12, twist: 0)))
        )
    )

    /// Lateral raise: standing, arms elevate laterally to about shoulder
    /// height (not overhead), controlled lowering.
    private static let lateralRaise = ExerciseMotionProfile(
        exerciseId: "machine_lateral_raise", duration: 2.6,
        preferredCamera: .front, equipmentScene: .lateralRaise,
        // Arms rise laterally to shoulder height with a soft elbow, palms
        // down; the machine's pads sit on the forearms.
        keyframes: loop(
            start: pose(arms(ArmKey(upper: R(x: -0.1, z: 0.12), fore: -0.25, twist: 0))),
            peak: pose(arms(ArmKey(upper: R(x: -0.1, z: 1.5), fore: -0.25, twist: 0)))
        )
    )

    // MARK: - IK-solved arm strokes

    // chestPress: IK-solved from grip targets (Tools/FormGuide3DBodyPipeline/ik/gen_profiles.py).
    private static let chestPressArms: [ArmKey] = [
        ArmKey(upper: R(x: 0.168, y: 0.083, z: 1.026), fore: -2.007, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: 0.004, y: -0.185, z: 1.027), fore: -1.786, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: -0.163, y: -0.437, z: 0.984), fore: -1.501, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: -0.377, y: -0.685, z: 0.877), fore: -1.129, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: -0.814, y: -0.957, z: 0.559), fore: -0.535, twist: 0), // grip err 0.000 m
    ]
    // latPulldown: IK-solved from grip targets (Tools/FormGuide3DBodyPipeline/ik/gen_profiles.py).
    private static let latPulldownArms: [ArmKey] = [
        ArmKey(upper: R(x: -1.271, y: -0.912, z: 1.43), fore: -0.607, twist: 0.349), // grip err 0.000 m
        ArmKey(upper: R(x: -1.112, y: -0.469, z: 1.41), fore: -1.335, twist: 0.279), // grip err 0.000 m
        ArmKey(upper: R(x: -0.924, y: -0.172, z: 1.304), fore: -1.751, twist: 0.14), // grip err 0.000 m
        ArmKey(upper: R(x: -0.633, y: 0.04, z: 1.118), fore: -2.003, twist: -0.07), // grip err 0.000 m
        ArmKey(upper: R(x: -0.263, y: 0.109, z: 0.891), fore: -2.076, twist: -0.279), // grip err 0.000 m
    ]
    // seatedRow: IK-solved from grip targets (Tools/FormGuide3DBodyPipeline/ik/gen_profiles.py).
    private static let seatedRowArms: [ArmKey] = [
        ArmKey(upper: R(x: -1.05, y: -0.284, z: 0.013), fore: -0.246, twist: 0), // grip err 0.002 m
        ArmKey(upper: R(x: -0.551, y: -0.265, z: 0.128), fore: -0.988, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: -0.227, y: -0.234, z: 0.179), fore: -1.377, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: 0.069, y: -0.199, z: 0.203), fore: -1.661, twist: 0), // grip err 0.000 m
        ArmKey(upper: R(x: 0.367, y: -0.166, z: 0.205), fore: -1.872, twist: 0), // grip err 0.000 m
    ]
    // shoulderPress: IK-solved from grip targets (Tools/FormGuide3DBodyPipeline/ik/gen_profiles.py).
    private static let shoulderPressArms: [ArmKey] = [
        ArmKey(upper: R(x: -1.305, y: 0.303, z: 1.517), fore: -2.033, twist: -0.087), // grip err 0.000 m
        ArmKey(upper: R(x: -1.386, y: -0.039, z: 1.543), fore: -1.833, twist: -0.087), // grip err 0.000 m
        ArmKey(upper: R(x: -1.439, y: -0.368, z: 1.549), fore: -1.548, twist: -0.07), // grip err 0.000 m
        ArmKey(upper: R(x: -1.484, y: -0.706, z: 1.541), fore: -1.16, twist: -0.052), // grip err 0.000 m
        ArmKey(upper: R(x: -1.562, y: -1.148, z: 1.492), fore: -0.512, twist: -0.035), // grip err 0.000 m
    ]

    /// Builds a seamless 3-keyframe loop: start(0) → peak(0.5) → start(1).
    private static func loop(start: ExercisePose, peak: ExercisePose) -> [MotionKeyframe] {
        [
            MotionKeyframe(progress: 0.0, pose: start),
            MotionKeyframe(progress: 0.5, pose: peak),
            MotionKeyframe(progress: 1.0, pose: start),
        ]
    }
}
