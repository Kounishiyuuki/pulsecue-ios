//
//  ExerciseMotionProfileTests.swift
//  Pulse CueTests
//
//  Pure (RealityKit-free) tests for the 10 MVP 3D motion profiles and the
//  interpolation engine. Uses the shared skeleton's forward kinematics to
//  assert the *defining* joint pattern of each movement by direction
//  (never degree-perfect), plus structural integrity: finite transforms,
//  seamless loop, determinism, and 1:1 mapping to Exercise / ExerciseGuide.
//

import CoreGraphics
import Foundation
import RealityKit
import simd
import Testing
@testable import Pulse_Cue

struct ExerciseMotionProfileTests {

    private static let mvpIds: [ExerciseID] = [
        "machine_chest_press", "lat_pulldown", "machine_seated_row",
        "machine_shoulder_press", "leg_press", "leg_extension",
        "leg_curl", "machine_arm_curl", "cable_triceps_pushdown",
        "machine_lateral_raise",
    ]

    // MARK: - Structural integrity

    @Test func exactlyTenProfiles() {
        #expect(ExerciseMotionLibrary.all.count == 10)
    }

    @Test func everyProfileMapsToExerciseAndGuideAndIsUnique() {
        var seen = Set<ExerciseID>()
        for profile in ExerciseMotionLibrary.all {
            #expect(seen.insert(profile.exerciseId).inserted, "duplicate \(profile.exerciseId)")
            #expect(ExerciseLibrary.isValid(profile.exerciseId), "no exercise for \(profile.exerciseId)")
            #expect(FormGuideLibrary.guide(for: profile.exerciseId) != nil, "no guide for \(profile.exerciseId)")
        }
    }

    @Test func everyGuidedMvpExerciseHasAProfile() {
        for id in Self.mvpIds {
            #expect(ExerciseMotionLibrary.hasProfile(for: id), "missing profile \(id)")
        }
    }

    @Test func durationsPositiveAndCamerasValid() {
        for profile in ExerciseMotionLibrary.all {
            #expect(profile.duration > 0)
            #expect(Exercise3DCamera.allCases.contains(profile.preferredCamera))
        }
    }

    @Test func posesAreFiniteAcrossWholeCycle() {
        for profile in ExerciseMotionLibrary.all {
            let engine = ExerciseMotionEngine(profile: profile)
            for i in 0...20 {
                let p = Float(i) / 20
                let pose = engine.pose(atProgress: p)
                #expect(pose.isFinite, "non-finite pose in \(profile.exerciseId) at \(p)")
                for joint in ExerciseJoint.allCases {
                    let q = pose[joint].quaternion
                    #expect(q.vector.x.isFinite && q.vector.y.isFinite && q.vector.z.isFinite && q.vector.w.isFinite)
                }
            }
        }
    }

    @Test func loopIsSeamlessProgressZeroEqualsOne() {
        for profile in ExerciseMotionLibrary.all {
            let engine = ExerciseMotionEngine(profile: profile)
            let a = engine.pose(atProgress: 0)
            let b = engine.pose(atProgress: 1)
            for joint in ExerciseJoint.allCases {
                #expect(abs(a[joint].x - b[joint].x) < 0.0001, "\(profile.exerciseId) \(joint) loop x")
                #expect(abs(a[joint].y - b[joint].y) < 0.0001)
                #expect(abs(a[joint].z - b[joint].z) < 0.0001)
            }
        }
    }

    @Test func interpolationIsDeterministic() {
        let engine = ExerciseMotionEngine(profile: ExerciseMotionLibrary.profile(for: "machine_chest_press")!)
        for _ in 0..<10 {
            let a = engine.pose(atProgress: 0.37)
            let b = engine.pose(atProgress: 0.37)
            #expect(a[.rightForearm] == b[.rightForearm])
        }
    }

    @Test func requiredJointsExistInSkeleton() {
        let defined = Set(MannequinSkeleton.bones.map(\.joint))
        for joint in ExerciseJoint.required {
            #expect(defined.contains(joint), "skeleton missing \(joint)")
        }
    }

    // MARK: - Semantic direction (via forward kinematics, sign only)

    private func engine(_ id: ExerciseID) -> ExerciseMotionEngine {
        ExerciseMotionEngine(profile: ExerciseMotionLibrary.profile(for: id)!)
    }
    private func handY(_ e: ExerciseMotionEngine, _ p: Float, _ j: ExerciseJoint = .rightHand) -> Float {
        MannequinSkeleton.worldPosition(of: j, pose: e.pose(atProgress: p)).y
    }
    private func handZ(_ e: ExerciseMotionEngine, _ p: Float, _ j: ExerciseJoint = .rightHand) -> Float {
        MannequinSkeleton.worldPosition(of: j, pose: e.pose(atProgress: p)).z
    }
    private func handX(_ e: ExerciseMotionEngine, _ p: Float, _ j: ExerciseJoint = .rightHand) -> Float {
        MannequinSkeleton.worldPosition(of: j, pose: e.pose(atProgress: p)).x
    }

    @Test func chestPressHandsMoveForwardOnPress() {
        let e = engine("machine_chest_press")
        #expect(handZ(e, 0.5) > handZ(e, 0.0) + 0.05) // pressed forward (+Z)
    }

    @Test func latPulldownHandsMoveDownFromOverhead() {
        let e = engine("lat_pulldown")
        #expect(handY(e, 0.0) > handY(e, 0.5) + 0.15) // start overhead, peak low
    }

    @Test func seatedRowHandsMoveTowardBody() {
        let e = engine("machine_seated_row")
        #expect(handZ(e, 0.0) > handZ(e, 0.5) + 0.05) // start forward, peak near torso
    }

    @Test func shoulderPressHandsMoveOverhead() {
        let e = engine("machine_shoulder_press")
        #expect(handY(e, 0.5) > handY(e, 0.0) + 0.1) // pressed up
    }

    @Test func legExtensionFootMovesForwardAsKneeExtends() {
        let e = engine("leg_extension")
        let z0 = MannequinSkeleton.worldPosition(of: .rightFoot, pose: e.pose(atProgress: 0)).z
        let z1 = MannequinSkeleton.worldPosition(of: .rightFoot, pose: e.pose(atProgress: 0.5)).z
        #expect(z1 > z0 + 0.1) // shin extends forward
    }

    @Test func legCurlFootMovesRearwardAsKneeFlexes() {
        let e = engine("leg_curl")
        let z0 = MannequinSkeleton.worldPosition(of: .rightFoot, pose: e.pose(atProgress: 0)).z
        let z1 = MannequinSkeleton.worldPosition(of: .rightFoot, pose: e.pose(atProgress: 0.5)).z
        #expect(z1 < z0 - 0.05) // heel curls back
    }

    @Test func armCurlHandRisesAsElbowFlexes() {
        let e = engine("machine_arm_curl")
        #expect(handY(e, 0.5) > handY(e, 0.0) + 0.1)
    }

    @Test func tricepsPushdownHandDropsAsElbowExtends() {
        let e = engine("cable_triceps_pushdown")
        #expect(handY(e, 0.0) > handY(e, 0.5) + 0.05) // forearm extends down
    }

    @Test func lateralRaiseArmsElevateLaterally() {
        let e = engine("machine_lateral_raise")
        // Right hand goes up and further out to the character's right (-X).
        #expect(handY(e, 0.5) > handY(e, 0.0) + 0.1)
        #expect(handX(e, 0.5) < handX(e, 0.0) - 0.1)
    }

    // MARK: - Stronger spatial constraints (torso reference)
    //
    // Torso column reference (rest): chest ≈ (0,1.25,0); the trunk spans
    // roughly |x|<0.10, |z|<0.10, y∈[0.9,1.45]. Torso front surface z≈+0.08.
    // Backrest plane ≈ z=-0.22. Shoulder rest y≈1.35.

    private let torsoFrontZ: Float = 0.08
    private let backrestZ: Float = -0.22
    private let shoulderY: Float = 1.35

    private func pos(_ e: ExerciseMotionEngine, _ p: Float, _ j: ExerciseJoint) -> SIMD3<Float> {
        MannequinSkeleton.worldPosition(of: j, pose: e.pose(atProgress: p))
    }
    /// Shoulder→hand reach (elbow-extension proxy).
    private func reach(_ e: ExerciseMotionEngine, _ p: Float) -> Float {
        simd_distance(pos(e, p, .rightShoulder), pos(e, p, .rightHand))
    }

    @Test func chestPressStaysInChestRegionAndPressesForward() {
        let e = engine("machine_chest_press")
        // Start hands near chest height (not lower abdomen).
        #expect((0.95...1.45).contains(handY(e, 0.0)))
        // Both hands stay in front of the torso surface (no penetration).
        for p: Float in [0, 0.25, 0.5, 0.75] {
            #expect(pos(e, p, .rightHand).z > torsoFrontZ)
            #expect(pos(e, p, .leftHand).z > torsoFrontZ)
        }
        // Peak is forward of start and elbows more extended.
        #expect(handZ(e, 0.5) > handZ(e, 0.0))
        #expect(reach(e, 0.5) > reach(e, 0.0))
    }

    @Test func latPulldownStartsOverheadEndsUpperChestInFront() {
        let e = engine("lat_pulldown")
        // Start hands above the shoulders (overhead).
        #expect(handY(e, 0.0) > shoulderY)
        // Peak below start, but above a conservative lower-torso boundary
        // (not pelvis level ≈ 0.95).
        #expect(handY(e, 0.5) < handY(e, 0.0))
        #expect(handY(e, 0.5) > 1.0)
        // Hands remain in front of / aligned with the trunk (not behind).
        for p: Float in [0, 0.25, 0.5] {
            #expect(pos(e, p, .rightHand).z > -0.05)
        }
    }

    @Test func seatedRowApproachesTorsoWithoutPenetrating() {
        let e = engine("machine_seated_row")
        // Start hands well forward.
        #expect(handZ(e, 0.0) > 0.30)
        // Peak closer to torso than start, but stops in front of the torso
        // surface and never reaches behind the backrest.
        #expect(handZ(e, 0.5) < handZ(e, 0.0))
        for p: Float in [0, 0.25, 0.5, 0.75] {
            #expect(pos(e, p, .rightHand).z > torsoFrontZ)   // no torso penetration
            #expect(pos(e, p, .rightHand).z > backrestZ)     // not behind backrest
        }
    }

    @Test func legPressExtendsFromFlexedTowardPlate() {
        let e = engine("leg_press")
        let startShin = e.pose(atProgress: 0)[.rightShin].x
        let peakShin = e.pose(atProgress: 0.5)[.rightShin].x
        // Knee moves from more-flexed toward more-extended…
        #expect(peakShin < startShin)
        // …but not into hyperextension (shin stays flexed past straight).
        #expect(peakShin > 0.2)
        // Feet move toward the plate direction (+Z).
        let footStartZ = pos(e, 0, .rightFoot).z
        let footPeakZ = pos(e, 0.5, .rightFoot).z
        #expect(footPeakZ > footStartZ + 0.1)
        // Finite + loop-compatible endpoints.
        #expect(pos(e, 0, .rightFoot).x.isFinite && pos(e, 1, .rightFoot).z.isFinite)
        #expect(abs(pos(e, 0, .rightFoot).z - pos(e, 1, .rightFoot).z) < 0.0001)
    }

    // MARK: - Shoulder girdle share of a raised arm

    @Test func eulerXYZInvertsJointRotationQuaternion() {
        for x in stride(from: Float(-1.4), through: 1.4, by: 0.35) {
            for y in stride(from: Float(-1.2), through: 1.2, by: 0.4) {
                for z in stride(from: Float(-1.6), through: 1.6, by: 0.4) {
                    let q = JointRotation(x: x, y: y, z: z).quaternion
                    let back = ExerciseMotionLibrary.eulerXYZ(q).quaternion
                    #expect(abs(simd_dot(q.vector, back.vector)) > 0.9999, "(\(x), \(y), \(z))")
                }
            }
        }
    }

    /// The clavicle takes a bounded, mirrored share only when the arm is
    /// raised; low-arm exercises keep the girdle at rest.
    @Test func shoulderGirdleRisesOnlyWithRaisedArms() {
        for profile in ExerciseMotionLibrary.all {
            let e = ExerciseMotionEngine(profile: profile)
            for i in 0...20 {
                let pose = e.pose(atProgress: Float(i) / 20)
                let l = pose[.leftShoulder], r = pose[.rightShoulder]
                #expect(l.z >= 0 && l.z <= 0.25 + 1e-4, "\(profile.exerciseId) girdle \(l.z)")
                #expect(abs(l.z + r.z) < 1e-4 && l.x == 0 && l.y == 0, "\(profile.exerciseId) girdle not mirrored")
            }
        }
        for id: ExerciseID in ["leg_press", "leg_extension", "leg_curl", "cable_triceps_pushdown"] {
            let pose = engine(id).pose(atProgress: 0.5)
            #expect(pose[.leftShoulder].z < 0.01, "\(id) arms are low; girdle should stay (near) rest: \(pose[.leftShoulder].z)")
        }
        #expect(engine("machine_shoulder_press").pose(atProgress: 0.5)[.leftShoulder].z > 0.15)
    }
}

// MARK: - Body mesh and muscle highlight

/// Elbows only bend toward the biceps side (negative forearm X under the
/// skeleton's convention) and knees only toward the back (positive shin X):
/// a sign error here renders as a hyperextended joint.
struct JointDirectionTests {
    @Test func elbowsAndKneesNeverHyperextendAcrossAnyCycle() {
        for profile in ExerciseMotionLibrary.all {
            let engine = ExerciseMotionEngine(profile: profile)
            for i in 0...40 {
                let pose = engine.pose(atProgress: Float(i) / 40)
                for j: ExerciseJoint in [.leftForearm, .rightForearm] {
                    #expect(pose[j].x <= 0.001 && pose[j].y == 0 && pose[j].z == 0,
                            "\(profile.exerciseId) \(j) bends backward at \(i)/40: \(pose[j])")
                }
                for j: ExerciseJoint in [.leftShin, .rightShin] {
                    #expect(pose[j].x >= -0.001, "\(profile.exerciseId) \(j) hyperextends at \(i)/40")
                }
            }
        }
    }

    @Test func armsStayMirrorSymmetric() {
        for profile in ExerciseMotionLibrary.all {
            let engine = ExerciseMotionEngine(profile: profile)
            for i in 0...20 {
                let pose = engine.pose(atProgress: Float(i) / 20)
                let l = MannequinSkeleton.gripPosition(of: .leftHand, pose: pose)
                let r = MannequinSkeleton.gripPosition(of: .rightHand, pose: pose)
                #expect(abs(l.x + r.x) < 0.002 && abs(l.y - r.y) < 0.002 && abs(l.z - r.z) < 0.002,
                        "\(profile.exerciseId) asymmetric grip at \(i)/20")
            }
        }
    }
}

@MainActor
struct MannequinMuscleTests {

    @Test
    func everyGuidedExerciseNamesItsMusclesAndNothingElseGuesses() {
        for profile in ExerciseMotionLibrary.all {
            let map = MuscleMap.forExercise(profile.exerciseId)
            #expect(map != nil, "\(profile.exerciseId.rawValue) has no muscle map")
            guard let map else { continue }
            #expect(!map.primary.isEmpty)
            #expect(Set(map.primary).isDisjoint(with: map.secondary))
        }
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "barbell_squat")) == nil)
    }

    @Test
    func theMapsMatchTheMovements() {
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "machine_chest_press"))?.primary == [.pectorals])
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "lat_pulldown"))?.primary == [.lats])
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "leg_curl"))?.primary == [.hamstrings])
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "machine_lateral_raise"))?.primary == [.sideDelts])
        #expect(MuscleMap.forExercise(ExerciseID(rawValue: "cable_triceps_pushdown"))?.primary == [.triceps])
    }

    @Test
    func aPrimaryRoleWinsOverASecondaryOne() {
        let map = MuscleMap(primary: [.lats], secondary: [.lats, .biceps])
        #expect(map.roles[.lats] == .primary)
        #expect(map.roles[.biceps] == .secondary)
    }

    @Test
    func everyBodySegmentIsAClosedOutwardFacingSurface() {
        for segment in MannequinFactory.segments {
            let mesh = MannequinFactory.loft(segment.rings)
            #expect(mesh.positions.count == segment.rings.count * MannequinFactory.ringSides)
            #expect(mesh.indices.count == (segment.rings.count - 1) * MannequinFactory.ringSides * 6)
            #expect(mesh.indices.allSatisfy { Int($0) < mesh.positions.count })
            #expect(mesh.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
            for (i, (p, n)) in zip(mesh.positions, mesh.normals).enumerated() {
                // Away from the ring's own centre.
                let ring = segment.rings[i / MannequinFactory.ringSides]
                #expect(simd_dot(SIMD2(p.x, p.z - ring.z), SIMD2(n.x, n.z)) >= -0.0001)
            }
            // Triangles wind counter-clockwise seen from outside.
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])]
                let c = mesh.positions[Int(mesh.indices[t + 2])]
                let face = simd_cross(b - a, c - a)
                let ring = segment.rings[Int(mesh.indices[t]) / MannequinFactory.ringSides]
                let centre = (a + b + c) / 3 - SIMD3(0, 0, ring.z)
                guard simd_length(face) > 1e-9, simd_length(SIMD2(centre.x, centre.z)) > 0.01 else { continue }
                #expect(simd_dot(SIMD2(face.x, face.z), SIMD2(centre.x, centre.z)) > -1e-7)
            }
        }
    }

    @Test
    func everyMuscleShellSitsOnItsBoneAndOutsideTheBody() {
        let bodies = Dictionary(MannequinFactory.segments.map { ($0.joint, $0.rings) }, uniquingKeysWith: { a, _ in a })
        for region in MuscleRegion.allCases {
            let shells = MannequinFactory.shells(for: region)
            #expect(!shells.isEmpty, "\(region) has no shell")
            for shell in shells {
                #expect(shell.ranges.count == shell.rings.count)
                let body = bodies[shell.joint] ?? []
                for ring in shell.rings {
                    guard let lower = body.filter({ $0.y <= ring.y }).max(by: { $0.y < $1.y }),
                          let upper = body.filter({ $0.y >= ring.y }).min(by: { $0.y < $1.y }) else { continue }
                    #expect(ring.rx >= min(lower.rx, upper.rx))
                    #expect(ring.rz >= min(lower.rz, upper.rz))
                }
            }
        }
    }

    @Test
    func rightSideShellsMirrorTheLeft() {
        let left = MannequinFactory.outline(center: 0.31, halfWidths: [0.1, 0.2], count: 2)
        let right = MannequinFactory.mirrorAngles(left)
        for (l, r) in zip(left, right) {
            #expect(abs(cos(l.lowerBound) + cos(r.upperBound)) < 1e-5)
            #expect(abs(sin(l.lowerBound) - sin(r.upperBound)) < 1e-5)
        }
        let biceps = MannequinFactory.shells(for: .biceps)
        #expect(Set(biceps.map(\.joint)) == [.leftUpperArm, .rightUpperArm])
    }

    /// The fallback mannequin's size, independent of how fast the machine
    /// is: every joint, a bounded triangle count, and one mesh per distinct
    /// lofted shape (mirrored limbs reuse the left one's mesh).
    @Test
    func theMannequinStaysSmallAndSharesMirroredMeshes() {
        let muscles = MuscleMap.forExercise(ExerciseID(rawValue: "lat_pulldown")) ?? .none
        let built = MannequinFactory.makeMannequin(muscles: muscles)
        #expect(built.joints.count == MannequinSkeleton.bones.count)

        let triangles = MannequinFactory.segments.reduce(0) { $0 + MannequinFactory.loft($1.rings).indices.count / 3 }
        #expect(triangles < 10_000)

        // Keep the meshes alive while comparing: an ObjectIdentifier of a
        // released temporary can be reused and would merge distinct meshes.
        var bodyMeshes: [MeshResource] = [], bodyEntities = 0, models = 0
        var stack: [Entity] = [built.root]
        while let e = stack.popLast() {
            stack.append(contentsOf: e.children)
            guard let model = e as? ModelEntity, let mesh = model.model?.mesh else { continue }
            models += 1
            if e.name.hasPrefix("body.") {
                bodyEntities += 1
                if !bodyMeshes.contains(where: { $0 === mesh }) { bodyMeshes.append(mesh) }
            }
        }
        let distinctShapes = Set(MannequinFactory.segments.map(\.rings)).count
        #expect(bodyEntities == MannequinFactory.segments.count)
        #expect(bodyMeshes.count == distinctShapes, "mirrored limbs should reuse one mesh: \(bodyMeshes.count) meshes, \(distinctShapes) shapes, \(bodyEntities) segments")
        #expect(distinctShapes < MannequinFactory.segments.count)
        let shells = muscles.roles.keys.reduce(0) { $0 + MannequinFactory.shells(for: $1).count }
        #expect(models == MannequinFactory.segments.count + MannequinFactory.jointFill.count + shells)
    }

    @Test
    func theLegendNamesMusclesByRole() {
        #expect(MuscleLegend.names([.upperBack, .biceps]) == "僧帽筋・菱形筋、上腕二頭筋")
    }
}

/// The bundled skinned body: loads, binds every skeleton joint, follows the
/// same forward kinematics as the motion tests, and paints primary and
/// secondary regions distinctly in both appearances.
@MainActor
struct FormGuideBodyTests {
    @Test func fingersAreSeparateJointsThatEachGripShapes() throws {
        let body = try FormGuideBody.makeInstance(muscles: .none, dark: true, grip: .open)
        #expect(body.fingers.count == 30)
        let open = body.fingers.map { body.entity.jointTransforms[$0.index].rotation }
        for grip in [HandGrip.bar, .handle, .dumbbell] {
            body.setGrip(grip)
            let closed = body.fingers.map { body.entity.jointTransforms[$0.index].rotation }
            // Every non-thumb base joint flexes well past the open hand.
            // Every finger joint (thumb included) turns away from the open hand,
            // the non-thumb bases by more than a radian.
            for (i, finger) in body.fingers.enumerated() {
                let turn = (closed[i] * open[i].inverse).angle
                let limit: Float = finger.name.hasSuffix("1") && !finger.name.contains("Thumb") ? 1.0 : 0.05
                #expect(min(turn, 2 * .pi - turn) > limit, "\(grip) \(finger.name)")
            }
        }
    }

    @Test func eachExerciseUsesTheGripOfItsEquipment() throws {
        let expected: [ExerciseID: HandGrip] = [
            "lat_pulldown": .bar, "machine_arm_curl": .bar, "machine_lateral_raise": .open,
            "machine_chest_press": .handle, "machine_seated_row": .handle, "machine_shoulder_press": .handle,
            "leg_press": .handle, "leg_extension": .handle, "leg_curl": .handle, "cable_triceps_pushdown": .handle,
        ]
        for (id, grip) in expected {
            let profile = try #require(ExerciseMotionLibrary.profile(for: id))
            #expect(EquipmentSceneFactory.handGrip(for: profile) == grip, "\(id)")
        }
    }

    @Test func bodyLoadsAndBindsAllSkeletonJoints() throws {
        let body = try FormGuideBody.makeInstance(muscles: .none, dark: true)
        let joints = Set(body.jointIndex.map(\.0))
        #expect(joints == Set(MannequinSkeleton.bones.map(\.joint)))
    }

    @Test func jointTransformsAreTheSkeletonForwardKinematics() throws {
        let profile = try #require(ExerciseMotionLibrary.profile(for: "machine_chest_press"))
        let pose = ExerciseMotionEngine(profile: profile).pose(atProgress: 0.3)
        let body = try FormGuideBody.makeInstance(muscles: .none, dark: true)
        body.apply(pose)
        for (joint, index) in body.jointIndex {
            let t = body.entity.jointTransforms[index]
            #expect(simd_distance(t.translation, MannequinSkeleton.restOffset(of: joint)) < 1e-5)
            #expect(abs(simd_dot(t.rotation.vector, pose[joint].quaternion.vector)) > 0.9999, "\(joint)")
        }
    }

    @Test func composedTextureSeparatesPrimaryAndSecondary() throws {
        let map = try #require(MuscleMap.forExercise("machine_chest_press"))
        for dark in [true, false] {
            let palette = FormGuideBody.Palette.resolve(dark: dark)
            let image = try FormGuideBody.composeTexture(muscles: map, palette: palette)
            let data = try #require(image.dataProvider?.data as Data?)
            var primary = 0, secondary = 0
            func near(_ c: SIMD3<Float>, _ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
                abs(c.x * 255 - Float(r)) < 3 && abs(c.y * 255 - Float(g)) < 3 && abs(c.z * 255 - Float(b)) < 3
            }
            for i in stride(from: 0, to: data.count, by: 4) {
                if near(palette.primary, data[i], data[i + 1], data[i + 2]) { primary += 1 }
                if near(palette.secondary, data[i], data[i + 1], data[i + 2]) { secondary += 1 }
            }
            #expect(primary > 2000 && secondary > 2000, "dark=\(dark) primary=\(primary) secondary=\(secondary)")
            // Distinguishable: the two role colors are far apart.
            #expect(simd_distance(palette.primary, palette.secondary) > 0.25, "dark=\(dark)")
            #expect(simd_distance(palette.secondary, palette.skin) > 0.15, "dark=\(dark)")
        }
    }

    @Test func noMusclesMeansPlainSkin() throws {
        let palette = FormGuideBody.Palette.resolve(dark: true)
        let image = try FormGuideBody.composeTexture(muscles: .none, palette: palette)
        let data = try #require(image.dataProvider?.data as Data?)
        #expect(abs(Float(data[0]) - palette.skin.x * 255) < 2)
    }
}

@MainActor
struct FormGuideBodyCostTests {
    /// Cold load + first texture, then a reopen that must hit the caches.
    @Test func reopeningReusesTheCachedMeshAndTexture() throws {
        let map = try #require(MuscleMap.forExercise("lat_pulldown"))
        let t0 = Date()
        _ = try FormGuideBody.makeInstance(muscles: map, dark: true)
        let first = Date().timeIntervalSince(t0)
        let t1 = Date()
        for _ in 0..<5 { _ = try FormGuideBody.makeInstance(muscles: map, dark: true) }
        let reopen = Date().timeIntervalSince(t1) / 5
        let t2 = Date()
        _ = try FormGuideBody.composeTexture(muscles: map, palette: .resolve(dark: false))
        let compose = Date().timeIntervalSince(t2)
        #expect(reopen < first, "reopen should be cheaper than the first open")
        #expect(reopen < 0.1, "reopen \(reopen)s")
    }
}

/// Wall-clock cost of building the fallback mannequin, separated from the
/// structural checks above. CI simulators run 10–20× slower than a Mac and
/// share their cores with parallel tests, so an absolute budget there fails
/// on the machine, not the code. This compares the build with the same
/// process generating a fixed reference mesh, so machine speed cancels out;
/// a regression (many more meshes, uncached limbs, per-build heavy work)
/// still moves the ratio. Warm-up first; best of several runs.
@Suite(.serialized)
@MainActor
struct MannequinBuildPerformanceTests {

    private func best(of runs: Int, _ body: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<runs).map { _ in clock.measure(body) }.min() ?? .zero
    }

    /// A 28 × 24 lofted-cylinder-sized grid (≈1300 triangles), close to one
    /// mannequin segment.
    private func referenceMesh() -> MeshResource? {
        let cols = 28, rows = 24
        var positions: [SIMD3<Float>] = []
        for r in 0...rows { for c in 0...cols { positions.append(SIMD3(Float(c) * 0.01, Float(r) * 0.01, 0)) } }
        var indices: [UInt32] = []
        for r in 0..<rows { for c in 0..<cols {
            let a = UInt32(r * (cols + 1) + c), b = a + 1, d = a + UInt32(cols + 1), e = d + 1
            indices += [a, d, b, b, d, e]
        } }
        var descriptor = MeshDescriptor(name: "reference")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.primitives = .triangles(indices)
        return try? MeshResource.generate(from: [descriptor])
    }

    @Test
    func buildingTheMannequinIsCheap() throws {
        let muscles = MuscleMap.forExercise(ExerciseID(rawValue: "lat_pulldown")) ?? .none
        _ = MannequinFactory.makeMannequin(muscles: muscles)
        _ = try #require(referenceMesh())
        let build = best(of: 5) { _ = MannequinFactory.makeMannequin(muscles: muscles) }
        let reference = best(of: 5) { _ = referenceMesh() }
        let ratio = build / reference
        print("MannequinBuildPerformanceTests: build \(build), reference mesh \(reference), ratio \(ratio)")
        #expect(ratio < 150, "build \(build) vs reference \(reference)")
    }
}

