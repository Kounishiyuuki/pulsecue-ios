//
//  FormGuideBody.swift
//  Pulse Cue
//
//  The skinned human body used by the Form Guide. The mesh is generated
//  offline from MakeHuman's CC0 base assets (see
//  Tools/FormGuide3DBodyPipeline) and bound to the same 22 joints as
//  `MannequinSkeleton`, with each joint's bind pose at its rest offset and
//  no rest rotation. Driving it is therefore the same forward kinematics the
//  motion tests use: joint i gets `translate(restOffset) * rotate(pose)`.
//
//  Muscle highlighting is a texture: five RGB mask images hold one soft
//  mask per `MuscleRegion` (three per file, in `allCases` order), and a body
//  texture is composed per exercise and appearance. The mesh template, the
//  composed textures and nothing else are cached, so reopening a guide
//  reuses work instead of rebuilding meshes.
//

import CoreGraphics
import Foundation
import ImageIO
import RealityKit
import SwiftUI
import UIKit

@MainActor
enum FormGuideBody {
    static let meshResource = "FormGuideBody"
    static let maskResource = "FormGuideMuscles"
    static let maskFileCount = 5

    struct Instance {
        let entity: ModelEntity
        /// `entity.jointTransforms` index for each driven joint.
        let jointIndex: [(ExerciseJoint, Int)]
        /// Finger joints: index, name and rest offset. Posed once per grip;
        /// `apply` leaves them as they are.
        let fingers: [(index: Int, name: String, rest: SIMD3<Float>)]

        func setGrip(_ grip: HandGrip) {
            let pose = FormGuideHandRig.pose(grip)
            var transforms = entity.jointTransforms
            for finger in fingers {
                transforms[finger.index] = Transform(
                    scale: .one,
                    rotation: FormGuideBody.fingerRotation(finger.name, pose: pose),
                    translation: finger.rest
                )
            }
            entity.jointTransforms = transforms
        }

        func apply(_ pose: ExercisePose) {
            var transforms = entity.jointTransforms
            for (joint, index) in jointIndex {
                transforms[index] = Transform(
                    scale: .one,
                    rotation: pose[joint].quaternion,
                    translation: MannequinSkeleton.restOffset(of: joint)
                )
            }
            entity.jointTransforms = transforms
        }
    }

    enum LoadError: Error {
        case missingResource(String)
        case noSkinnedModel
        case unknownJoint(String)
        case unreadableMask(String)
    }

    // MARK: - Mesh template (loaded once per process)

    private static var template: ModelEntity?

    static func makeInstance(muscles: MuscleMap, dark: Bool, grip: HandGrip = .handle) throws -> Instance {
        let base = try loadTemplate()
        let entity = base.clone(recursive: true)
        var index: [(ExerciseJoint, Int)] = []
        var fingers: [(index: Int, name: String, rest: SIMD3<Float>)] = []
        let rest = entity.jointTransforms
        for (i, name) in entity.jointNames.enumerated() {
            let leaf = name.split(separator: "/").last.map(String.init) ?? name
            if let joint = ExerciseJoint(rawValue: leaf) {
                index.append((joint, i))
            } else if FormGuideHandRig.axes[leaf] != nil {
                fingers.append((i, leaf, rest[i].translation))
            } else {
                throw LoadError.unknownJoint(name)
            }
        }
        entity.model?.materials = [try material(muscles: muscles, dark: dark)]
        let instance = Instance(entity: entity, jointIndex: index, fingers: fingers)
        instance.setGrip(grip)
        return instance
    }

    /// Local rotation of a finger joint ("leftIndex2") for a grip: flexion
    /// about the joint's own axis, plus the thumb's spread at its base.
    static func fingerRotation(_ name: String, pose: FormGuideHandRig.Pose) -> simd_quatf {
        guard let axes = FormGuideHandRig.axes[name], let segment = Int(String(name.last ?? "0")),
              (1...3).contains(segment) else { return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1) }
        let finger = name.drop { $0.isLowercase }.dropLast().lowercased()
        let flex = pose.flex[finger]?[segment - 1] ?? 0
        var q = simd_quatf(angle: flex, axis: simd_normalize(axes.flex))
        if finger == "thumb", segment == 1 {
            q = simd_quatf(angle: pose.thumbSpread, axis: simd_normalize(axes.spread)) * q
        }
        return q
    }

    static func setAppearance(of instance: Instance, muscles: MuscleMap, dark: Bool) throws {
        instance.entity.model?.materials = [try material(muscles: muscles, dark: dark)]
    }

    private static func loadTemplate() throws -> ModelEntity {
        if let template { return template }
        guard let url = Bundle.main.url(forResource: meshResource, withExtension: "usdc") else {
            throw LoadError.missingResource("\(meshResource).usdc")
        }
        let root = try Entity.load(contentsOf: url)
        guard let model = firstSkinnedModel(in: root) else { throw LoadError.noSkinnedModel }
        model.removeFromParent()
        template = model
        return model
    }

    private static func firstSkinnedModel(in entity: Entity) -> ModelEntity? {
        if let model = entity as? ModelEntity, !model.jointNames.isEmpty { return model }
        for child in entity.children {
            if let found = firstSkinnedModel(in: child) { return found }
        }
        return nil
    }

    // MARK: - Muscle texture

    /// Colors per appearance. Light mode uses a darker body so the white
    /// card does not wash out the figure, and a deeper secondary tint.
    struct Palette: Equatable {
        let skin: SIMD3<Float>
        let primary: SIMD3<Float>
        let secondary: SIMD3<Float>

        static func resolve(dark: Bool) -> Palette {
            let accent = rgb(UIColor(AppTheme.accent), dark: dark)
            if dark {
                let skin = SIMD3<Float>(0.78, 0.80, 0.83)
                return Palette(skin: skin, primary: accent, secondary: blend(skin, SIMD3(0.55, 0.78, 0.98), 0.62))
            } else {
                let skin = SIMD3<Float>(0.70, 0.72, 0.76)
                return Palette(skin: skin, primary: accent, secondary: blend(skin, SIMD3(0.25, 0.47, 0.80), 0.55))
            }
        }

        private static func rgb(_ color: UIColor, dark: Bool) -> SIMD3<Float> {
            let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
            return SIMD3(Float(r), Float(g), Float(b))
        }
    }

    private struct TextureKey: Hashable {
        let primary: [MuscleRegion]
        let secondary: [MuscleRegion]
        let dark: Bool
    }
    private static var textures: [TextureKey: TextureResource] = [:]
    private static var textureOrder: [TextureKey] = []
    /// A composed 1024² texture is ~4 MB of GPU memory; keep only a few.
    private static let textureLimit = 3

    private static func material(muscles: MuscleMap, dark: Bool) throws -> RealityKit.Material {
        let key = TextureKey(primary: muscles.primary, secondary: muscles.secondary, dark: dark)
        let texture: TextureResource
        if let cached = textures[key] {
            texture = cached
            textureOrder.removeAll { $0 == key }
        } else {
            let image = try composeTexture(muscles: muscles, palette: .resolve(dark: dark))
            texture = try TextureResource.generate(from: image, options: .init(semantic: .color))
            textures[key] = texture
            if textureOrder.count >= textureLimit {
                textures[textureOrder.removeFirst()] = nil
            }
        }
        textureOrder.append(key)
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: .white, texture: .init(texture))
        m.roughness = 0.62
        m.metallic = 0.0
        m.clearcoat = 0.12
        m.clearcoatRoughness = 0.5
        return m
    }

    /// Paints `skin`, then secondary regions, then primary regions on top, each
    /// weighted by its soft mask. Pure CPU; done once per cache miss.
    static func composeTexture(muscles: MuscleMap, palette: Palette) throws -> CGImage {
        let roles = muscles.roles
        let regions = MuscleRegion.allCases
        var size = 0
        var out: [UInt8] = []
        // Accumulate the strongest mask value per role.
        var secondary: [UInt8] = []
        var primary: [UInt8] = []
        for file in 0..<maskFileCount {
            let channels = (0..<3).compactMap { c -> (Int, MuscleRole)? in
                let r = file * 3 + c
                guard r < regions.count, let role = roles[regions[r]] else { return nil }
                return (c, role)
            }
            guard !channels.isEmpty else { continue }
            let mask = try loadMask(file)
            if size == 0 {
                size = mask.width
                secondary = [UInt8](repeating: 0, count: size * size)
                primary = secondary
            }
            guard mask.width == size, mask.height == size else { throw LoadError.unreadableMask("size \(file)") }
            mask.bytes.withUnsafeBufferPointer { src in
                for (c, role) in channels {
                    if role == .primary {
                        accumulate(into: &primary, src: src, channel: c, mask: mask)
                    } else {
                        accumulate(into: &secondary, src: src, channel: c, mask: mask)
                    }
                }
            }
        }
        if size == 0 { size = 64 }
        out = [UInt8](repeating: 255, count: size * size * 4)
        let skin = palette.skin * 255, sec = palette.secondary * 255, pri = palette.primary * 255
        out.withUnsafeMutableBufferPointer { dst in
            for i in 0..<(size * size) {
                var c = skin
                if !secondary.isEmpty {
                    let s = Float(secondary[i]) / 255
                    if s > 0 { c += (sec - c) * s }
                    let p = Float(primary[i]) / 255
                    if p > 0 { c += (pri - c) * p }
                }
                dst[i * 4] = UInt8(c.x.rounded())
                dst[i * 4 + 1] = UInt8(c.y.rounded())
                dst[i * 4 + 2] = UInt8(c.z.rounded())
            }
        }
        let data = Data(out) as CFData
        guard let provider = CGDataProvider(data: data),
              let image = CGImage(
                  width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            throw LoadError.unreadableMask("compose")
        }
        return image
    }

    private struct Mask {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let bytesPerPixel: Int
        let bytes: [UInt8]
    }

    private static func accumulate(into acc: inout [UInt8], src: UnsafeBufferPointer<UInt8>, channel: Int, mask: Mask) {
        acc.withUnsafeMutableBufferPointer { a in
            for y in 0..<mask.height {
                let row = y * mask.bytesPerRow
                for x in 0..<mask.width {
                    let v = src[row + x * mask.bytesPerPixel + channel]
                    let i = y * mask.width + x
                    if v > a[i] { a[i] = v }
                }
            }
        }
    }

    /// Reads the raw decoded bytes. The masks are 8-bit RGB without a color
    /// profile, so no color conversion may touch them.
    private static func loadMask(_ file: Int) throws -> Mask {
        let name = "\(maskResource)\(file)"
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 8, image.bitsPerPixel == 24 || image.bitsPerPixel == 32,
              let data = image.dataProvider?.data else {
            throw LoadError.unreadableMask(name)
        }
        let length = CFDataGetLength(data)
        var bytes = [UInt8](repeating: 0, count: length)
        CFDataGetBytes(data, CFRange(location: 0, length: length), &bytes)
        return Mask(width: image.width, height: image.height, bytesPerRow: image.bytesPerRow,
                    bytesPerPixel: image.bitsPerPixel / 8, bytes: bytes)
    }

    private static func blend(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
}
